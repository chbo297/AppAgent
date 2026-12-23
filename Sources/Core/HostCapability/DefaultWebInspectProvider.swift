//
//  DefaultWebInspectProvider.swift
//  AppAgent — 宿主能力层
//
//  WKWebView 的通用 web 内省实现，宿主零代码即可用：
//  - 容器发现走当前 scene 的 UIKit 视图树；不承诺发现外部 SDK 的脱离视图树的预加载池。
//    UUID 存在实例 associated object，登记表只持弱引用。
//  - DOM 查询是**一次性** evaluateJavaScript，跑在独立 WKContentWorld：未被调用时页面里没有任何
//    我们的代码，加载路径零改动；查询期间也看不见、改不了页面自己的全局变量。
//  - 只有 console 采集需要常驻探针（页面调的是页面 world 的 console），所以它按需 arming，
//    且保留原函数透传、错误采集用 addEventListener 而不是覆盖 window.onerror。
//  - **绝不调 removeAllUserScripts**：宿主可能已向同一 userContentController
//    注入自己的脚本，清掉就是破坏宿主行为。
//

#if canImport(UIKit) && canImport(WebKit)
import Foundation
import UIKit
import WebKit
import ObjectiveC.runtime

public final class DefaultWebInspectProvider: WebInspectProvider, @unchecked Sendable {

    public static let shared = DefaultWebInspectProvider()
    let environment: WebInspectEnvironment
    @MainActor var domReadInFlight = false

    public init() {
        environment = .live
    }

    /// A real UIView hierarchy for hostless Catalyst, where constructing UIWindow requires
    /// UIApplicationMain. Only root discovery is replaced; WebKit and ownership checks are live.
    @MainActor
    init(testingRoot: UIView, binding: String) {
        environment = .testing(root: testingRoot, binding: binding)
    }

    // MARK: - 容器登记

    private final class WeakWebView {
        weak var view: WKWebView?

        init(_ view: WKWebView) {
            self.view = view
        }
    }

    @MainActor private static var registry: [String: WeakWebView] = [:]
    @MainActor private var knownViews: [String: WeakWebView] = [:]
    @MainActor private var ownedHandlers: [String: ConsoleHandler] = [:]

    static let worldName = "appagent.inspect"
    // Keep the named world alive across calls; WebKit may discard its isolated globals
    // when the last WKContentWorld reference is released.
    @MainActor static let inspectionWorld = WKContentWorld.world(name: worldName)
    private static let handlerName = "appagentWebLog"
    static let consoleBufferLimit = 500

    /// Both the automatic hint and explicit queries stop at WebKit's public view boundary.
    @MainActor
    private func discover(_ context: HostInspectionContext, limit: Int = .max) throws -> (views: [WKWebView], partial: Bool) {
        let ownership = HostInspectionContext(scope: context.scope)
        var remaining = limit
        var found: [WKWebView] = []
        var stack = try Array(environment.roots(context).reversed())
        while let view = stack.popLast() {
            guard remaining > 0 else {
                return (found, true)
            }
            remaining -= 1
            guard HostInspectionUIKit.canTraverse(view, context: ownership) else {
                continue
            }
            if let web = view as? WKWebView {
                if HostInspectionUIKit.includes(web, context: ownership) {
                    found.append(web)
                }
            } else {
                stack.append(contentsOf: view.subviews.reversed())
            }
        }
        return (found, false)
    }

    /// Bounded, geometry only. No DOM access, addresses, titles or permanent view identifiers.
    @MainActor
    func screenSummary(context: HostInspectionContext, limit: Int = 3000) throws -> String? {
        guard context.scope == .host else {
            return nil
        }
        let snapshot = try discover(context, limit: limit)
        var rows: [String] = []
        var partial = snapshot.partial
        for web in snapshot.views {
            guard let root = environment.root(for: web, context: context) else {
                continue
            }
            let geometry = HostViewGeometry(web, in: root)
            guard geometry.inViewport || !geometry.reveal.isEmpty else {
                continue
            }
            if rows.count == 4 {
                partial = true
                break
            }
            let window = (root as? UIWindow).map {
                "W\(HostInspectionUIKit.handle(for: $0)) "
            } ?? ""
            rows.append(window + geometry.summary(in: root.bounds) + (web.isLoading ? " loading" : ""))
        }
        guard !rows.isEmpty else {
            return nil
        }
        if partial {
            rows.append("partial")
        }
        return rows.joined(separator: ", ")
    }

    @MainActor
    public static func identity(for webView: WKWebView) -> String {
        registry = registry.filter { entry in
            entry.value.view != nil
        }
        // Cross-component ABI: selector value itself, never the address of a Swift variable.
        let key = unsafeBitCast(NSSelectorFromString("appagent.webview.identity.v1"), to: UnsafeRawPointer.self)
        let id: String
        if let existing = objc_getAssociatedObject(webView, key) as? String {
            id = existing
        } else {
            id = NSUUID().uuidString
            objc_setAssociatedObject(webView, key, id as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        }
        Self.registry[id] = WeakWebView(webView)
        return id
    }

    @MainActor
    private func identifier(for webView: WKWebView) -> String {
        knownViews = knownViews.filter { entry in
            entry.value.view != nil
        }
        let id = Self.identity(for: webView)
        knownViews[id] = WeakWebView(webView)
        return id
    }

    /// End this provider's inspections without discovering targets or executing page JS.
    /// Preserve host scripts and buffered console records.
    @MainActor
    public func stopAllInspections() {
        for entry in knownViews.values {
            if let view = entry.view {
                WebInspectHighlight.existingController(for: view)?.stop(clearPageSelection: false)
            }
        }
        knownViews.removeAll()
        for (id, handler) in ownedHandlers {
            handler.isActive = false
            if Self.handlers[id] === handler {
                handler.controller?.removeScriptMessageHandler(forName: Self.handlerName)
                Self.handlers[id] = nil
            }
        }
        ownedHandlers.removeAll()
    }

    /// 没给 id 时取「已上屏且面积最大」的容器：预加载池里的实例没上屏，不该被当成用户在看的页面。
    @MainActor
    func resolveTarget(_ webviewId: String?, context: HostInspectionContext) throws -> WKWebView? {
        // An ID can outlive its original scene. Recheck ownership even on a registry hit.
        if let webviewId, let view = Self.registry[webviewId]?.view {
            guard environment.includes(view, context: context) else {
                throw UIKitInspectionError.outsideScope
            }
            _ = identifier(for: view)
            return view
        }
        let candidates = try discover(context).views
        for view in candidates {
            _ = identifier(for: view)
        }
        if let webviewId {
            return Self.registry[webviewId]?.view
        }
        let visible = candidates.filter { view in
            WebInspectVisibility.isVisible(view, context: context, environment: environment)
        }
        return visible.max(by: { lhs, rhs in
            lhs.bounds.width * lhs.bounds.height < rhs.bounds.width * rhs.bounds.height
        })
    }

    // MARK: - JS 执行

    /// JS 求值的结果只有两种下场：一段要给模型看的文本，或者一条失败说明。
    /// **`Any` 不许跨过 continuation** —— `Result<Any, Error>` 不是 Sendable，
    /// Swift 6 的 region isolation 会直接拦住；而 WKWebView 的回调本来就在主线程，
    /// 在回调里就地压成字符串既合规又少一层类型。
    enum JSOutcome: Sendable {
        case value(String)
        case failure(String)
    }

    @MainActor
    func evaluate(_ js: String, on webView: WKWebView, pageWorld: Bool) async -> JSOutcome {
        let world = pageWorld ? WKContentWorld.page : Self.inspectionWorld
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js, in: nil, in: world) { result in
                continuation.resume(returning: Self.outcome(of: result))
            }
        }
    }

    /// 字符串原样、NSNull 记成 `(null)`、其余交给 `String(describing:)`。
    private static func outcome(of result: Result<Any, any Error>) -> JSOutcome {
        switch result {
        case .success(let value):
            if let text = value as? String {
                return .value(text)
            }
            if value is NSNull {
                return .value("(null)")
            }
            return .value(String(describing: value))
        case .failure(let error):
            return .failure(error.localizedDescription)
        }
    }

    /// 统一出口：解析目标 → 生成脚本 → 执行 → 把结果翻译成字符串。
    /// 失败一律以 sentinel 前缀返回，由 WebInspectTool 翻译成工具错误。
    @MainActor
    private func perform(webviewId: String?,
                         context: HostInspectionContext,
                         pageWorld: Bool = false,
                         makeScript: @MainActor (WKWebView) -> String) async -> String {
        let target: WKWebView?
        do {
            target = try resolveTarget(webviewId, context: context)
        } catch {
            return error.localizedDescription
        }
        guard let view = target else {
            if let webviewId {
                return "(webview not found: \(webviewId). Call op='targets' first.)"
            }
            return "(no web view found on screen)"
        }
        guard !Task.isCancelled else {
            return "Inspection denied: cancelled."
        }
        let result = await evaluate(makeScript(view), on: view, pageWorld: pageWorld)
        guard !Task.isCancelled, environment.includes(view, context: context) else {
            return "Inspection denied: cancelled or target left scope."
        }
        switch result {
        case .value(let text):
            return text
        case .failure(let message):
            return "JS error: \(message)"
        }
    }

    // 与探针 A.pageURL 一致。仅缩短输出，实例寻址仍使用 webviewId。
    private static func displayURL(_ url: String) -> String {
        guard url.utf8.count > 512 else {
            // A serialized object in a query can dominate an otherwise short preview.
            return url.replacingOccurrences(of: #"(?i)=(%7b|%5b)[^&#]{32,}"#, with: "=…", options: .regularExpression)
        }
        return String(url.prefix(512).prefix {
            $0 != "?" && $0 != "#"
        }) + "…"
    }

    // MARK: - WebInspectProvider

    @MainActor
    public func targets(context: HostInspectionContext = .init()) async -> String {
        let views: [WKWebView]
        do {
            views = try discover(context).views
        } catch {
            return error.localizedDescription
        }
        guard !views.isEmpty else {
            return "(no web view found on screen)"
        }
        var lines: [String] = []
        for view in views {
            let id = identifier(for: view)
            let target = WebInspectTarget(view, id: id, context: context, environment: environment)
            let frame = view.convert(view.bounds, to: nil)
            let host = Self.owningController(view)
            var parts: [String] = []
            parts.append(id)
            parts.append(target.isVisible ? "onscreen" : "offscreen")
            parts.append("rect=\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width)),\(Int(frame.height))")
            if let root = environment.root(for: view, context: context) {
                let geometry = HostViewGeometry(view, in: root, scope: context.scope)
                parts.append(geometry.summary(in: root.bounds))
                if geometry.inViewport {
                    parts.append("clipped=\(NSCoder.string(for: geometry.visible.integral))")
                }
                if let path = DefaultRuntimeInspectProvider.addressablePath(of: view, context: context) {
                    parts.append("viewPath=\(path)")
                }
                if let scroll = geometry.reveal.first,
                   let path = DefaultRuntimeInspectProvider.addressablePath(of: scroll.view, context: context) {
                    parts.append("scrollPath=\(path)")
                }
            }
            parts.append("class=\(target.containerType)")
            let hostName = host.map { controller in
                String(describing: type(of: controller))
            } ?? "-"
            parts.append("host=\(hostName)")
            parts.append("loading=\(target.isLoading)")
            parts.append("title=\(target.title ?? "-")")
            parts.append("url=\(Self.displayURL(target.url?.absoluteString ?? "-"))")
            lines.append(parts.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }

    public func domSummary(webviewId: String?, path: String?, maxNodes: Int, context: HostInspectionContext = .init()) async -> String {
        let root = Self.jsString(path)
        return await perform(webviewId: webviewId, context: context) { view in
            let host = Self.owningController(view).map { String(describing: type(of: $0)) } ?? "-"
            let path = DefaultRuntimeInspectProvider.addressablePath(of: view, context: context)
            let container = Self.jsString("container=\(type(of: view)) host=\(host)" + (path.map { " viewPath=" + $0 } ?? ""))
            return Self.script(Self.salientTextJS + Self.regionJS + "return A.summary(\(root), \(maxNodes), \(container));")
        }
    }

    public func read(webviewId: String?, requests: [JSONValue], maxBytes: Int, context: HostInspectionContext = .init()) async -> String {
        guard let data = try? JSONEncoder().encode(requests), let json = String(data: data, encoding: .utf8) else {
            return "Failed to encode requests."
        }
        let budget = min(524288, max(1024, maxBytes))
        return await perform(webviewId: webviewId, context: context) { _ in
            Self.script(Self.readJS + "return A.read(JSON.parse(\(Self.jsString(json))), \(budget));")
        }
    }

    public func domQuery(webviewId: String?, selector: String?, path: String?, context: HostInspectionContext = .init()) async -> String {
        let sel = Self.jsString(selector)
        let root = Self.jsString(path)
        return await perform(webviewId: webviewId, context: context) { _ in
            Self.script("return A.query(\(sel), \(root));")
        }
    }

    public func whyHidden(webviewId: String?, selector: String?, path: String?, context: HostInspectionContext = .init()) async -> String {
        let sel = Self.jsString(selector)
        let root = Self.jsString(path)
        return await perform(webviewId: webviewId, context: context) { _ in
            Self.script("return A.whyHidden(\(sel), \(root));")
        }
    }

    @MainActor
    public func highlight(webviewId: String?, selector: String?, path: String?, context: HostInspectionContext = .init()) async -> String {
        do {
            guard !Task.isCancelled, let view = try resolveTarget(webviewId, context: context) else {
                return "(no web view found on screen)"
            }
            guard WebInspectVisibility.isVisible(view, context: context, environment: environment), !view.isLoading else {
                return "Inspection denied: highlight requires a visible, loaded web view in the active scene."
            }
            let id = identifier(for: view)
            return await WebInspectHighlight.controller(for: view).start(
                selector: selector, path: path, context: context, environment: environment, webviewId: id
            )
        } catch {
            return error.localizedDescription
        }
    }

    @MainActor
    public func clearHighlight(webviewId: String?, context: HostInspectionContext = .init()) async -> String {
        do {
            guard !Task.isCancelled, let view = try resolveTarget(webviewId, context: context) else {
                return "(no web view found on screen)"
            }
            WebInspectHighlight.existingController(for: view)?.stop()
            return "OK. highlight cleared for \(identifier(for: view))."
        } catch {
            return error.localizedDescription
        }
    }

    public func probe(webviewId: String?, x: Double, y: Double, context: HostInspectionContext = .init()) async -> String {
        await perform(webviewId: webviewId, context: context) { view in
            let inset = view.scrollView.adjustedContentInset
            return Self.script("return A.probe(\(x - Double(inset.left)), \(y - Double(inset.top)), \(Double(view.bounds.width - inset.left - inset.right)));")
        }
    }

    /// 沿 responder 链找承载这个 webview 的 view controller —— 「这个页面是谁打开的」在排查里很有用。
    @MainActor
    private static func owningController(_ view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController {
                return controller
            }
            responder = current.next
        }
        return nil
    }

    public func pageSource(webviewId: String?, kind: String, maxBytes: Int, context: HostInspectionContext = .init()) async -> String {
        await perform(webviewId: webviewId, context: context) { _ in
            if kind == "resources" {
                return Self.script("return A.resources();")
            }
            return Self.script("return A.html(\(maxBytes));")
        }
    }

    public func eval(webviewId: String?, script: String, inPageWorld: Bool, context: HostInspectionContext = .init()) async -> String {
        // 任意 JS 的授权在工具执行边界；直接调用 provider 的宿主自行负责授权。
        let wrapped = WebScript.wrap(script)
        return await perform(webviewId: webviewId, context: context, pageWorld: inPageWorld) { _ in
            wrapped
        }
    }

    // MARK: - console 采集

    @MainActor
    public func consoleStart(webviewId: String?, context: HostInspectionContext = .init()) async -> String {
        guard !Task.isCancelled, let view = try? resolveTarget(webviewId, context: context) else {
            return "(no web view found on screen)"
        }
        let id = identifier(for: view)
        let controller = view.configuration.userContentController
        // 重复 start 幂等：先摘旧 handler 再装，避免 "already has handler" 抛异常。
        Self.handlers[id]?.isActive = false
        controller.removeScriptMessageHandler(forName: Self.handlerName)
        let handler = ConsoleHandler(webviewId: id, store: Self.consoleStore, controller: controller)
        controller.add(handler, name: Self.handlerName)
        Self.handlers[id] = handler
        ownedHandlers[id] = handler
        if Self.installedScripts.contains(id) == false {
            let userScript = WKUserScript(source: Self.consoleProbeJS,
                                          injectionTime: .atDocumentStart,
                                          forMainFrameOnly: false)
            controller.addUserScript(userScript)
            Self.installedScripts.insert(id)
        }
        // 当前已经加载完的页面不会再跑 documentStart 脚本，所以立刻在页面 world 里补装一次。
        let result = await evaluate(Self.consoleProbeJS, on: view, pageWorld: true)
        guard handler.isActive, Self.handlers[id] === handler, !Task.isCancelled else {
            return "Inspection denied: console capture cancelled."
        }
        switch result {
        case .value:
            return "OK. console capture armed for \(id). Only logs produced from now on are captured; "
                + "reproduce the problem, then call op='console_read'."
        case .failure(let message):
            return "Failed to arm console capture for \(id): \(message)"
        }
    }

    @MainActor
    public func consoleRead(webviewId: String?, limit: Int, sinceSeq: UInt64?, context: HostInspectionContext = .init()) async -> String {
        guard let view = try? resolveTarget(webviewId, context: context) else {
            return "(no web view found on screen)"
        }
        let id = identifier(for: view)
        let records = Self.consoleStore.read(webviewId: id, limit: limit, sinceSeq: sinceSeq)
        guard !records.isEmpty else {
            let armed = Self.handlers[id] != nil
            return armed ? "(no console records for \(id) yet)"
                : "(console capture not armed for \(id) — call op='console_start' first)"
        }
        var lines: [String] = []
        for record in records {
            lines.append(record.line)
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    public func consoleStop(webviewId: String?, context: HostInspectionContext = .init()) async -> String {
        guard !Task.isCancelled, let view = try? resolveTarget(webviewId, context: context) else {
            return "(no web view found on screen)"
        }
        let id = identifier(for: view)
        Self.handlers[id]?.isActive = false
        view.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
        Self.handlers[id] = nil
        ownedHandlers[id] = nil
        // 注入的代理函数留在页面里（不能只摘单条 user script，而 removeAllUserScripts 会清掉宿主的脚本）；
        // 它的 postMessage 已包在 try/catch 里，handler 摘掉后就是空转，下次页面加载自然消失。
        return "OK. console capture stopped for \(id) (buffered records kept; probe goes idle)."
    }

    // MARK: - console 缓冲

    struct ConsoleRecord: Sendable {
        let seq: UInt64
        let line: String
    }

    /// 进程内环形缓冲。WKScriptMessageHandler 的回调在主线程，但读取可能来自任意 task，
    /// 所以用锁而不是 MainActor —— 采集路径上不该因为等主线程而丢日志顺序。
    final class ConsoleStore: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [String: [ConsoleRecord]] = [:]
        private var seq: UInt64 = 0

        func append(webviewId: String, line: String) {
            lock.lock()
            seq += 1
            var list = records[webviewId] ?? []
            list.append(ConsoleRecord(seq: seq, line: "#\(seq) \(line)"))
            if list.count > DefaultWebInspectProvider.consoleBufferLimit {
                list.removeFirst(list.count - DefaultWebInspectProvider.consoleBufferLimit)
            }
            records[webviewId] = list
            lock.unlock()
        }

        func read(webviewId: String, limit: Int, sinceSeq: UInt64?) -> [ConsoleRecord] {
            lock.lock()
            var list = records[webviewId] ?? []
            lock.unlock()
            if let sinceSeq {
                list = list.filter { record in
                    record.seq > sinceSeq
                }
            }
            if list.count > limit {
                list = Array(list.suffix(limit))
            }
            return list
        }
    }

    static let consoleStore = ConsoleStore()

    @MainActor private static var handlers: [String: ConsoleHandler] = [:]
    @MainActor private static var installedScripts: Set<String> = []

    @MainActor final class ConsoleHandler: NSObject, WKScriptMessageHandler {
        private let webviewId: String
        private let store: ConsoleStore
        weak var controller: WKUserContentController?
        var isActive = true

        init(webviewId: String, store: ConsoleStore, controller: WKUserContentController) {
            self.webviewId = webviewId
            self.store = store
            self.controller = controller
            super.init()
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard isActive else {
                return
            }
            guard let body = message.body as? [String: Any] else {
                store.append(webviewId: webviewId, line: "log \(message.body)")
                return
            }
            let level = body["level"] as? String ?? "log"
            let text = body["text"] as? String ?? ""
            var line = "\(level) \(text)"
            if let source = body["source"] as? String, !source.isEmpty {
                let lineNo = body["line"].map { value in
                    String(describing: value)
                } ?? "?"
                line += "  @\(source):\(lineNo)"
            }
            store.append(webviewId: webviewId, line: line)
        }
    }

    // MARK: - 脚本组装

    static func jsString(_ value: String?) -> String {
        guard let value else {
            return "null"
        }
        // JSON encoding also covers CR, tabs and other controls; selectors never become JS code.
        guard let data = try? JSONEncoder().encode(value), let encoded = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return encoded
    }

    /// 探针库每次随查询一起下发（几 KB 的解析成本可忽略），因此不需要「是否已注入」的状态机，
    /// 也不会在页面里留下任何常驻代码。
    static func script(_ call: String) -> String {
        "(function(){\ntry {\n" + probeJS + "\n" + call
            + "\n} catch (e) {\nreturn 'JS error: ' + e.message;\n}\n})()"
    }

    static func highlightScript(_ call: String) -> String {
        "(function(){\ntry {\n" + probeJSCore + probeJSGeometry + "\n" + call
            + "\n} catch (e) {\nreturn 'JS error: ' + e.message;\n}\n})()"
    }

    static var probeJS: String {
        probeJSCore + probeJSSummary + probeJSWalk + probeJSDetail + probeJSWhy + probeJSMisc + probeJSGeometry
    }

    private static let readJS = #"""
A.read = function (requests, budget) {
    const encoder = new TextEncoder();
    const size = value => encoder.encode(JSON.stringify(value)).length;
    const output = {results: []}, matches = new Map();
    function field(el, name) {
        switch (name) {
        case 'text': return el.innerText ?? el.textContent;
        case 'tag': return el.localName;
        case 'path': return A.path(el);
        case 'ref': return A.observedRef(el);
        case 'rect': return A.rectOf(el);
        case 'html': return el.outerHTML;
        }
        if (name.startsWith('attr.')) return el.getAttribute(name.slice(5));
        if (name.startsWith('style.')) return el.ownerDocument.defaultView.getComputedStyle(el).getPropertyValue(name.slice(6));
        throw new Error('unknown field');
    }
    // A node can stay alive while its content changes. Bind a continuation to the exact field value.
    function version(el, field, text) {
        let hash = 0;
        for (let i = 0; i < text.length; i++) hash = (Math.imul(31, hash) + text.charCodeAt(i)) | 0;
        return A.ref(el) + ':' + field + ':' + text.length + ':' + hash;
    }
    function query(q, available) {
        const key = JSON.stringify([q.path, q.selector]);
        if (!matches.has(key)) {
            const root = A.node(q.path);
            if (!root) throw new Error('path not found');
            matches.set(key, q.selector ? root.querySelectorAll(q.selector) : [root]);
        }
        const nodes = matches.get(key), offset = q.offset ?? 0;
        const result = {total: nodes.length, rows: []};
        if (q.ref && (!nodes[offset] || A.ref(nodes[offset]) !== q.ref.split(':')[0])) throw new Error('stale ref');
        const end = Math.min(nodes.length, offset + (q.ref || q.start > 0 ? 1 : q.limit ?? 10));
        let i = offset;
        for (; i < end; i++) {
            const el = nodes[i], row = {};
            for (const name of q.fields) row[name] = field(el, name);
            const name = q.fields[0], original = row[name];
            if (q.start > 0) {
                if (q.ref !== version(el, name, row[name] ?? '')) throw new Error('stale content');
                if (typeof row[name] !== 'string') throw new Error('expected string');
                row[name] = row[name].slice(q.start);
            }
            if (size(row) > available) {
                if (result.rows.length) break;
                if (q.fields.length !== 1 || typeof row[name] !== 'string') {
                    return {error:'row too large; select a single field or increase maxBytes', nextOffset:i};
                }
                const text = row[name];
                let lo = 0, hi = Math.min(text.length, available);
                while (lo < hi) {
                    const mid = Math.ceil((lo + hi) / 2);
                    if (size(text.slice(0, mid)) <= available - 40) lo = mid;
                    else hi = mid - 1;
                }
                if (/[\uD800-\uDBFF]/.test(text.charAt(lo - 1))) lo--;
                row[name] = text.slice(0, lo);
                result.nextStart = (q.start ?? 0) + lo;
                result.ref = version(el, name, original);
                result.offset = i;
                result.rows.push(row);
                i++;
                break;
            }
            available -= size(row) + 1;
            result.rows.push(row);
        }
        if (i < nodes.length) result.nextOffset = i;
        return result;
    }
    let remaining = budget - 64;
    for (const [index, q] of requests.entries()) {
        if (remaining < 384) {
            output.nextRequest = index;
            break;
        }
        let result;
        try {
            result = query(q, remaining - 176);
        } catch (e) {
            result = {error:String(e.message).slice(0, 100)};
        }
        remaining -= size(result) + 1;
        if (remaining < 0) {
            output.nextRequest = index;
            break;
        }
        output.results.push(result);
    }
    return JSON.stringify(output);
};
"""#

    private static let probeJSCore = #"""
var A = {};
A.SKIP = ['script', 'style', 'link', 'meta', 'noscript', 'template'];
A.indent = function (depth) {
    return new Array(depth + 1).join('  ');
};
A.text = function (el) {
    var t = '';
    for (var i = 0; i < el.childNodes.length; i++) {
        var n = el.childNodes[i];
        if (n.nodeType === 3) {
            t += n.nodeValue;
        }
    }
    t = t.replace(/\s+/g, ' ').trim();
    if (t.length > 60) {
        t = t.slice(0, 60) + '…';
    }
    return t;
};
// Isolated world, weak node identities only. No DOM attributes, retained nodes or observers.
A.ref = function (el) {
    const ids = globalThis.__agentNodeIds ??= new WeakMap();
    if (!ids.has(el)) ids.set(el, Math.random().toString(36).slice(2));
    return ids.get(el);
};
// Bind an actionable reference to the observed control, including recycled list rows.
A.actionState = function (el) {
    const parents = [];
    for (let p = el; p; p = A.parent(p)) {
        const keys = Array.from(p.attributes ?? []).filter(a =>
            /^(id|href|role|name|type|formaction|aria-(label|disabled|checked|pressed|expanded|selected)|data-.*id)$/.test(a.name));
        parents.push(keys.map(a => [a.name, a.value]));
    }
    return JSON.stringify([el.ownerDocument.URL, parents, el.textContent?.slice(0, 512), el.checked, el.disabled]);
};
A.observedRef = function (el) {
    const states = globalThis.__agentActionStates ??= new WeakMap();
    const state = A.actionState(el);
    if (states.has(el) && states.get(el) !== state) globalThis.__agentNodeIds.delete(el);
    states.set(el, state);
    return A.ref(el);
};
A.path = function (el) {
    var doc = el.ownerDocument;
    var prefix = doc === document ? '' : A.path(doc.defaultView.frameElement) + '/frame';
    if (el === doc.body) {
        return prefix;
    }
    if (el === doc.documentElement) {
        return (prefix ? prefix + '/' : '') + 'html';
    }
    if (el.nodeType === 11 && el.host) {
        return A.path(el.host) + '/shadow';
    }
    var parent = el.parentNode;
    if (!parent || !parent.children) {
        throw new Error('Unsupported detached node path');
    }
    var base = A.path(parent);
    return (base ? base + '/' : '') + Array.prototype.indexOf.call(parent.children, el);
};
A.node = function (path) {
    if (!path) {
        return document.body;
    }
    var parts = String(path).split('/');
    var cur = document.body;
    for (var i = 0; i < parts.length; i++) {
        if (parts[i] === '') {
            continue;
        }
        if (!cur) {
            return null;
        }
        if (parts[i] === 'frame') {
            if (cur.tagName !== 'IFRAME' && cur.tagName !== 'FRAME') {
                throw new Error('frame path segment requires an iframe');
            }
            var doc;
            try {
                doc = cur.contentDocument;
                if (!doc) {
                    throw new Error('inaccessible');
                }
            } catch (e) {
                throw new Error('Unsupported cross-origin or sandboxed iframe');
            }
            if (!doc.body) {
                throw new Error('Iframe document body is not ready');
            }
            cur = doc.body;
            continue;
        }
        if (parts[i] === 'shadow') {
            if (!cur.shadowRoot) {
                throw new Error('Unsupported closed or absent shadow root');
            }
            cur = cur.shadowRoot;
            continue;
        }
        if (parts[i] === 'html') {
            cur = cur.ownerDocument.documentElement;
            continue;
        }
        if (!/^\d+$/.test(parts[i])) {
            throw new Error('Invalid path segment: ' + parts[i]);
        }
        var idx = Number(parts[i]);
        if (!cur.children || idx >= cur.children.length) {
            return null;
        }
        cur = cur.children[idx];
    }
    return cur;
};
A.resolve = function (sel, path) {
    if (sel) {
        var root = path == null ? document : A.node(path);
        return root ? root.querySelector(sel) : null;
    }
    var node = A.node(path);
    if (node && node.nodeType !== 1) {
        throw new Error('Path selects a shadow root; add a child index or selector');
    }
    return node;
};

"""#

    private static let probeJSSummary = #"""
A.label = function (el) {
    var s = el.tagName.toLowerCase();
    if (el.id) {
        s += '#' + el.id;
    }
    if (el.className && typeof el.className === 'string') {
        var cls = el.className.trim().split(/\s+/).slice(0, 2).join('.');
        if (cls) {
            s += '.' + cls;
        }
    }
    return s;
};
A.rectOf = function (el) {
    var r = el.getBoundingClientRect();
    return Math.round(r.left) + ',' + Math.round(r.top) + ',' + Math.round(r.width) + ',' + Math.round(r.height);
};
A.flags = function (el) {
    var win = el.ownerDocument.defaultView;
    var cs = win.getComputedStyle(el);
    var r = el.getBoundingClientRect();
    var f = [];
    if (cs.display === 'none') {
        f.push('display:none');
    }
    if (cs.visibility !== 'visible') {
        f.push('visibility:' + cs.visibility);
    }
    if (parseFloat(cs.opacity) < 0.01) {
        f.push('opacity:' + cs.opacity);
    }
    if (r.width < 1 || r.height < 1) {
        f.push('zero-size');
    }
    if (r.bottom < 0 || r.right < 0 || r.top > win.innerHeight || r.left > win.innerWidth) {
        f.push('outside-viewport');
    }
    return f;
};
A.deep = function (el) {
    try {
        return el.getElementsByTagName('*').length;
    } catch (e) {
        return 0;
    }
};

"""#

    private static let regionJS = #"""
// Find a prominent repeated region before a long header can exhaust the output budget.
// Stay in the requested subtree and document. The samples describe layout, not event handlers.
A.repeatedRegion = function (root, maxNodes) {
    if (maxNodes < 10) {
        return null;
    }
    const win = root.ownerDocument.defaultView, queue = [root];
    let remaining = 1200;
    let best = null;
    function rendered(el) {
        const style = win.getComputedStyle(el);
        return style.display !== 'none' && style.visibility === 'visible' && Number(style.opacity) > 0;
    }
    function area(rect) {
        return Math.max(0, Math.min(rect.right, win.innerWidth) - Math.max(rect.left, 0)) *
            Math.max(0, Math.min(rect.bottom, win.innerHeight) - Math.max(rect.top, 0));
    }
    for (let i = 0; i < queue.length && remaining > 0; i++) {
        const parent = queue[i];
        const groups = new Map();
        for (let j = 0; j < parent.children.length && remaining-- > 0; j++) {
            const child = parent.children[j];
            if (A.SKIP.includes(child.localName) || !rendered(child)) {
                continue;
            }
            queue.push(child);
            const rect = child.getBoundingClientRect();
            if (rect.height < 38 || rect.width < 64 || !child.childElementCount) {
                continue;
            }
            const key = child.localName + '.' + (child.classList[0] || child.firstElementChild.localName);
            if (!groups.has(key)) {
                groups.set(key, {parent, samples: [], score: 0, count: 0});
            }
            const group = groups.get(key);
            group.count++;
            const visible = area(rect);
            if (visible > 0) {
                group.score += visible;
                group.samples.push({child, visible});
            }
        }
        for (const group of groups.values()) {
            if (group.count >= 3 && group.samples.length >= 2 &&
                group.score > (best ? best.score : win.innerWidth * win.innerHeight * 0.08)) {
                best = group;
            }
        }
    }
    if (!best) {
        return null;
    }
    const sample = best.samples.reduce((a, b) => a.visible >= b.visible ? a : b).child;
    const next = best.samples.find(s => s.child !== sample).child;
    const lines = [];
    function describe(el) {
        const style = win.getComputedStyle(el);
        const link = el.matches('a[href]') ? ' link' : '';
        const role = el.getAttribute('role');
        const text = el.matches('input,textarea') ? '' : A.text(el);
        return A.path(el) + ' ' + A.label(el).slice(0, 86) + link +
            (role ? ' role=' + role.slice(0, 28) : '') +
            (el.localName === 'img' && el.alt ? ' alt=' + JSON.stringify(el.alt.slice(0,64)) : '') +
            (style.backgroundImage !== 'none' ? ' background' : '') +
            (text ? ' ' + JSON.stringify(text) : '');
    }
    const ancestry = [];
    for (let el = best.parent; el && el.nodeType === 1 && ancestry.length < 3; el = el.parentElement) {
        ancestry.unshift(describe(el));
        if (el === root) {
            break;
        }
    }
    lines.push(...ancestry, 'repeat sample (' + best.samples.length + ' in viewport, ' +
        best.count + ' observed, 2 sampled) ' + describe(sample) + ' ref=' + A.ref(sample));
    // Keep media, controls and larger text even in cards with many small annotations.
    const fields = [];
    const nodes = [sample];
    remaining = 240;
    for (let i = 0; i < nodes.length && remaining > 0; i++) {
        const el = nodes[i];
        for (let j = 0; j < el.children.length && remaining-- > 0; j++) {
            const c = el.children[j];
            if (A.SKIP.includes(c.localName) || !rendered(c)) {
                continue;
            }
            nodes.push(c);
            const r = c.getBoundingClientRect();
            if (!r.width || !r.height) {
                continue;
            }
            const style = win.getComputedStyle(c);
            const media = c.matches('img,video,canvas,svg') || style.backgroundImage !== 'none';
            const control = c.matches('a[href],button,input,select,[role],[onclick]');
            const text = A.text(c);
            if (media || control || text || el === sample) {
                const priority = (media ? Math.min(60, Math.min(r.width, r.height)) : 0) +
                    (control ? 22 : 0) + (text ? parseFloat(style.fontSize) : 0) + (salientText(c,text) ? 48 : 0);
                fields.push({c, priority});
            }
        }
    }
    const budget = Math.min(maxNodes - lines.length - 1, 14);
    const selected = new Set();
    // Preserve the layout chain of prominent media and text for local follow-up queries.
    for (const field of fields.sort((a, b) => b.priority - a.priority)) {
        if (selected.size >= budget) {
            break;
        }
        selected.add(field.c);
        if (selected.size <= budget / 2 && field.priority >= 16) {
            for (let parent = field.c.parentElement; parent && parent !== sample && selected.size < budget - 1; parent = parent.parentElement) {
                if (parent.childElementCount > 1 || parent === field.c.parentElement) {
                    selected.add(parent);
                }
            }
        }
    }
    for (const node of [...selected].sort((a, b) => a.compareDocumentPosition(b) & 4 ? -1 : 1)) {
        lines.push(describe(node));
    }
    lines.push('peer ' + describe(next) + ' ' + JSON.stringify((next.innerText || '').trim().slice(0, 64)));
    return lines;
};

"""#

    private static let probeJSWalk = #"""
A.emit = function (el, depth, lines) {
    var line = A.indent(depth) + A.path(el) + ' ' + A.label(el) + ' rect=' + A.rectOf(el);
    var f = A.flags(el);
    if (f.length) {
        line += ' [' + f.join(',') + ']';
    }
    var t = A.text(el);
    if (t) {
        line += ' "' + t + '"';
    }
    lines.push(line);
};
A.walk = function (el, depth, lines, count, maxNodes) {
    if (el.nodeType === 11) {
        for (var s = 0; s < el.children.length && count.n < maxNodes; s++) {
            A.walk(el.children[s], depth, lines, count, maxNodes);
        }
        return;
    }
    if (A.SKIP.indexOf(el.tagName.toLowerCase()) >= 0) {
        return;
    }
    A.emit(el, depth, lines);
    count.n += 1;
    if (el.shadowRoot) {
        lines.push(A.indent(depth + 1) + 'open shadow root: path=' + A.path(el) + '/shadow');
    }
    if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
        try {
            if (!el.contentDocument) {
                throw new Error('cross-origin');
            }
            lines.push(A.indent(depth + 1) + 'same-origin iframe: path=' + A.path(el) + '/frame');
        } catch (e) {
            lines.push(A.indent(depth + 1) + 'unsupported cross-origin or sandboxed iframe');
        }
    }
    var f = A.flags(el);
    if (f.indexOf('display:none') >= 0 || depth >= 14) {
        var deep = A.deep(el);
        if (deep > 0) {
            var why = f.indexOf('display:none') >= 0 ? 'hidden' : 'depth limit';
            lines.push(A.indent(depth + 1) + '⊞ ' + deep + ' nodes (' + why + ') path=' + A.path(el));
        }
        return;
    }
    for (var i = 0; i < el.children.length; i++) {
        if (count.n >= maxNodes) {
            lines.push(A.indent(depth + 1) + '⊞ ' + (el.children.length - i) + ' more children (node budget reached) path=' + A.path(el));
            break;
        }
        A.walk(el.children[i], depth + 1, lines, count, maxNodes);
    }
};
A.pageURL = function (url) {
    if (url.length > 512) {
        return url.slice(0, 512).split(/[?#]/, 1)[0] + '…';
    }
    return url.replace(/=(%7b|%5b)[^&#]{32,}/ig, '=…');
};
A.head = function () {
    return 'url=' + A.pageURL(location.href) + ' readyState=' + document.readyState
        + ' viewport=' + window.innerWidth + 'x' + window.innerHeight
        + ' dpr=' + (window.devicePixelRatio || 1)
        + ' scroll=' + Math.round(window.scrollX) + ',' + Math.round(window.scrollY);
};
A.summary = function (rootPath, maxNodes, container) {
    var root = A.node(rootPath);
    if (!root) {
        return '(no node at path ' + rootPath + ')';
    }
    const region = A.repeatedRegion(root, maxNodes);
    const lines = region || [];
    const count = {n: lines.length};
    if (count.n < maxNodes) {
        if (region) {
            lines.push('outline (expand by path)');
        }
        A.walk(root, 0, lines, count, region ? Math.min(maxNodes, count.n + 16) : maxNodes);
    }
    return A.head() + ' ' + container + '\nrect coordinates: CSS px in each node owner-document layout viewport\n' + lines.join('\n');
};

"""#

    private static let probeJSDetail = #"""
A.STYLE_KEYS = ['display', 'position', 'visibility', 'opacity', 'zIndex', 'overflow', 'overflowX',
    'boxSizing', 'width', 'minWidth', 'maxWidth', 'height', 'flex', 'flexDirection', 'justifyContent',
    'alignItems', 'transform', 'float', 'textAlign', 'fontSize', 'color', 'backgroundColor'];
A.query = function (sel, path) {
    var el = A.resolve(sel, path);
    if (!el) {
        return '(no element for ' + (sel || path) + ')';
    }
    var win = el.ownerDocument.defaultView;
    var cs = win.getComputedStyle(el);
    var out = [];
    out.push('node ' + A.label(el) + ' path=' + A.path(el));
    out.push(A.head());
    var attrs = {};
    for (var a = 0; a < el.attributes.length; a++) {
        attrs[el.attributes[a].name] = el.attributes[a].value;
    }
    out.push('attributes=' + JSON.stringify(attrs));
    out.push('coordinateSpace: CSS px in owner-document layout viewport; rect is getBoundingClientRect, not screen pt'
        + (el.ownerDocument === document ? '' : '; documentURL=' + A.pageURL(el.ownerDocument.URL)));
    out.push('rect=' + A.rectOf(el) + ' flags=[' + A.flags(el).join(',') + ']');
    out.push('client=' + el.clientWidth + 'x' + el.clientHeight
        + ' scroll=' + el.scrollWidth + 'x' + el.scrollHeight
        + ' offset=' + el.offsetWidth + 'x' + el.offsetHeight
        + (el.scrollWidth > el.clientWidth + 1 ? ' [content wider than box]' : ''));
    out.push('padding=' + cs.paddingTop + '/' + cs.paddingRight + '/' + cs.paddingBottom + '/' + cs.paddingLeft
        + ' border=' + cs.borderTopWidth + '/' + cs.borderRightWidth + '/' + cs.borderBottomWidth + '/' + cs.borderLeftWidth
        + ' margin=' + cs.marginTop + '/' + cs.marginRight + '/' + cs.marginBottom + '/' + cs.marginLeft);
    var st = [];
    for (var i = 0; i < A.STYLE_KEYS.length; i++) {
        st.push(A.STYLE_KEYS[i] + ':' + cs[A.STYLE_KEYS[i]]);
    }
    out.push('computed ' + st.join('; '));
    var chain = [];
    var narrow = null;
    var cur = el.parentElement;
    while (cur && chain.length < 10) {
        var cr = cur.getBoundingClientRect();
        var ccs = win.getComputedStyle(cur);
        chain.push(A.label(cur) + ' w=' + Math.round(cr.width) + ' overflow=' + ccs.overflow + ' path=' + A.path(cur));
        if (!narrow && Math.round(cr.width) < win.innerWidth - 1) {
            narrow = A.label(cur) + ' w=' + Math.round(cr.width) + ' < viewport ' + win.innerWidth
                + ' (width:' + ccs.width + ' maxWidth:' + ccs.maxWidth + ' padding=' + ccs.paddingLeft + '/' + ccs.paddingRight + ') path=' + A.path(cur);
        }
        cur = cur.parentElement;
    }
    out.push('ancestors: ' + chain.join('  <  '));
    out.push('width-constraining-ancestor: ' + (narrow || '(none — every ancestor spans the viewport)'));
    var direct = A.text(el);
    out.push('children=' + el.children.length + ' text="' + direct + '"');
    // Keep the reading order of inline descendants without repeating it on every summary node.
    if (el.children.length && el.getClientRects().length && cs.visibility === 'visible') {
        var rendered = (el.innerText || '').replace(/\s+/g, ' ').trim();
        if (rendered && rendered !== direct) {
            var preview = rendered.length > 240 ? rendered.slice(0, 240).replace(/[\uD800-\uDBFF]$/, '') + '…' : rendered;
            out.push('innerText=' + JSON.stringify(preview));
        }
    }
    return out.join('\n');
};

"""#

    private static let probeJSWhy = #"""
A.whyHidden = function (sel, path) {
    var el = A.resolve(sel, path);
    if (!el) {
        return '(no element for ' + (sel || path) + ')';
    }
    var reasons = [];
    var win = el.ownerDocument.defaultView;
    var cs = win.getComputedStyle(el);
    var r = el.getBoundingClientRect();
    if (cs.display === 'none') {
        reasons.push('self display:none');
    }
    if (cs.visibility !== 'visible') {
        reasons.push('self visibility:' + cs.visibility);
    }
    if (parseFloat(cs.opacity) < 0.01) {
        reasons.push('self opacity:' + cs.opacity);
    }
    if (r.width < 1 || r.height < 1) {
        reasons.push('self zero size (rect=' + A.rectOf(el) + ' width:' + cs.width + ' height:' + cs.height + ')');
    }
    if (r.bottom < 0 || r.right < 0 || r.top > win.innerHeight || r.left > win.innerWidth) {
        reasons.push('outside viewport (rect=' + A.rectOf(el) + ' viewport=' + win.innerWidth + 'x' + win.innerHeight + ') — may just need scrolling');
    }
    var cur = el.parentElement;
    while (cur) {
        var ccs = win.getComputedStyle(cur);
        var crect = cur.getBoundingClientRect();
        if (ccs.display === 'none') {
            reasons.push('ancestor ' + A.label(cur) + ' display:none path=' + A.path(cur));
        }
        if (ccs.visibility === 'hidden') {
            reasons.push('ancestor ' + A.label(cur) + ' visibility:hidden path=' + A.path(cur));
        }
        if (parseFloat(ccs.opacity) < 0.01) {
            reasons.push('ancestor ' + A.label(cur) + ' opacity:' + ccs.opacity + ' path=' + A.path(cur));
        }
        var clips = ccs.overflow === 'hidden' || ccs.overflowX === 'hidden' || ccs.overflowY === 'hidden';
        if (clips && (r.right <= crect.left || r.left >= crect.right || r.bottom <= crect.top || r.top >= crect.bottom)) {
            reasons.push('clipped out by ancestor ' + A.label(cur) + ' (overflow hidden, ancestor rect=' + A.rectOf(cur) + ') path=' + A.path(cur));
        }
        cur = cur.parentElement;
    }
    if (r.width > 0 && r.height > 0) {
        var cx = Math.min(Math.max(r.left + r.width / 2, 1), win.innerWidth - 1);
        var cy = Math.min(Math.max(r.top + r.height / 2, 1), win.innerHeight - 1);
        var root = el.getRootNode();
        var top = root.elementFromPoint ? root.elementFromPoint(cx, cy) : el.ownerDocument.elementFromPoint(cx, cy);
        if (top && top !== el && !el.contains(top) && !top.contains(el)) {
            reasons.push('covered at its center by ' + A.label(top) + ' (z-index ' + win.getComputedStyle(top).zIndex + ') path=' + A.path(top));
        }
    }
    if (reasons.length === 0) {
        reasons.push('nothing hides it: rect=' + A.rectOf(el) + ', it is laid out and visible. Check that this is the node the user means, or whether it is scrolled out of the visible area.');
    }
    return 'node ' + A.label(el) + ' path=' + A.path(el) + '\n' + A.head()
        + '\ncoordinateSpace: owner-document CSS px; occlusion checks are local to this document/root'
        + '\n- ' + reasons.join('\n- ');
};

"""#

    private static let probeJSMisc = #"""
A.probe = function (x, y, boundsWidth) {
    var vp = window.visualViewport;
    var ratio = ((vp ? vp.width : window.innerWidth) / boundsWidth);
    var cx = x * ratio + (vp ? vp.offsetLeft : 0);
    var cy = y * ratio + (vp ? vp.offsetTop : 0);
    var el = document.elementFromPoint(cx, cy);
    if (!el) {
        return '(no element at view point ' + x + ',' + y + ' → css ' + Math.round(cx) + ',' + Math.round(cy) + ')';
    }
    return 'hit ' + A.label(el) + ' path=' + A.path(el)
        + ' cssPoint=' + Math.round(cx) + ',' + Math.round(cy) + ' pt→css ratio=' + ratio.toFixed(3) + '\n'
        + A.query(null, A.path(el));
};
A.html = function (maxBytes) {
    var s = '';
    try {
        s = document.documentElement.outerHTML || '';
    } catch (e) {
        return 'Failed to serialize DOM: ' + e;
    }
    const encoder = new TextEncoder(), bytes = encoder.encode(s);
    if (bytes.length > maxBytes) {
        const suffix = '\n…(truncated, ' + bytes.length + ' bytes total; read html by path to resume)';
        let end = maxBytes - encoder.encode(suffix).length;
        while (end > 0 && (bytes[end] & 192) === 128) end--;
        return new TextDecoder().decode(bytes.subarray(0, end)) + suffix;
    }
    return s;
};
A.resources = function () {
    var out = [A.head()];
    try {
        var nav = performance.getEntriesByType('navigation')[0];
        if (nav) {
            out.push('navigation type=' + nav.type + ' duration=' + Math.round(nav.duration)
                + 'ms domContentLoaded=' + Math.round(nav.domContentLoadedEventEnd) + 'ms');
        }
        var entries = performance.getEntriesByType('resource');
        out.push('resources=' + entries.length + ' (showing first 60)');
        for (var i = 0; i < entries.length && i < 60; i++) {
            var e = entries[i];
            var suspect = (e.transferSize === 0 && e.duration === 0) ? ' [no transfer — cached or failed]' : '';
            out.push(Math.round(e.duration) + 'ms ' + (e.transferSize || 0) + 'B ' + (e.initiatorType || '?') + ' ' + e.name + suspect);
        }
    } catch (e) {
        out.push('(performance API unavailable: ' + e + ')');
    }
    return out.join('\n');
};

"""#

    /// Read-only geometry, shared by the initial selection and subsequent native redraws.
    private static let probeJSGeometry = #"""
A.parent = function (el) {
    return el.parentElement || (el.getRootNode && el.getRootNode().host) || null;
};
A.geometry = function (el) {
    if (!el || !el.isConnected) {
        throw new Error('Selected node is detached');
    }
    var r = el.getBoundingClientRect();
    var box = {left: r.left, top: r.top, right: r.right, bottom: r.bottom};
    var clip = function (l, t, r, b) {
        box.left = Math.max(box.left, l);
        box.top = Math.max(box.top, t);
        box.right = Math.min(box.right, r);
        box.bottom = Math.min(box.bottom, b);
    };
    var current = el;
    var doc = el.ownerDocument;
    while (true) {
        var win = doc.defaultView;
        for (var p = current; p; p = A.parent(p)) {
            var cs = win.getComputedStyle(p);
            if (cs.display === 'none' || cs.visibility !== 'visible' || Number(cs.opacity) <= 0.01) {
                throw new Error('Selected node or ancestor is hidden');
            }
            if (p !== current && /(hidden|clip|scroll|auto)/.test(cs.overflow + cs.overflowX + cs.overflowY)) {
                var pr = p.getBoundingClientRect();
                clip(pr.left, pr.top, pr.right, pr.bottom);
            }
        }
        if (doc === document) {
            break;
        }
        clip(0, 0, win.innerWidth, win.innerHeight);
        var frame = win.frameElement;
        if (!frame || frame.contentDocument !== doc || !frame.isConnected) {
            throw new Error('Selected iframe navigated or detached');
        }
        // Axis-aligned scale/translation are supported; do not invent a rect for rotated frames.
        for (var f = frame; f; f = A.parent(f)) {
            var transform = f.ownerDocument.defaultView.getComputedStyle(f).transform;
            if (transform !== 'none') {
                var m = new DOMMatrixReadOnly(transform);
                if (!m.is2D || m.b !== 0 || m.c !== 0 || m.a <= 0 || m.d <= 0) {
                    throw new Error('Unsupported rotated, skewed or perspective iframe geometry');
                }
            }
        }
        var fr = frame.getBoundingClientRect();
        var fs = frame.ownerDocument.defaultView.getComputedStyle(frame);
        var sx = fr.width / frame.offsetWidth;
        var sy = fr.height / frame.offsetHeight;
        var left = fr.left + (frame.clientLeft + parseFloat(fs.paddingLeft)) * sx;
        var top = fr.top + (frame.clientTop + parseFloat(fs.paddingTop)) * sy;
        box = {left: left + box.left * sx, top: top + box.top * sy,
            right: left + box.right * sx, bottom: top + box.bottom * sy};
        current = frame;
        doc = frame.ownerDocument;
    }
    var vp = window.visualViewport;
    var vx = vp ? vp.offsetLeft : 0;
    var vy = vp ? vp.offsetTop : 0;
    var vw = vp ? vp.width : window.innerWidth;
    var vh = vp ? vp.height : window.innerHeight;
    clip(vx, vy, vx + vw, vy + vh);
    if (box.right <= box.left || box.bottom <= box.top || vw <= 0) {
        throw new Error('Selected node is outside the visible viewport');
    }
    return {x: (box.left - vx) / vw, y: (box.top - vy) / vw,
        width: (box.right - box.left) / vw, height: (box.bottom - box.top) / vw,
        path: A.path(el), coordinateSpace: 'normalized top visual viewport; all axes divided by viewport width'};
};
A.selectHighlight = function (token, sel, path) {
    var el = A.resolve(sel, path);
    if (!el) {
        throw new Error('No element for highlight');
    }
    var geometry = A.geometry(el);
    window.__appagentHighlight = {token: token, node: el};
    return JSON.stringify(geometry);
};
A.highlightGeometry = function (token) {
    var state = window.__appagentHighlight;
    if (!state || state.token !== token) {
        throw new Error('Highlight selection expired');
    }
    return JSON.stringify(A.geometry(state.node));
};

"""#

    /// 页面 world 的 console 代理。三条硬约定：
    /// ① 保留原函数并透传（页面自己的日志行为不变，DevTools 里照样看得到）；
    /// ② 错误用 addEventListener 而不是覆盖 window.onerror（覆盖会踩掉页面自己的兜底）；
    /// ③ 整体 try/catch —— handler 被摘掉后 postMessage 会抛，绝不能把异常扔回页面代码。
    private static let consoleProbeJS = #"""
(function () {
    if (window.__appagentWebLogInstalled) {
        return 'already-installed';
    }
    window.__appagentWebLogInstalled = true;
    var post = function (level, text) {
        try {
            window.webkit.messageHandlers.appagentWebLog.postMessage({
                level: level,
                text: String(text).slice(0, 2000)
            });
        } catch (e) {
        }
    };
    var join = function (args) {
        var parts = [];
        for (var i = 0; i < args.length; i++) {
            var a = args[i];
            try {
                parts.push(typeof a === 'string' ? a : JSON.stringify(a));
            } catch (e) {
                parts.push(String(a));
            }
        }
        return parts.join(' ');
    };
    var levels = ['log', 'info', 'warn', 'error', 'debug'];
    for (var i = 0; i < levels.length; i++) {
        (function (name) {
            var original = console[name];
            console[name] = function () {
                post(name, join(arguments));
                if (original) {
                    return original.apply(console, arguments);
                }
            };
        })(levels[i]);
    }
    window.addEventListener('error', function (e) {
        try {
            window.webkit.messageHandlers.appagentWebLog.postMessage({
                level: 'jserror',
                text: String(e.message || e.type).slice(0, 2000),
                source: String(e.filename || ''),
                line: e.lineno || 0
            });
        } catch (err) {
        }
    });
    window.addEventListener('unhandledrejection', function (e) {
        post('unhandledrejection', (e.reason && (e.reason.message || e.reason)) || 'unknown');
    });
    return 'installed';
})()
"""#

    // WEB-INSPECT-PROVIDER-APPEND
}
#endif
