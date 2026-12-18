//
//  HotfixTool.swift
//  AppAgent — 宿主能力层
//
//  把宿主 app 的热修复能力封装为工具。仅当 HotfixProvider 注入且能力开启时注册。
//

import Foundation

public struct HotfixTool: ToolProtocol {
    public let name = "app_hotfix"
    public var description: String {
        let lifetime = provider.isRuntimeOnly
            ? "Temporary, current process only. Reopening a page can reuse a patch. "
                + (persistenceHint ?? "Persistence requires a separate host save.")
            : "The host provider controls when a patch takes effect."
        return """
        Only for hosts that enable runtime patches. \(lifetime)
        'list' shows installed slots. 'apply' installs/replaces 'name' with 'javascript'. \
        'set_enabled' sets 'enabled'. 'remove' removes the slot.
        JS bridge: appagent.uiTree(maxDepth) and appagent.uiInfo(path) return text. \
        For child objects use appagent.call(view, 'subviews', []). \
        appagent.uiSet(path, key, valueString), appagent.uiInvoke(path, selector, argsJSONString), appagent.log(text). \
        appagent.hook(className, selector, 'before'|'after'|'instead', fn) / appagent.hookClass(...) intercept ObjC methods \
        (fn gets inv: target, args, setArg(i, v), getReturnValue(), setReturnValue(v), and invokeOriginal() in instead; \
        an instead fn's return value is the method's), appagent.call(target, selector, args) / appagent.callClass(className, selector, args) / \
        appagent.newObject(className). Pass native objects returned by these calls directly. A JS dictionary cannot construct a native object. Structs are objects with named fields (x, y, width, height; top, left, bottom, right; location, length). One hook per selector per class hierarchy. \
        Disabling restores hooked methods, but existing view changes need explicit cleanup.
        """
    }

    public var parameters: Tool.Schema {
        Tool.Schema(
            properties: [
                "scope": HostInspectionScope.parameter,
                "op": .string(description: "Operation.",
                              enumValues: ["list", "apply", "set_enabled", "remove"]),
                "_why": .string(description: "One sentence on why this is needed. Shown to the user when they are asked to approve; supply it for 'apply'."),
                "name": .string(description: "Patch slot name."),
                "javascript": .string(description: "JS patch source for apply."),
                "applyMode": .string(description: "Activation timing.",
                                     enumValues: provider.isRuntimeOnly ? ["instant"] : ["instant", "restart"]),
                "summary": .string(description: "Short human summary of the patch."),
                "enabled": .boolean(description: "For set_enabled.")
            ],
            required: ["op"]
        )
    }

    public let group = "host-hotfix"
    public let safetyLevel: Tool.SafetyLevel = .sensitive

    /// `apply` 会在运行时执行任意 JS 改 UI/逻辑，风险等级和「列一下装了哪些补丁」
    /// 完全不在一个量级。
    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments["op"]?.stringValue {
        case "list": return .safe
        case "set_enabled", "remove": return .moderate
        case "apply": return .dangerous
        default: return .sensitive
        }
    }

    private let provider: HotfixProvider

    public let deferredGroup: String?

    /// 宿主自己的持久保存方式，只对进程内补丁生效。SDK 不知道宿主用哪个工具保存，由宿主原样提供。
    private let persistenceHint: String?

    public init(provider: HotfixProvider, deferredGroup: String? = nil, persistenceHint: String? = nil) {
        self.provider = provider
        self.deferredGroup = deferredGroup
        let hint = persistenceHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.persistenceHint = hint?.isEmpty == false ? hint : nil
    }

    private func receipt(_ fields: [String: JSONValue], installed: Bool) -> Tool.Output {
        var result = fields
        if provider.isRuntimeOnly {
            result["saved"] = .bool(false)
            result["lifetime"] = .string("current_process")
            if installed, let persistenceHint {
                result["persistence"] = .string(persistenceHint)
            }
        }
        return .json(.object(result))
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        let op = arguments["op"]?.stringValue ?? ""
        let context: HostInspectionContext
        do {
            context = try await HostInspectionAccess.context(
                arguments: arguments, session: session, tool: name, isMutation: op != "list"
            )
        } catch { return .error(error.localizedDescription) }
        switch op {
        case "list":
            let items = await provider.list(context: context)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(items), let s = String(data: data, encoding: .utf8) {
                return .text(s)
            }
            return .text("[]")
        case "apply":
            guard let name = arguments["name"]?.stringValue,
                  let js = arguments["javascript"]?.stringValue else {
                return .error("'name' and 'javascript' are required for apply")
            }
            let mode = arguments["applyMode"]?.stringValue ?? (provider.isRuntimeOnly ? "instant" : "restart")
            let summary = arguments["summary"]?.stringValue ?? ""
            let result = await provider.apply(name: name, javascript: js, applyMode: mode, summary: summary, context: context)
            guard result.success else {
                return .error("hotfix apply failed: \(result.message)")
            }
            return receipt([
                "success": .bool(true),
                "applyMode": .string(result.applyMode),
                "needsRestart": .bool(result.needsRestart),
                "message": .string(result.message)
            ], installed: true)
        case "set_enabled":
            guard let name = arguments["name"]?.stringValue else {
                return .error("'name' is required for set_enabled")
            }
            guard case .bool(let enabled)? = arguments["enabled"] else {
                return .error("set_enabled requires enabled=true or false. Nothing changed.")
            }
            let ok = await provider.setEnabled(name: name, enabled: enabled, context: context)
            guard ok else { return .error("no patch named '\(name)' (or re-enabling it failed).") }
            return receipt(["success": .bool(true), "enabled": .bool(enabled)], installed: enabled)
        case "remove":
            guard let name = arguments["name"]?.stringValue else {
                return .error("'name' is required for remove")
            }
            let ok = await provider.remove(name: name, context: context)
            guard ok else { return .error("no patch named '\(name)' to remove.") }
            return .json(.object(["success": .bool(true)]))
        default:
            return .error("unknown op: \(op)")
        }
    }
}
