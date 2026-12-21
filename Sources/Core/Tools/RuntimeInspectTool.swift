//
//  RuntimeInspectTool.swift
//  AppAgent — 宿主能力层
//
//  宿主 app 的原生运行时能力，按用途拆成两个工具，共用同一个 RuntimeInspectProvider：
//    · app_ui（`RuntimeInspectTool.ui(provider:)`）：看界面、像用户一样操作（点按、切页、滚动）。
//      日常常用，一直暴露给模型。
//    · app_runtime_inspect（`RuntimeInspectTool(provider:)`）：读写内存里的对象、反射调用、改视图属性。
//      属于调试能力，放在按需加载的 debug 组。
//

import Foundation

public struct RuntimeInspectTool: ToolProtocol, SessionUIBoundTool {
    /// 两个工具各自负责的能力。
    public enum Facet: Sendable {
        /// 看界面与模拟用户操作。
        case ui
        /// 内存对象读写、反射与视图属性修改。
        case objects
    }

    public static let uiToolName = "app_ui"
    public static let objectsToolName = "app_runtime_inspect"

    public static let uiOperations = ["ui_hierarchy", "view_tree", "view_find", "view_info",
                                      "view_activate", "page_navigate", "page_scroll"]

    public static let objectOperations = ["get_object_property", "class_list", "method_list", "property_list",
                                          "set_object_property", "set_view_property", "invoke_view_method", "invoke_method"]

    public let facet: Facet

    public var name: String {
        facet == .ui ? Self.uiToolName : Self.objectsToolName
    }

    public var description: String {
        switch facet {
        case .ui:
            return """
                Inspect and operate native UI. For a field, use view_find with a short label or unit. For pixels use screenshot, for H5 use web inspection.
                """
        case .objects:
            let base = "Inspect runtime objects, edit properties or call methods. For UI classes use app_ui with includeClasses=true."
            guard directCompletion != nil else {
                return base
            }
            return base + " Mark _completesTask only for a single temporary text or visibility edit on a known target. "
                + "Omit for persistence, visual checks, explanations or further work."
        }
    }

    public var directCompletion: Tool.CompletionHandler? {
        guard facet == .objects, provider is any ViewPropertyReceiptProvider else {
            return nil
        }
        return ViewPropertyReadback.confirm
    }

    public var usageGuide: String? {
        facet == .ui ? Self.uiGuide : Self.objectsGuide
    }

    // 仅描述本次发给模型的参数。执行时仍要检查实际安装的工具和宿主授权。
    private var offersClassDetails = false

    static func configureUIParameters(in tools: inout [any ToolProtocol]) {
        guard let index = tools.firstIndex(where: {
            $0.name == uiToolName
        }), var ui = tools[index] as? RuntimeInspectTool else {
            return
        }
        ui.offersClassDetails = tools.contains { tool in
            (tool as? RuntimeInspectTool)?.facet == .objects
        }
        tools[index] = ui
    }

    public var parameters: Tool.Schema {
        switch facet {
        case .ui:
            var fields: [String: JSONSchema] = [
                "scope": HostInspectionScope.parameter,
                "op": .string(enumValues: Self.uiOperations),
                "detail": .string(description: "ui_hierarchy. full can be large.",
                                  enumValues: ["summary", "full"],
                                  defaultValue: .string("summary")),
                "path": .string(description: "Path from ui_hierarchy, view_tree or view_find."),
                "maxDepth": .integer(description: "view_tree, default 12.", minimum: 1, maximum: 40),
                "text": .string(description: "Required for view_find: words shown in the view."),
                "target": .string(description: "page_navigate: tab:<title or index>, pop, popToRoot or dismiss."),
                "event": .string(description: "view_activate, default touchUpInside.",
                                 enumValues: ["touchUpInside", "touchDown", "touchUpOutside",
                                              "valueChanged", "primaryActionTriggered"]),
                "direction": .string(description: "Required for page_scroll.",
                                     enumValues: ["up", "down", "left", "right"]),
                "amount": .number(description: "Screens to scroll, default 1.")
            ]
            if offersClassDetails {
                fields["includeClasses"] = .boolean(description: "Include implementation details on UI reads only.")
            }
            return Tool.Schema(properties: fields, required: ["op"])
        case .objects:
            return Tool.Schema(
                properties: [
                    "scope": HostInspectionScope.parameter,
                    "op": .string(description: "Operation; see the usage guide for what each one needs.",
                                  enumValues: Self.objectOperations),
                    "_why": .string(description: "One sentence shown to the user when approval is needed. Give it for invoke_view_method / invoke_method."),
                    "path": .string(description: "View path from app_ui."),
                    "key": .string(description: "set_view_property property: frame, bounds, center, alpha, hidden, cornerRadius, backgroundColor, text; other names go through KVC."),
                    "value": .string(description: "New value for set_view_property / set_object_property, always as a string: rect \"x,y,w,h\", point \"x,y\", color \"#RRGGBB\" or \"#RRGGBBAA\", bool \"true\"/\"false\", numbers as text."),
                    "class": .string(description: "Class name for method_list / property_list / invoke_method, and optional root for get_object_property / set_object_property. Short Swift names work."),
                    "keyPath": .string(description: "get_object_property / set_object_property key path from the top visible page (or from 'class'), e.g. \"viewModel.items.0.name\" or \"tabBarController.selectedIndex\"."),
                    "filter": .string(description: "class_list only, required: class-name substring such as the app's prefix."),
                    "selector": .string(description: "invoke_view_method / invoke_method selector, e.g. \"setNeedsLayout\" or \"setTitle:forState:\"."),
                    "arguments": .array(description: "invoke_view_method / invoke_method arguments, one JSON value per selector argument, e.g. [\"Hi\", 0]. Omit for none.")
                ],
                required: ["op"]
            )
        }
    }

    public let group = "host-runtime"

    /// 调试能力按需加载；看界面与模拟用户操作一直暴露。
    public var deferredGroup: String? {
        facet == .objects ? ToolGroups.debug : nil
    }

    public let safetyLevel: Tool.SafetyLevel = .moderate

    /// 按操作区分只读、属性修改和方法调用。
    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments["op"]?.stringValue {
        case "ui_hierarchy", "view_tree", "view_find", "view_info",
             "class_list", "method_list", "property_list", "get_object_property":
            return .safe
        case "set_view_property", "set_object_property":
            return .moderate
        // 模拟用户操作等价于用户自己点/滑了一下：宿主的 delegate、埋点、拦截逻辑全都照常
        // 跑，能做的事不超过一个真实用户。所以按普通改动对待，不再弹授权卡；
        // `toolMutationPolicy == .readOnly` 的硬边界仍然拦得住它们。
        case "view_activate", "page_navigate", "page_scroll":
            return .moderate
        case "invoke_view_method", "invoke_method":
            return .sensitive
        default:
            return .moderate
        }
    }

    private let provider: RuntimeInspectProvider
    @TaskLocal private static var activeUIAction: SessionUIOperationBinding?

    /// Called again at the actual UIKit operation in case a host delegate rebinds the UI synchronously.
    @MainActor
    public static var allowsUIAction: Bool {
        !Task.isCancelled && (activeUIAction?.isCurrent ?? true)
    }

    private func performUIAction(
        _ binding: SessionUIOperationBinding?, arguments: [String: JSONValue], context: HostInspectionContext,
        perform: @MainActor @Sendable () throws -> String
    ) async throws -> Tool.Output {
        guard let binding else { return .error("not_foreground") }
        return try await binding.commit(self, arguments: arguments) {
            guard let chain = binding.session.decisionPolicyChain() else { throw HostInspectionError.denied }
            try HostInspectionAccess.checkBoundaries(scope: context.scope, isMutation: true, chain: chain)
            return try Self.$activeUIAction.withValue(binding) { mutationOutput(try perform()) }
        } ?? .error("not_foreground")
    }

    /// 调试工具 app_runtime_inspect：内存对象读写、反射、视图属性修改。
    public init(provider: RuntimeInspectProvider) {
        self.init(provider: provider, facet: .objects)
    }

    /// 日常工具 app_ui：看界面、模拟用户操作。
    public static func ui(provider: RuntimeInspectProvider) -> RuntimeInspectTool {
        RuntimeInspectTool(provider: provider, facet: .ui)
    }

    init(provider: RuntimeInspectProvider, facet: Facet) {
        self.provider = provider
        self.facet = facet
    }

    /// `invoke_view_method` 里有两类拒绝理由不需要执行就能判定：选择器不在受限作用域的白名单里，
    /// 以及签名带原始类型（反射只能传对象）。把它们提到授权之前，用户就不用再为一个
    /// 注定失败的调用点「允许」——真机实测那一次点掉了 4.9 秒，点完才报错。
    ///
    /// 提权作用域（appagent / all）不在这里判：它本身要走一次授权，那是它应有的流程。
    public func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String? {
        guard facet == .objects, arguments["op"]?.stringValue == "invoke_view_method" else {
            return nil
        }
        guard (arguments["scope"]?.stringValue ?? "host") == "host" else { return nil }
        guard let path = arguments["path"]?.stringValue, !path.isEmpty else { return nil }
        guard let selector = arguments["selector"]?.stringValue, !selector.isEmpty else {
            return "'selector' is required for invoke_view_method"
        }
        let argsJSON = Self.invocationArgumentsJSON(arguments)
        let argCount = ((try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8))) as? [Any])?.count ?? 0
        // 预检本身不申请授权，所以直接用默认的 host 作用域上下文。
        return await provider.invocationRejection(
            path: path, className: nil, selector: selector,
            argumentCount: argCount, context: HostInspectionContext()
        )
    }

    /// The provider reports failures as sentinel strings. Surface those as tool
    /// errors so the model cannot mistake "(class not found: X)" for an answer.
    private func output(_ text: String) -> Tool.Output {
        let failurePrefixes = [
            "(class not found", "(no view at path", "(selector ", "(no target)",
            "(no windows)", "(no key window)", "(no target object for KVC",
            "Invoke failed:", "Failed to set ", "Failed to read ", "Inspection denied:"
        ]
        return failurePrefixes.contains(where: { text.hasPrefix($0) }) ? .error(text) : .text(text)
    }

    /// 写类操作（`set_view_property` / `set_object_property`）的判定反过来做：**成功必须以 `OK.` 开头**。
    /// 靠「失败前缀清单」认失败太脆——provider 的失败文案有一堆形态
    /// （`Invalid rect '…'`、`Invalid alpha '…'`、`UIView has no text/title to set.`…），
    /// 漏一个就会把一次没生效的修改当成成功交给模型。
    private func mutationOutput(_ text: String) -> Tool.Output {
        text.hasPrefix("OK.") ? .text(text) : .error(text)
    }

    public func usesSessionUI(arguments: [String: JSONValue]) -> Bool {
        facet == .ui && safetyLevel(for: arguments) != .safe
    }

    public func inspectionRole(for arguments: [String: JSONValue]) -> Tool.InspectionRole {
        if facet == .ui, safetyLevel(for: arguments) == .safe {
            return .read
        }
        return arguments["op"] == .string("set_view_property") ? .finalAction : .none
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        let op = arguments["op"]?.stringValue ?? ""
        let owned = facet == .ui ? Self.uiOperations : Self.objectOperations
        guard owned.contains(op) else {
            let other = facet == .ui ? Self.objectOperations : Self.uiOperations
            if other.contains(op) {
                let otherName = facet == .ui ? Self.objectsToolName : Self.uiToolName
                return .error("op '\(op)' belongs to \(otherName).")
            }
            return .error("unknown op: \(op)")
        }
        let className = arguments["class"]?.stringValue
        guard let depth = ToolArgumentValues.integer(arguments, "maxDepth", default: 12, range: Int.min...Int.max) else {
            return .error("'maxDepth' must be a finite, representable integer.")
        }
        let isMutation = safetyLevel(for: arguments) != .safe
        let targetsUI = usesSessionUI(arguments: arguments)
        let uiBinding = targetsUI ? await SessionUIOperationBinding.originating(for: self, session: session) : nil
        if targetsUI, uiBinding == nil {
            return .error("not_foreground")
        }
        let includeClasses = arguments["includeClasses"] == .bool(true)
        if includeClasses {
            guard facet == .ui, !isMutation else {
                return .error("includeClasses is only valid for app_ui reads.")
            }
            guard let runtime = session.tool(named: Self.objectsToolName) as? RuntimeInspectTool,
                  runtime.facet == .objects, runtime.enabled else {
                return .error("Omit includeClasses for this read. Use it only when app_runtime_inspect is listed. "
                    + "Loading debug takes effect on the next request.")
            }
            try await ToolExecutionAccess.requireAllowed(runtime, arguments: arguments, session: session)
        }
        let authorizedContext = try await HostInspectionAccess.context(
            arguments: arguments, session: session, tool: includeClasses ? Self.objectsToolName : name,
            isMutation: isMutation
        ).withPerspective(facet == .ui && !includeClasses ? .product : .implementation)
        if let target = uiBinding?.sceneIdentifier, let authorized = authorizedContext.sceneIdentifier,
           target != authorized {
            throw HostInspectionError.denied
        }
        let context = uiBinding.map { binding in
            HostInspectionContext(scope: authorizedContext.scope,
                                  sceneIdentifier: binding.sceneIdentifier ?? authorizedContext.sceneIdentifier,
                                  perspective: authorizedContext.perspective)
        } ?? authorizedContext
        switch op {
        case "ui_hierarchy":
            // 默认只给摘要。全量在真实 app 里几十 KB，一次就能把上下文吃光，
            // 需要细节应该顺着摘要里的 path 走 view_tree / view_info 二次调用。
            let detail = arguments["detail"]?.stringValue ?? "summary"
            switch detail {
            case "summary":
                return output(await provider.uiHierarchySummary(context: context))
            case "full":
                return output(await provider.uiHierarchy(context: context))
            default:
                return .error("Unknown detail '\(detail)'. Use 'summary' (default) or 'full'.")
            }
        case "view_tree":
            let path = arguments["path"]?.stringValue ?? ""
            return output(await provider.viewSubtree(path: path, maxDepth: max(1, min(40, depth)), context: context))
        case "view_find":
            guard let text = arguments["text"]?.stringValue,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .error("'text' is required for view_find")
            }
            return output(await provider.findViews(text: text, context: context))
        case "view_info":
            guard let path = arguments["path"]?.stringValue else { return .error("'path' is required for view_info") }
            return output(await provider.viewInfo(path: path, context: context))
        case "set_view_property":
            guard let path = arguments["path"]?.stringValue else {
                return .error("'path' is required for set_view_property")
            }
            guard let key = arguments["key"]?.stringValue else {
                return .error("'key' is required for set_view_property")
            }
            guard let value = Self.scalarText(arguments["value"]) else {
                return .error("'value' is required for set_view_property")
            }
            if let writer = provider as? any ViewPropertyReceiptProvider {
                let result = await writer.writeViewProperty(path: path, key: key, value: value, context: context)
                if case .text(let message) = result {
                    return mutationOutput(message)
                }
                return result
            }
            return mutationOutput(await provider.setViewValue(path: path, key: key, value: value, context: context))
        case "invoke_view_method":
            guard let path = arguments["path"]?.stringValue else {
                return .error("'path' is required for invoke_view_method")
            }
            guard let selector = arguments["selector"]?.stringValue else {
                return .error("'selector' is required for invoke_view_method")
            }
            let argsJSON = Self.invocationArgumentsJSON(arguments)
            return output(await provider.invokeOnView(path: path, selector: selector, argumentsJSON: argsJSON, context: context))

        case "view_activate":
            guard let path = arguments["path"]?.stringValue else { return .error("'path' is required for view_activate") }
            return try await performUIAction(uiBinding, arguments: arguments, context: context) {
                provider.activateView(path: path, event: arguments["event"]?.stringValue, context: context)
            }
        case "page_navigate":
            guard let target = arguments["target"]?.stringValue else {
                return .error("'target' is required for page_navigate (e.g. \"tab:Profile\", \"pop\", \"dismiss\")")
            }
            return try await performUIAction(uiBinding, arguments: arguments, context: context) {
                provider.navigatePage(target: target, context: context)
            }
        case "page_scroll":
            guard let direction = arguments["direction"]?.stringValue else {
                return .error("'direction' is required for page_scroll (up / down / left / right)")
            }
            return try await performUIAction(uiBinding, arguments: arguments, context: context) {
                provider.scrollPage(path: arguments["path"]?.stringValue, direction: direction,
                                    amount: arguments["amount"]?.numberValue, context: context)
            }
        case "class_list":
            // 无过滤时进程内 ObjC 类是万级规模，直接返回等于烧掉整个上下文。
            let filter = arguments["filter"]?.stringValue
            guard let filter, !filter.isEmpty else {
                return .error("'filter' is required for class_list — the process has many classes. "
                              + "Pass a substring such as the app's class prefix.")
            }
            let list = await provider.classList(matching: filter, context: context)
            return .text(list.isEmpty ? "(no class matches '\(filter)')" : list.joined(separator: "\n"))
        case "method_list":
            guard let className else { return .error("'class' is required for method_list") }
            return output((await provider.methodList(ofClass: className, context: context)).joined(separator: "\n"))
        case "property_list":
            guard let className else { return .error("'class' is required for property_list") }
            return output((await provider.propertyList(ofClass: className, context: context)).joined(separator: "\n"))
        case "get_object_property":
            guard let keyPath = arguments["keyPath"]?.stringValue else {
                return .error("'keyPath' is required for get_object_property")
            }
            let value = await provider.propertyValue(keyPath: keyPath, ofClass: className, context: context)
            guard let value else { return .text("(nil)") }
            return output(value)
        case "set_object_property":
            guard let keyPath = arguments["keyPath"]?.stringValue else {
                return .error("'keyPath' is required for set_object_property")
            }
            guard let value = Self.scalarText(arguments["value"]) else {
                return .error("'value' is required for set_object_property")
            }
            return mutationOutput(await provider.setPropertyValue(keyPath: keyPath, value: value, ofClass: className, context: context))
        case "invoke_method":
            guard let className, let selector = arguments["selector"]?.stringValue else {
                return .error("'class' and 'selector' are required for invoke_method")
            }
            let argsJSON = Self.invocationArgumentsJSON(arguments)
            return output(await provider.invoke(className: className, selector: selector, argumentsJSON: argsJSON, context: context))
        default:
            return .error("unknown op: \(op)")
        }
    }

    /// 反射参数以 typed `arguments` 数组为准；旧调用方的 `argumentsJSON` 字符串、
    /// 以及模型把数组写成 JSON 字符串塞进 `arguments`，都照旧接受。
    static func invocationArgumentsJSON(_ arguments: [String: JSONValue]) -> String {
        if let list = arguments["arguments"]?.arrayValue,
           let data = try? JSONEncoder().encode(list),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return arguments["arguments"]?.stringValue ?? arguments["argumentsJSON"]?.stringValue ?? "[]"
    }

    /// `value` 协议上是字符串；模型常把 0.5 / true 直接写成 JSON 数字或布尔，按同义文本收下。
    static func scalarText(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let text):
            return text
        case .bool(let flag):
            return flag ? "true" : "false"
        case .number(let number):
            if number.rounded() == number, abs(number) < 1e15 {
                return String(Int(number))
            }
            return String(number)
        default:
            return nil
        }
    }
}

/// Only simple properties whose expected value can be compared with an immediate readback.
enum ViewPropertyReadback: String {
    case hidden
    case text

    init?(key: String) {
        switch key {
        case "hidden", "isHidden":
            self = .hidden
        case "text", "title":
            self = .text
        default:
            return nil
        }
    }

    func normalized(_ input: String) -> String? {
        if self == .text {
            return input
        }
        switch input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "yes", "1":
            return "true"
        case "false", "no", "0":
            return "false"
        default:
            return nil
        }
    }

    static func confirm(_ arguments: [String: JSONValue], _ output: Tool.Output) -> Tool.Completion {
        guard arguments["op"] == .string("set_view_property"),
              arguments["scope"] == nil || arguments["scope"] == .string("host"),
              let path = arguments["path"]?.stringValue, !path.isEmpty,
              let key = arguments["key"]?.stringValue, let property = Self(key: key),
              let value = RuntimeInspectTool.scalarText(arguments["value"]),
              let expected = property.normalized(value),
              case .json(.object(let receipt)) = output,
              receipt["verified"] == .bool(true), receipt["lifetime"] == .string("current_view"),
              receipt["path"] == .string(path), receipt["key"] == .string(property.rawValue),
              receipt["readback"] == .string(expected),
              let previous = receipt["previous"]?.stringValue, previous != expected,
              receipt["navigationChanged"] == .bool(false), receipt["needsReview"] == .bool(false) else {
            return .continueWithModel
        }
        let reply: String
        switch property {
        case .hidden:
            reply = expected == "true" ? "已隐藏目标控件。" : "已取消隐藏目标控件。"
        case .text:
            reply = expected.isEmpty ? "已清空控件文字。" : "已更新控件文字。"
        }
        return .confirmed(reply: reply + "仅对当前页面实例生效，刷新或重新进入后可能恢复。")
    }
}

extension RuntimeInspectTool {
    static let uiGuide = """
        SCOPE
        - Default scope 'host' covers the host app's UI and hides AppAgent's own UI. 'appagent' / 'all' \
        need a separate approval; detail='full' never widens scope.
        - UI covers the bound scene (or the only active scene). W<n> are stable window handles.

        SEE WHAT IS ON SCREEN
        - ui_hierarchy: windows, the page (view controller) stack and the meaningful views (text, \
        controls, host classes). Wrapper layers are skipped; big subtrees collapse to "⊞ N views" with \
        the path to expand. Use for orientation. detail='full' dumps everything and is very large.
        - view_tree (path?, maxDepth?): expand a small subtree. For collapsed or truncated text, use view_find.
        - view_find (text): views in every in-scope window whose text, title, placeholder or \
        accessibility label contains the text, with path, page and whether it is on screen. Use it when \
        you know the words; the summary collapses long lists. Native views only, not H5.
        - view_info (path): one view's live state (kind, page, frame, colors, text, subview count).
        - Pages are named by the host's page names and purposes, falling back to the page title; a class \
        name appears only for a page the host never described. For class names and code-level detail, \
        load debug if available. Wait for the result, then use the options listed on app_ui.
        - Match text to the current screen and intended item. An embedded web view alone does not identify the content owner.
        - Leave confirmation dialogs to the user. Never use UI actions to bypass missing data operations
          or decide which of the user's items to delete. Paths are transient. After a stale path, inspect
          again only if the requested action still requires UI. Never retry by guessing a nearby index.

        ACT LIKE THE USER
        - Actions require the original session to be bound to the foreground AppAgent, including its floating ball.
          If an action reports not_foreground, do not retry it automatically.
        - page_navigate (target): "tab:Profile" / "tab:2" / "pop" / "popToRoot" / "dismiss". Tab \
        selection runs the host's tab-bar delegate; a refused selection is reported. First choice for \
        "go to page X".
        - view_activate (path, event?): the nearest UIControl ancestor gets sendActions(event), \
        otherwise accessibilityActivate(). No touches are synthesized; it fails if neither exists.
        - page_scroll (direction, amount?, path?): scrolls the nearest UIScrollView by screens, \
        otherwise accessibilityScroll.
        - Every action reports whether the visible page actually changed, so a no-op shows up at once.
        """

    static let objectsGuide = """
        SCOPE
        - Default scope 'host' covers the host app's objects and classes. 'appagent' / 'all' need a \
        separate approval.
        - Reads work on any host object: get_object_property walks properties, dictionary keys and array \
        indexes. Writes stay on UI object chains; limited scopes reject class singletons and arbitrary \
        selectors. Use view_find for known text or ui_hierarchy for an overview.

        - For views with class names use app_ui with includeClasses=true.

        READ APP DATA
        - get_object_property (keyPath, class?): starts from the innermost visible page (the selected child \
        in a tab bar app; reach containers with "tabBarController.…" / "navigationController.…"). \
        Collections and server payloads can be read whole or step by step, e.g. "payload.shop.hours", \
        "items.0.name".
        - class_list (filter) (filter required; the process has tens of thousands of classes), \
        method_list (class), property_list (class).

        CHANGE THE APP (only when the user asked to change or debug it)
        - set_view_property (path, key, value): keys frame / bounds / center / alpha / hidden / cornerRadius / \
        backgroundColor / text, anything else via KVC. The result shows the previous value; write it \
        back to undo. A verified readback with needsReview=false suffices for a single property edit on \
        the current view. Check the UI if the target is uncertain, layout matters, or visual proof is requested.
        - set_object_property (keyPath, value, class?): KVC write. Values are strings; numbers and true/false \
        are converted.
        - invoke_view_method (path, selector, arguments?, _why) / invoke_method (class, selector, arguments?, _why): \
        reflection, asks the user first. Arguments and return values must be objects: selectors that \
        take or return primitives (setTag:, isHidden, frame) are rejected; use set_view_property / set_object_property / \
        app_ui view_info for those.
        - Navigation status describes the page stack and title. A property can change without navigation.
        """
}
