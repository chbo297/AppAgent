#if canImport(WebKit)
import Foundation
import WebKit

/// Replays page-local actions on a disposable copy. No message is forwarded to the session or host.
@MainActor
final class AppAgentWorkspaceVerifier: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private var preview: SessionWorkspace
    private var cache = WorkspaceDataStore()
    private let handler: AppAgentWorkspaceSchemeHandler
    private let web: WKWebView
    private let arguments: [String: Any]
    private var completion: CheckedContinuation<JSONValue, Error>?
    private var deadline: Task<Void, Never>?
    private var started = false
    private var checkingActions = false
    private var supportsAction: ((String) -> Bool)?
    private var unsupported: Set<String> = []
    private var nativeActions: Set<String> = []
    private var skippedDuringLoad: Set<String> = []

    static func run(workspace: SessionWorkspace, layout: [String: Any], steps: [JSONValue],
                    scripts: [String] = [], remoteImages: Bool = false, supportsAction: ((String) -> Bool)? = nil) async throws -> JSONValue {
        guard workspace.h5.isShown, !(workspace.h5.files["index.html"] ?? "").isEmpty else {
            throw AppAgentWorkspaceH5Error.invalid("verify needs a visible H5 page")
        }
        let verifier = try AppAgentWorkspaceVerifier(workspace: workspace, layout: layout, steps: steps, scripts: scripts, remoteImages: remoteImages)
        verifier.supportsAction = supportsAction
        return try await verifier.replay()
    }

    private init(workspace: SessionWorkspace, layout: [String: Any], steps: [JSONValue], scripts: [String], remoteImages: Bool) throws {
        preview = workspace
        let content = try AppAgentWorkspaceH5Content(workspace: workspace, fallbackTitle: "")
        handler = AppAgentWorkspaceSchemeHandler(content: content, remoteImages: remoteImages)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(handler, forURLScheme: AppAgentWorkspaceSchemeHandler.scheme)
        let images = AppAgentWorkspaceImageSchemeHandler { _ in
            nil
        }
        configuration.setURLSchemeHandler(images, forURLScheme: AppAgentWorkspaceImageSchemeHandler.scheme)
        configuration.userContentController.addUserScript(WKUserScript(
            source: try AppAgentWorkspaceBridgeScript.source(documentID: handler.documentID, state: workspace.h5.state, data: workspace.boundData(for: "aa_h5"), shared: workspace.shared, isolated: true),
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        for source in scripts {
            configuration.userContentController.addUserScript(WKUserScript(
                source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        guard let width = layout["width"] as? NSNumber, let height = layout["height"] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else {
            throw AppAgentWorkspaceH5Error.invalid("Workspace viewport unavailable")
        }
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: width.doubleValue, height: height.doubleValue),
                        configuration: configuration)
        arguments = ["steps": try JSONSerialization.jsonObject(with: JSONEncoder().encode(steps)), "layout": layout]
        super.init()
        for name in workspace.cacheKeys.keys {
            if let address = workspace.cacheAddress(name) {
                _ = cache.bind(workspace.data[name], at: address, now: Date())
            }
        }
    }

    private func replay() async throws -> JSONValue {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                web.configuration.userContentController.add(self, name: AppAgentWorkspaceBridgeScript.messageHandlerName)
                web.navigationDelegate = self
                deadline = Task {
                    try? await Task.sleep(nanoseconds: 12_000_000_000)
                    if !Task.isCancelled {
                        finish(.failure(AppAgentWorkspaceH5Error.invalid("Workspace verification timed out")))
                    }
                }
                web.load(URLRequest(url: handler.documentURL))
            }
        } onCancel: {
            Task { @MainActor in
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<JSONValue, Error>) {
        guard let completion else {
            return
        }
        self.completion = nil
        deadline?.cancel()
        deadline = nil
        web.navigationDelegate = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: AppAgentWorkspaceBridgeScript.messageHandlerName)
        web.stopLoading()
        handler.invalidate()
        completion.resume(with: result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if !started, navigationAction.request.url == handler.documentURL, navigationAction.targetFrame?.isMainFrame == true {
            started = true
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            finish(.failure(AppAgentWorkspaceH5Error.invalid("Navigation requires a separate device check")))
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else {
            return
        }
        switch type {
        case "setShared", "setCachedData":
            guard let id = body["callID"] as? Int else { return }
            do {
                var next = preview
                try AppAgentWorkspaceBridgeScript.applyWrite(type, body: body, to: &next)
                next.resolveFields()
                next.resolveData(from: cache, previous: preview)
                if let reason = SessionWorkspaceLimits.violation(in: next) { throw SessionWorkspaceError(reason) }
                if type == "setCachedData", let key = body["key"] as? String, let address = next.cacheAddress(key) {
                    _ = cache.bind(next.data[key], at: address, now: Date())
                    cache.trim(protected: [])
                }
                preview = next
                web.callAsyncJavaScript("""
                    window.__appAgentWorkspaceState(window.appAgent.workspace.state, values, undefined, fields);
                    window.__appAgentInvokeResult(id, {ok:true, result:true});
                    """, arguments: ["id": id, "values": next.boundData(for: "aa_h5"), "fields": next.shared],
                    in: nil, in: .page, completionHandler: nil)
            } catch {
                web.callAsyncJavaScript("window.__appAgentInvokeResult(id, {ok:false, error:reason})",
                                        arguments: ["id": id, "reason": error.localizedDescription],
                                        in: nil, in: .page, completionHandler: nil)
            }
        case "verificationSteps":
            checkingActions = true
        case "invoke", "send", "requestChanges", "slotCommand", "switchView", "setDisplayState":
            if (type == "send" || type == "invoke"), let name = body["tool"] as? String,
               name.utf8.count <= 96, unsupported.count < 6, supportsAction?(name) == false {
                unsupported.insert(name)
            }
            if checkingActions {
                nativeActions.insert(type)
            } else {
                skippedDuringLoad.insert(type)
            }
            if let callID = body["callID"] as? Int {
                web.callAsyncJavaScript("window.__appAgentInvokeResult(id, {"
                                        + "ok:false, error:'Verification copy'})",
                                        arguments: ["id": callID], in: nil, in: .page, completionHandler: nil)
            }
        case "error":
            finish(.failure(AppAgentWorkspaceH5Error.invalid(body["message"] as? String ?? "Page script error")))
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(AppAgentWorkspaceH5Error.invalid("Verification WebKit process terminated")))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        web.callAsyncJavaScript(Self.replayScript, arguments: arguments, in: nil, in: .page) { result in
            self.finish(Result {
                let raw = try result.get()
                let data = try JSONSerialization.data(withJSONObject: raw)
                var report = try JSONDecoder().decode([String: JSONValue].self, from: data)
                // 只报告尝试过的调用类型。即使页面乐观更新成功，也不能据此判定原生交互通过。
                if !self.nativeActions.isEmpty || !self.unsupported.isEmpty {
                    report["domPassed"] = report["passed"]
                }
                if !self.unsupported.isEmpty {
                    report["unsupportedActions"] = .array(self.unsupported.sorted().map(JSONValue.string))
                    report["passed"] = .bool(false)
                }
                if !self.nativeActions.isEmpty {
                    report["passed"] = .bool(false)
                    report["requiresDevice"] = .array(self.nativeActions.sorted().map(JSONValue.string))
                }
                if !self.skippedDuringLoad.isEmpty {
                    report["skippedNativeDuringLoad"] = .array(self.skippedDuringLoad.sorted().map(JSONValue.string))
                }
                return .object(report)
            })
        }
    }

    private static let replayScript = """
        // Offscreen WebKit reports zero CSS safe areas. Use the captured viewport for authored
        // CSS in this disposable document only. Keep priorities, fallback expressions and text.
        function syncSafeAreas() {
            if (!layout.insets) {
                return;
            }
            const inset = /\\benv\\(\\s*safe-area-inset-(top|bottom|left|right)(?=\\s*[,)])/gi;
            function update(style) {
                if (!style?.cssText.includes("safe-area-inset-")) {
                    return;
                }
                for (const key of Array.from(style)) {
                    if (key.startsWith("--appagent-safe-") || key === "content") {
                        continue;
                    }
                    const before = style.getPropertyValue(key);
                    const after = before.replace(inset, (match, edge) =>
                        Number.isFinite(layout.insets[edge]) ? "var(--appagent-safe-" + edge : match);
                    if (before !== after) {
                        style.setProperty(key, after, style.getPropertyPriority(key));
                    }
                }
            }
            function visit(rules) {
                for (const rule of rules) {
                    update(rule.style);
                    if (rule.cssRules) {
                        visit(rule.cssRules);
                    }
                }
            }
            for (const sheet of document.styleSheets) {
                visit(sheet.cssRules);
            }
            document.querySelectorAll('[style*="safe-area-inset-"]').forEach(node => update(node.style));
        }
        syncSafeAreas();
        window.__appAgentWorkspaceLayout(layout);
        const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
        const results = [];
        function select(selector) {
            if (typeof selector !== "string" || !selector.trim()) {
                throw Error("CSS selector required");
            }
            const matches = document.querySelectorAll(selector);
            if (matches.length > 1) {
                throw Error(matches.length + " matches for " + selector + ". Use a unique selector or observe with an equals array.");
            }
            return matches[0];
        }
        function visiblePoint(node) {
            if (!node || !node.getClientRects().length) {
                return null;
            }
            const rect = node.getBoundingClientRect();
            let left = Math.max(0, rect.left), right = Math.min(innerWidth, rect.right);
            let top = Math.max(0, rect.top), bottom = Math.min(innerHeight, rect.bottom);
            if (getComputedStyle(node).visibility !== "visible") {
                return null;
            }
            for (let el = node; el; el = el.parentElement) {
                if (el !== node && el.matches("details:not([open])") && !el.querySelector(":scope > summary")?.contains(node)) {
                    return null;
                }
                const style = getComputedStyle(el);
                if (style.display === "none" || (el !== node && style.contentVisibility === "hidden") || Number(style.opacity) === 0) {
                    return null;
                }
                // The sheet clips slot tools with clip-path, which leaves DOM bounds unchanged.
                if (el.matches("[data-aa-floating][data-aa-clipped]")) {
                    const cut = parseFloat(style.getPropertyValue("--aa-tool-cut")) || 0;
                    bottom = Math.min(bottom, el.getBoundingClientRect().bottom - cut);
                }
                if (el === node) {
                    continue;
                }
                const clip = el.getBoundingClientRect();
                if (style.overflowY !== "visible") {
                    top = Math.max(top, clip.top);
                    bottom = Math.min(bottom, clip.bottom);
                }
                if (style.overflowX !== "visible") {
                    left = Math.max(left, clip.left);
                    right = Math.min(right, clip.right);
                }
            }
            if (right <= left || bottom <= top) {
                return null;
            }
            return {
                x: (left + right) / 2,
                y: (top + bottom) / 2
            };
        }
        function read(step) {
            const selector = step.observe ?? step.target;
            if (Array.isArray(step.equals)) {
                const nodes = document.querySelectorAll(selector);
                if (nodes.length > 32) {
                    throw Error("Narrow observation to at most 32 elements");
                }
                return Array.from(nodes, node => property(node, step));
            }
            return property(select(selector), step);
        }
        function property(node, step) {
            if (step.property === "visible") {
                return visiblePoint(node) !== null;
            }
            if (!node) {
                return null;
            }
            switch (step.property) {
            case "text": return node.innerText?.trim().slice(0, 512) ?? null;
            case "valid": return node.validity?.valid ?? null;
            case "height": return Math.round(node.getBoundingClientRect().height);
            case "top": return Math.round(node.getBoundingClientRect().top);
            case "open": return node.hasAttribute("data-aa-collapsed") ? false : node.open ?? null;
            case "value": case "checked": return node[step.property] ?? null;
            case "aria-current": case "aria-selected": case "aria-expanded": return node.getAttribute(step.property);
            default: throw Error("Unsupported observed property");
            }
        }
        function act(step, node = select(step.target)) {
            if (!node) {
                throw Error("Target missing");
            }
            if (step.action === "scroll") {
                node.scrollIntoView({
                    block:"center", inline:"nearest", behavior:"instant"
                });
                return;
            }
            const point = visiblePoint(node);
            if (!point) {
                const hidden = !node.getClientRects().length || getComputedStyle(node).visibility !== "visible";
                throw Error(hidden ? "Target hidden" : "Target clipped or outside viewport. Scroll first.");
            }
            const x = point.x;
            const y = point.y;
            const hit = document.elementFromPoint(x, y);
            if (!hit || !node.contains(hit) || hit.closest(":disabled,aa-tab[disabled],[inert]")) {
                throw Error("Target blocked or disabled");
            }
            function pointer(type, pos) {
                if (typeof PointerEvent === "function") {
                    hit.dispatchEvent(new PointerEvent(type, {
                        pointerId: 1, pointerType: "touch", isPrimary: true, clientX: x, clientY: pos,
                        buttons: type === "pointerup" ? 0 : 1, bubbles: true, cancelable: true
                    }));
                }
            }
            switch (step.action) {
            case "tap":
                pointer("pointerdown", y);
                pointer("pointerup", y);
                hit.dispatchEvent(new MouseEvent("click", {bubbles: true, cancelable: true, clientX: x, clientY: y}));
                return;
            case "type": case "input":
                if (!node.matches("input,textarea") || node.readOnly || typeof step.value !== "string") {
                    throw Error("Editable input and value required");
                }
                node.value = step.value;
                node.dispatchEvent(new Event("input", {bubbles: true}));
                if (step.action === "input") {
                    node.dispatchEvent(new Event("change", {
                        bubbles: true
                    }));
                }
                return;
            case "dragUp": case "dragDown":
                const end = Math.max(1, Math.min(innerHeight - 1, y + (step.action === "dragUp" ? -80 : 80)));
                // 合成触摸在同一任务内派发，按均匀滑动提供时间戳，避免速度取决于机器负载。
                let time = performance.now();
                for (const [type, pos] of [["touchstart", y], ["touchmove", (y + end) / 2], ["touchmove", end], ["touchend", end]]) {
                    pointer(type === "touchstart" ? "pointerdown" : type === "touchend" ? "pointerup" : "pointermove", pos);
                    const event = new Event(type, {bubbles: true, cancelable: true});
                    Object.defineProperty(event, "timeStamp", {
                        value: time
                    });
                    time += 32;
                    const point = {identifier: 1, target: hit, clientX: x, clientY: pos, pageX: x + scrollX, pageY: pos + scrollY};
                    Object.assign(event, {touches: type === "touchend" ? [] : [point], changedTouches: [point]});
                    hit.dispatchEvent(event);
                }
                return;
            default: throw Error("Unsupported action");
            }
        }
        function matches(step, before, after) {
            if (after === null) {
                return false;
            }
            if ("equals" in step) {
                return JSON.stringify(after) === JSON.stringify(step.equals);
            }
            if (before === after) {
                return false;
            }
            if (step.change === "different") {
                return true;
            }
            if (typeof before !== "number" || typeof after !== "number") {
                return false;
            }
            return step.change === "increase" ? after > before : after < before;
        }
        // Layout hints never decide whether a page may be saved.
        // Keep one message per conflict across the initial and final checks, with the latest measurements.
        const warnings = new Map();
        function warn(message, measurement) {
            warnings.set(message, measurement ? message+" ("+measurement+")" : message);
        }
        function overlap(a, b) {
            const w = Math.min(a.right,b.right) - Math.max(a.left,b.left);
            const h = Math.min(a.bottom,b.bottom) - Math.max(a.top,b.top);
            return w > 0 && h > 0 ? [w,h] : null;
        }
        function dimensions(size) {
            return size && size.map(Math.round).join("×")+"px";
        }
        const glassSelector = '\(AppAgentWorkspaceGlassBridge.selector)';
        function inspectGlass(node, style, label) {
            const surface = node.closest(glassSelector);
            if (!surface || (surface !== node && (!node.matches("button,aa-tab") ||
                !surface.matches('[data-aa-floating],[data-appagent-glass="interactive"]')))) {
                return;
            }
            const color = style.backgroundColor;
            const alpha = color.startsWith("rgba(") ? parseFloat(color.split(",").pop()) : 1;
            const filter = style.backdropFilter || style.webkitBackdropFilter;
            if (alpha * Number(style.opacity) >= 0.8 || (filter && filter !== "none")) {
                warn(label+" masks native glass. Use a transparent background without CSS blur.");
            }
            if (["Top","Bottom","Left","Right"].some(side => parseFloat(style["border"+side+"Width"]) > 0)) {
                warn(label+" adds a glass border. Keep only if intended.");
            }
        }
        // Component suggestions are optional. Only occupied, overlapping controls produce warnings.
        const componentHints = new Set();
        const initialGaps = new WeakMap();
        // In the existing disposable copy only. A normal sheet with header needs no probe.
        function inspectPanelMotion() {
            if (!layout.hasSlot || !layout.prefersViewportSheet) {
                return;
            }
            const main = document.querySelector('details[data-appagent-sheet][data-appagent-sheet-layout="viewport"]');
            let panel = main;
            if (!main) {
                if (document.querySelector("details[data-appagent-sheet]")) {
                    return;
                }
                // Only consider a wide bottom overlay with scrollable content. No full-page lists.
                let node = document.elementFromPoint(innerWidth / 2, innerHeight * .84);
                let scrolling = false;
                while (node && node !== document.body) {
                    const style = getComputedStyle(node);
                    const r = node.getBoundingClientRect();
                    scrolling ||= ["auto","scroll"].includes(style.overflowY) && r.width >= innerWidth * .6;
                    if (scrolling && ["absolute","fixed"].includes(style.position) &&
                        r.top >= innerHeight * .2 && r.height >= innerHeight * .18 &&
                        r.width >= innerWidth * .72 && r.bottom >= innerHeight * .88) {
                        panel = node;
                        break;
                    }
                    node = node.parentElement;
                }
            }
            if (!panel || panel.dataset.appagentSnaps?.trim().split(/\\s+/).length === 1) {
                return;
            }
            const top = panel.getBoundingClientRect().top;
            if (top < innerHeight * .25 || top > innerHeight * .9) {
                return;
            }
            let bar;
            // A separate top search bar and a bottom toolbar do not belong to this panel.
            const candidate = document.elementFromPoint(innerWidth / 2, top - 26);
            for (let node = candidate; node && node !== document.body; node = node.parentElement) {
                const r = node.getBoundingClientRect();
                if (node.closest("[data-aa-above]")) {
                    break;
                }
                if (r.width >= innerWidth * .55 && r.height >= 30 && r.height <= 90 &&
                    top - r.bottom >= -4 && top - r.bottom <= 22 &&
                    (node.matches("input,button,[role=search],[role=searchbox]") ||
                    node.querySelector("input,button,[role=searchbox]"))) {
                    bar = [node,r.top];
                    break;
                }
            }
            if (main && !bar) {
                return;
            }
            const target = main?.firstElementChild || panel;
            try {
                act({
                    action:"dragUp"
                },target);
            } catch {
                return;
            }
            const dy = panel.getBoundingClientRect().top - top;
            if (!main && Math.abs(dy) < 2) {
                warn("Bottom panel stayed fixed on drag. If movable, use h5.sheet with attached search in summary.",
                     "top "+Math.round(top)+"px");
            }
            if (bar && dy < -12 && getComputedStyle(bar[0]).visibility === "visible") {
                const barDY = bar[0].getBoundingClientRect().top - bar[1];
                if (Math.abs(barDY - dy) > 8) {
                    warn("Bar above panel did not follow. Put attached controls in summary or use data-aa-above.",
                         "bar moved "+Math.round(barDY)+"px, panel "+Math.round(dy)+"px");
                }
            }
        }
        // Inspect the final layout once, including verification runs with interaction steps.
        function materialHint() {
            if (!layout.hasSlot) {
                return;
            }
            const opaque = 'details[data-appagent-sheet-material="solid"]:not([data-aa-fading])';
            const glassField = '[data-aa-field]:not([data-aa-field="plain"]):is([data-aa-material="glass"],[data-aa-material="clear"],[data-aa-material="blur"])';
            for (const field of document.querySelectorAll(opaque + " " + glassField)) {
                const rect = field.getBoundingClientRect();
                if (rect.width && rect.height && rect.top < innerHeight && rect.bottom > 0 &&
                    getComputedStyle(field).visibility === "visible") {
                    return "Solid sheet blocks the field backdrop. Omit solid for native glass.";
                }
            }
            const plain = '[data-aa-floating="plain"],[data-aa-field="plain"],details[data-appagent-sheet-material="plain"],body > aa-tabbar[material="plain"]:not([variant="inline"],[variant="full"])';
            let count = 0;
            for (const surface of document.querySelectorAll(plain)) {
                const style = getComputedStyle(surface);
                if (!surface.offsetWidth || style.visibility === "hidden") {
                    continue;
                }
                const blur = style.backdropFilter || style.webkitBackdropFilter;
                const color = style.backgroundColor;
                const alpha = color.startsWith("rgba(") ? parseFloat(color.split(",").pop()) : 1;
                if (blur?.includes("blur(") || (alpha > 0 && alpha < 1 && ++count === 2)) {
                    return "For native glass, omit plain and CSS blur. Use --aa-tint for color.";
                }
            }
        }
        function inspectControls() {
            const sheet = document.querySelector("details[data-appagent-sheet]");
            const panel = sheet?.getBoundingClientRect();
            const edge = panel?.top;
            const expanded = sheet?.matches('[data-appagent-sheet-layout="viewport"][data-appagent-sheet-size="large"]');
            const groups = new Set();
            const buttons = document.querySelectorAll("button,[role=tab],nav a");
            for (const button of Array.from(buttons).slice(0,256)) {
                const parent = button.parentElement;
                const r = button.getBoundingClientRect();
                if (!parent || !r.width || !r.height || r.top >= innerHeight || r.bottom <= 0 ||
                    getComputedStyle(button).visibility !== "visible") {
                    continue;
                }
                if (parent.matches("nav,.nav,.tabbar,[role=tablist]") &&
                    parent.children.length >= 3 && r.top > innerHeight * .65 &&
                    parent.querySelector('[aria-current],[aria-selected],.active') && !parent.closest("aa-tabbar")) {
                    componentHints.add("Bottom tabs: <aa-tabbar><aa-tab selected>…</aa-tab>…</aa-tabbar> [h5.tabbar]");
                }
                if (!layout.hasSlot || sheet?.contains(button) || r.width > 96 || r.height > 96) {
                    continue;
                }
                const anchor = button.closest("[data-aa-above]");
                let group = anchor || button;
                if (!anchor) {
                    for (let depth = 0; depth < 3 && group; depth++) {
                        if (["absolute","fixed"].includes(getComputedStyle(group).position)) {
                            break;
                        }
                        group = group.parentElement;
                    }
                    if (!group || !["absolute","fixed"].includes(getComputedStyle(group).position)) {
                        continue;
                    }
                    const bounds = group.getBoundingClientRect();
                    if (bounds.width > 120 || bounds.height > 260) {
                        continue;
                    }
                }
                const bounds = group.getBoundingClientRect();
                if (!groups.has(group) && !button.closest(glassSelector + ",[data-aa-floating],[data-aa-button]") &&
                    group.querySelectorAll("button").length > 1 && group.querySelector("aa-icon,svg,img")) {
                    componentHints.add("Shared glass: <div data-aa-floating>…</div> [h5.floating]");
                }
                groups.add(group);
                const x = r.left + r.width / 2;
                const hit = document.elementFromPoint(x,r.bottom - 2);
                // Independent controls can sit entirely behind a fully expanded sheet even
                // without the floating component. Preserve warnings for real partial overlaps.
                if (expanded && r.top >= edge && r.bottom <= panel.bottom &&
                    r.left >= panel.left && r.right <= panel.right && sheet.contains(hit) &&
                    sheet.contains(document.elementFromPoint(x,r.top + 2))) {
                    continue;
                }
                const cover = hit?.closest('details[data-appagent-sheet],section,aside,[role=dialog]');
                if (cover && !button.contains(hit) && !cover.contains(button) && visiblePoint(button)) {
                    warn((button.getAttribute("aria-label") || button.id || "Button").slice(0,40) +
                         " partially covered by panel. Place its group above the sheet with data-aa-above.",
                         dimensions(overlap(r, cover === sheet ? panel : cover.getBoundingClientRect())));
                }
                if (sheet && !anchor) {
                    const gap = edge - bounds.bottom;
                    if (!initialGaps.has(group) && gap >= 0 && gap <= 28) {
                        initialGaps.set(group,gap);
                    }
                    if (initialGaps.has(group) && gap < -2 && Math.abs(gap-initialGaps.get(group)) > 8) {
                        warn("Controls no longer follow the sheet after dragging. Use data-aa-above.",
                             "gap "+Math.round(initialGaps.get(group))+" → "+Math.round(gap)+"px");
                    }
                }
            }
        }
        function inspectSlotBackground() {
            if (!layout.hasSlot) {
                return;
            }
            // Hit testing ignores pointer-events:none, but a solid background still covers the native view.
            const anchor = document.querySelector("[data-appagent-slot]");
            for (let node = anchor || document.body; node; node = node.parentElement) {
                const style = getComputedStyle(node);
                const image = style.backgroundImage;
                const solidGradient = image.includes("gradient(") && !image.includes("rgba(") && !image.includes("transparent");
                if ((style.backgroundColor.startsWith("rgb(") || solidGradient) && Number(style.opacity) === 1 &&
                    style.display !== "contents" && style.backgroundClip !== "text") {
                    const label = node === anchor ? "Slot anchor" : node.localName;
                    warn(label+" background may hide the native slot. Keep the slot area transparent and color only panels.");
                    return;
                }
            }
        }
        // Equal button boxes can still center different amounts of text below their icons.
        // Compare the outer artwork boxes, not the ink or glyph sizes inside them.
        function inspectIconRow(peers, button, rect, style, label) {
            const parent = button.parentElement, face = button.firstElementChild;
            const artwork = "aa-icon,img,svg";
            // A square artwork box can contain a single text symbol instead of an image.
            if (!parent || !face || !(face.matches(artwork) || face.querySelector(artwork) ||
                /^\\p{S}\\uFE0F?$/u.test(face.textContent.trim()))) {
                return;
            }
            const group = getComputedStyle(parent);
            if (!["flex","inline-flex","grid","inline-grid"].includes(group.display) ||
                (group.display.includes("flex") && !group.flexDirection.startsWith("row"))) {
                return;
            }
            const box = face.getBoundingClientRect();
            if (box.width < 20 || Math.abs(box.width-box.height) > 2 || rect.height < box.height+12 ||
                !visiblePoint(face)) {
                return;
            }
            const icon = getComputedStyle(face);
            if ([style,icon].some(s => s.transform !== "none" || ["absolute","fixed"].includes(s.position))) {
                return;
            }
            const insets = [style.paddingTop, style.paddingBottom, style.justifyContent, style.alignItems,
                            icon.marginTop, icon.marginBottom, icon.position, icon.top].join("|");
            const peer = peers.get(parent);
            peers.set(parent, {rect, box, insets, label});
            if (!peer || insets !== peer.insets || Math.abs(rect.top-peer.rect.top) > 2 ||
                Math.abs(rect.width-peer.rect.width) > 2 || Math.abs(rect.height-peer.rect.height) > 2 ||
                Math.abs(box.width-peer.box.width) > 2 || Math.abs(box.height-peer.box.height) > 2) {
                return;
            }
            const delta = Math.abs(box.top-peer.box.top);
            if (delta > 3) {
                warn("Icon tops differ by "+Math.round(delta)+"px between "+peer.label+" and "+label+".");
            }
        }
        function inspectLayout() {
            inspectSlotBackground();
            inspectControls();
            const controls = "aa-tab,aa-label,aa-icon,button,[role=tab],[aria-current],nav a," + glassSelector;
            const iconPeers = new Map();
            let remaining = 512;
            for (const node of document.querySelectorAll(controls)) {
                if (warnings.size >= 6 || remaining-- <= 0) {
                    break;
                }
                const rect = node.getBoundingClientRect();
                if (!rect.width || !rect.height || rect.bottom <= 0 || rect.top >= innerHeight || !visiblePoint(node)) {
                    continue;
                }
                const text = node.textContent.trim();
                const label = node.id ? "#"+node.id.slice(0,40) : node.localName+" "+text.slice(0,16);
                const icon = node.matches("aa-icon") ? node : node.shadowRoot?.querySelector("aa-icon");
                if (icon?.hasAttribute("data-aa-missing") && !icon.hasAttribute("src")
                    && !icon.getAttribute("name")?.startsWith("host:")) {
                    warn(label+" missing symbol "+String(icon.getAttribute("name")).slice(0,64));
                }
                if (node.matches("aa-icon")) {
                    continue;
                }
                const glyph = /^[\\u2300-\\u23ff\\u25a0-\\u25ff\\u2600-\\u27bf\\u2b00-\\u2bff]|[\\uD83C-\\uD83E][\\uDC00-\\uDFFF]/;
                if (text.length <= 24 && glyph.test(text) && !node.querySelector("svg,img,aa-icon") && !icon) {
                    warn(label+' placeholder glyph. Use aa-icon with a matching SF Symbol [h5.icon].');
                }
                const style = getComputedStyle(node);
                if (node.matches("button") && text) {
                    inspectIconRow(iconPeers, node, rect, style, label);
                }
                if (layout.hasSlot) {
                    inspectGlass(node, style, label);
                }
                if (node.clientWidth && node.scrollWidth > node.clientWidth+2 && ["hidden","clip"].includes(style.overflowX)
                    && style.textOverflow !== "ellipsis") {
                    warn(label+" content clipped horizontally", node.scrollWidth+" > "+node.clientWidth+"px");
                }
                if (node.clientHeight && node.scrollHeight > node.clientHeight+2 && ["hidden","clip"].includes(style.overflowY)) {
                    warn(label+" content clipped vertically", node.scrollHeight+" > "+node.clientHeight+"px");
                }
                if (!node.matches("aa-tab[selected],[aria-selected=true],[aria-current]:not([aria-current=false]),nav .active,.nav .active,.tabbar .active")) {
                    continue;
                }
                const parent = node.parentElement;
                if (!parent?.matches("nav,.nav,.tabbar,aa-tabbar,[role=tablist]") || parent.children.length < 2) {
                    continue;
                }
                const bar = parent.getBoundingClientRect();
                const padding = parent.matches("aa-tabbar") ? getComputedStyle(parent) : null;
                const top = Math.round(rect.top - bar.top - (parseFloat(padding?.paddingTop) || 0));
                const bottom = Math.round(bar.bottom - rect.bottom - (parseFloat(padding?.paddingBottom) || 0));
                if (rect.height >= bar.height*0.65 && Math.abs(top-bottom) > 2) {
                    warn(label+" selected inset top/bottom "+top+"/"+bottom+"px; check centering");
                }
                for (const sibling of parent.children) {
                    if (sibling === node || !sibling.matches(controls)) {
                        continue;
                    }
                    const size = overlap(rect,sibling.getBoundingClientRect());
                    if (size && size[0] > 2 && size[1] > 2) {
                        warn(label+" overlaps another tab", dimensions(size));
                        break;
                    }
                }
            }
        }

        // 完成首轮排版和初始化产生的微任务，再按消息顺序划分用户操作。
        await document.fonts.ready;
        await pause(0);
        inspectLayout();
        window.webkit.messageHandlers.\(AppAgentWorkspaceBridgeScript.messageHandlerName).postMessage({type:"verificationSteps"});
        for (let i = 0; i < steps.length; i++) {
            let step = steps[i];
            const result = {
                step: i + 1, passed: false
            };
            results.push(result);
            try {
                // 操作和紧随其后的断言共用一次观察，不能把没有检查的操作当成通过。
                const next = steps[i + 1];
                if (step.action !== "assert" && !("equals" in step) && !("change" in step)
                    && next?.action === "assert" && "equals" in next && !("change" in next)) {
                    step = {
                        ...step, observe:next.observe ?? next.target, property:next.property, equals:next.equals
                    };
                    i++;
                    result.assertStep = i + 1;
                }
                if (("equals" in step) === ("change" in step)
                    || ("change" in step && !["increase", "decrease", "different"].includes(step.change))) {
                    throw Error("Set equals (expected value) or change (different, increase, decrease)");
                }
                result.before = read(step);
                if (step.action === "assert") {
                    if (!("equals" in step)) {
                        throw Error("assert requires equals");
                    }
                    result.after = result.before;
                    result.passed = matches(step, result.before, result.after);
                    if (!result.passed) {
                        throw Error("Expected state was not observed");
                    }
                    continue;
                }
                const field = step.action === "input" || step.action === "type" ? select(step.target) : null;
                const priorInput = field?.value;
                act(step);
                const until = Date.now() + 850;
                do {
                    await pause(40);
                    result.after = read(step);
                    result.changed = JSON.stringify(result.before) !== JSON.stringify(result.after);
                    result.passed = matches(step, result.before, result.after)
                        && (result.changed || (field && field.value !== priorInput) || step.action === "scroll");
                } while (!result.passed && Date.now() < until);
                if (!result.passed) {
                    result.error = !result.changed && matches(step, result.before, result.after)
                        ? "Already matched before action. Observe a change or use assert."
                        : "Expected value or change not observed";
                }
                if (field && field.value !== step.value) {
                    result.value = field.value;
                    result.valid = field.validity.valid;
                    if (!result.passed && step.action === "input") {
                        result.error += ". Input committed. Use type for the pre-commit value.";
                    }
                }
            } catch (error) {
                result.error = String(error).slice(0, 256);
            }
            if (!result.passed) {
                // Preserve the failed observation in compact receipts, without repeating input values.
                result.action = String(step.action ?? "").slice(0, 24);
                result.selector = String(step.observe ?? step.target ?? "").slice(0, 96);
                result.property = String(step.property ?? "").slice(0, 32);
                if (typeof step.equals === "boolean" || typeof step.equals === "number") {
                    result.expected = step.equals;
                } else if (Array.isArray(step.equals) && Array.isArray(result.after)) {
                    const actual = result.after;
                    if (step.equals.length !== actual.length) {
                        result.error += " Count mismatch (expected " + step.equals.length + ", observed " + actual.length + ").";
                    } else {
                        const index = actual.findIndex((value, i) => JSON.stringify(value) !== JSON.stringify(step.equals[i]));
                        if (index >= 0) {
                            result.error += " First mismatch at index " + index + " (zero-based).";
                        }
                    }
                }
                break;
            }
        }
        const report = {
            scope: "isolated_workspace_dom", passed: results.every(step => step.passed), steps: results
        };
        if (steps.length) {
            inspectLayout();
        }
        if (!steps.length) {
            inspectPanelMotion();
        }
        const hint = materialHint();
        const tips = steps.length ? [] : Array.from(componentHints);
        if (hint) {
            tips.push(hint);
        }
        if (tips.length) {
            report.componentHints = tips;
        }
        if (warnings.size) {
            report.layoutWarnings = Array.from(warnings.values()).slice(0,6);
        }
        return report;
        """
}
#endif
