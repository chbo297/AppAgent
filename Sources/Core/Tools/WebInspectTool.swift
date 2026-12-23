//
//  WebInspectTool.swift
//  AppAgent — 宿主能力层
//
//  把「H5 / WKWebView 内省」封装成一个多操作工具。仅当 WebInspectProvider 注入且能力开启时注册。
//
//  设计取向与 app_runtime_inspect 一致：先摘要、再按 path 钻取，别让模型一次拉走整棵 DOM。
//

import Foundation

public struct WebInspectTool: ToolProtocol {
    public let name = "app_web_inspect"
    public let description = """
        Look inside H5 pages shown in the app's WKWebView containers; the native view tree stops at \
        the WKWebView. Use it when the question is about web content: what an H5 page shows, why an \
        element is missing, hidden, clipped or the wrong size, which node is at a screen point, what \
        the page logged or failed to load, or a JS-bridge problem (console capture). Reads run in an \
        isolated JS world and do not affect the page; 'eval' runs arbitrary JS and asks the user first. \
        Default host scope excludes AppAgent Workspace. For generated pages first use workspace \
        read without a path for live diagnostics and verify for interaction checks.
        The first call returns the full usage guide.
        """
    public let usageGuide: String? = Self.guide
    public let parameters = Tool.Schema(
        properties: [
            "op": .string(description: "Operation; see the usage guide for what each one needs.",
                          enumValues: ["targets", "dom_summary", "read", "dom_query", "why_hidden", "probe",
                                       "highlight", "clear_highlight", "page_source", "eval",
                                       "console_start", "console_read", "console_stop"]),
            "scope": HostInspectionScope.parameter,
            "webviewId": .string(description: "Container id from 'targets'. Omit to use the largest visible container."),
            "selector": .string(description: "CSS selector for dom_query / why_hidden / highlight, searched inside 'path' when both are given."),
            "path": .string(description: "Element child indexes from document.body, e.g. \"0/2/1\". \"frame\" enters a same-origin iframe, \"shadow\" an open shadow root: \"0/frame/1/shadow/0\"."),
            "requests": .array(description: "read: one or more projections in this container.", items: .object(properties: [
                "selector": .string(), "path": .string(),
                "fields": .array(description: "text, tag, path, ref, rect, html, attr.NAME or style.NAME",
                                 items: .string(), maxItems: 16),
                "ref": .string(description: "Optional expected node identity at this path or match."),
                "offset": .integer(description: "Match index. For more rows set offset=nextOffset and omit start and ref.", minimum: 0),
                "limit": .integer(minimum: 1, maximum: 50),
                "start": .integer(description: "One truncated field only. Set start=nextStart (UTF-16) and reuse that result’s ref and offset.", minimum: 0)
            ], required: ["fields"]), maxItems: 16),
            "maxNodes": .integer(description: "dom_summary node budget (default 120).", minimum: 10, maximum: 1000),
            "x": .number(description: "probe only: x in points, web view coordinates."),
            "y": .number(description: "probe only: y in points, web view coordinates."),
            "kind": .string(description: "page_source only: 'html' (live DOM, default) or 'resources' (loaded and failed resources).",
                            enumValues: ["html", "resources"],
                            defaultValue: .string("html")),
            "maxBytes": .integer(description: "UTF-8 budget for read (default 8192) or page_source HTML (65536).", minimum: 1024, maximum: 524288),
            "script": .string(description: "eval only: JavaScript whose result must be JSON-serializable."),
            "pageWorld": .boolean(description: "eval only: run in the page's own JS world to reach its globals (default false)."),
            "limit": .integer(description: "console_read only: max records (default 100).", minimum: 1, maximum: 1000),
            "sinceSeq": .integer(description: "console_read only: return records with a larger seq.", minimum: 0)
        ],
        required: ["op"]
    )
    public let group = "host-runtime"
    /// 网页检查按需加载，独立于原生运行时。
    public let deferredGroup: String? = ToolGroups.webPage
    public let safetyLevel: Tool.SafetyLevel = .sensitive

    /// 原生标注是可逆的 UI 修改；任意 JS 不继承 DOM 读取或标注的权限。
    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments["op"]?.stringValue {
        case "targets", "dom_summary", "read", "dom_query", "why_hidden", "probe", "page_source", "console_read":
            return .safe
        case "highlight", "clear_highlight", "console_start", "console_stop":
            return .moderate
        default:
            return .sensitive
        }
    }

    private let provider: WebInspectProvider

    public init(provider: WebInspectProvider) {
        self.provider = provider
    }

    public func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String? {
        validationError(arguments)
    }

    /// Validate before permission checks and before default-target resolution. A present but
    /// malformed optional argument must never acquire the semantics of an omitted argument.
    private static func isField(_ name: String?) -> Bool {
        guard let name else {
            return false
        }
        return ["text", "tag", "path", "ref", "rect", "html"].contains(name)
            || name.range(of: #"^(attr|style)\.[a-zA-Z_:-][a-zA-Z0-9_:-]*$"#, options: .regularExpression) != nil
    }

    private func validationError(_ arguments: [String: JSONValue]) -> String? {
        for key in ["op", "webviewId", "selector", "path", "kind", "script", "scope"] {
            guard let raw = arguments[key] else {
                continue
            }
            guard case .string(let value) = raw else {
                return "'\(key)' must be a string when supplied."
            }
            if key != "path", value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "'\(key)' must not be empty."
            }
        }
        if let raw = arguments["pageWorld"], raw.boolValue == nil {
            return "'pageWorld' must be a boolean."
        }
        if let scope = arguments["scope"]?.stringValue, HostInspectionScope(rawValue: scope) == nil {
            return "Unknown scope '\(scope)'. Use 'host', 'appagent' or 'all'."
        }
        if let kind = arguments["kind"]?.stringValue, kind != "html" && kind != "resources" {
            return "Unknown kind '\(kind)'. Use 'html' or 'resources'."
        }
        for key in ["maxNodes", "maxBytes", "limit"] {
            if let raw = arguments[key] {
                guard let value = raw.numberValue, value.isFinite, Int(exactly: value) != nil else {
                    return "'\(key)' must be a finite integer representable as Int."
                }
            }
        }
        if let raw = arguments["sinceSeq"] {
            guard let value = raw.numberValue, value.isFinite, UInt64(exactly: value) != nil else {
                return "'sinceSeq' must be a nonnegative finite integer representable as UInt64."
            }
        }
        for key in ["x", "y"] {
            if let raw = arguments[key] {
                guard let value = raw.numberValue, value.isFinite, value >= 0, value <= 1_000_000 else {
                    return "'\(key)' must be between 0 and 1000000 view points."
                }
            }
        }
        switch arguments["op"]?.stringValue {
        case "read":
            guard let requests = arguments["requests"]?.arrayValue, (1...16).contains(requests.count) else {
                return "read requires 1–16 requests."
            }
            for request in requests {
                guard let item = request.objectValue,
                      item.keys.allSatisfy({ ["path", "selector", "fields", "ref", "offset", "limit", "start"].contains($0) }),
                      item["path"] != nil || item["selector"] != nil,
                      let fields = item["fields"]?.arrayValue, (1...16).contains(fields.count),
                      fields.allSatisfy({ Self.isField($0.stringValue) }) else {
                    return "Each read needs a selector or path and 1–16 fields (text, tag, path, ref, rect, html, attr.NAME or style.NAME)."
                }
                for key in ["path", "selector", "ref"] where item[key] != nil {
                    guard let value = item[key]?.stringValue, key == "path" || !value.isEmpty else {
                        return "Invalid read \(key)."
                    }
                }
                for key in ["offset", "limit", "start"] where item[key] != nil {
                    guard let number = item[key]?.numberValue, let value = Int32(exactly: number),
                          key == "limit" ? (1...50).contains(value) : value >= 0 else {
                        return "Invalid read \(key)."
                    }
                }
                if (item["start"]?.numberValue ?? 0) > 0 && (fields.count != 1 || item["ref"] == nil) {
                    return Self.readContinuationGuide
                }
            }
        case "dom_query", "why_hidden", "highlight":
            if arguments["selector"] == nil && arguments["path"] == nil {
                return "'selector' or 'path' is required for \(arguments["op"]?.stringValue ?? "")."
            }
        case "probe":
            if arguments["x"] == nil || arguments["y"] == nil {
                return "'x' and 'y' are required for probe."
            }
        case "eval":
            if arguments["script"] == nil {
                return "'script' is required for eval."
            }
        case "targets", "dom_summary", "clear_highlight", "page_source", "console_start", "console_read", "console_stop":
            break
        default:
            return "unknown op: \(arguments["op"]?.stringValue ?? "")"
        }
        return nil
    }

    /// provider 的失败以 sentinel 字符串返回，这里翻译成工具错误——否则模型会把
    /// "(no web view found)" 当成「页面里什么都没有」继续往下推。
    private func output(_ text: String) -> Tool.Output {
        WebInspectError.providerFailure(text) == nil ? .text(text) : .error(text)
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        if let rejection = validationError(arguments) {
            return .error(rejection)
        }
        let context = try await HostInspectionAccess.context(
            arguments: arguments, session: session, tool: name,
            isMutation: safetyLevel(for: arguments) > .safe
        )
        return await dispatch(arguments: arguments, context: context)
    }

    private func dispatch(arguments: [String: JSONValue], context: HostInspectionContext) async -> Tool.Output {
        let op = arguments["op"]?.stringValue ?? ""
        let webviewId = arguments["webviewId"]?.stringValue
        let selector = arguments["selector"]?.stringValue
        let path = arguments["path"]?.stringValue
        switch op {
        case "targets":
            return output(await provider.targets(context: context))
        case "read":
            let budget = arguments["maxBytes"]?.numberValue.flatMap(Int.init(exactly:)) ?? 8192
            return output(await provider.read(webviewId: webviewId, requests: arguments["requests"]?.arrayValue ?? [],
                                              maxBytes: min(524288, max(1024, budget)), context: context))
        case "dom_summary":
            let maxNodes = arguments["maxNodes"]?.numberValue.map { value in
                Int(exactly: value) ?? 120
            } ?? 120
            return output(await provider.domSummary(webviewId: webviewId, path: path,
                                                    maxNodes: max(10, min(1000, maxNodes)), context: context))
        case "dom_query":
            guard selector != nil || path != nil else {
                return .error("'selector' or 'path' is required for dom_query")
            }
            return output(await provider.domQuery(webviewId: webviewId, selector: selector, path: path, context: context))
        case "why_hidden":
            guard selector != nil || path != nil else {
                return .error("'selector' or 'path' is required for why_hidden")
            }
            return output(await provider.whyHidden(webviewId: webviewId, selector: selector, path: path, context: context))
        case "highlight":
            guard selector != nil || path != nil else {
                return .error("'selector' or 'path' is required for highlight")
            }
            return output(await provider.highlight(webviewId: webviewId, selector: selector, path: path, context: context))
        case "clear_highlight":
            return output(await provider.clearHighlight(webviewId: webviewId, context: context))
        case "probe":
            guard let x = arguments["x"]?.numberValue, let y = arguments["y"]?.numberValue else {
                return .error("'x' and 'y' are required for probe")
            }
            return output(await provider.probe(webviewId: webviewId, x: x, y: y, context: context))
        case "page_source":
            let kind = arguments["kind"]?.stringValue ?? "html"
            guard kind == "html" || kind == "resources" else {
                return .error("Unknown kind '\(kind)'. Use 'html' or 'resources'.")
            }
            let maxBytes = arguments["maxBytes"]?.numberValue.map { value in
                Int(exactly: value) ?? 65_536
            } ?? 65_536
            return output(await provider.pageSource(webviewId: webviewId, kind: kind,
                                                    maxBytes: max(1024, min(524_288, maxBytes)), context: context))
        case "eval":
            guard let script = arguments["script"]?.stringValue, !script.isEmpty else {
                return .error("'script' is required for eval")
            }
            let pageWorld = arguments["pageWorld"]?.boolValue ?? false
            return output(await provider.eval(webviewId: webviewId, script: script, inPageWorld: pageWorld, context: context))
        case "console_start":
            return output(await provider.consoleStart(webviewId: webviewId, context: context))
        case "console_read":
            let limit = arguments["limit"]?.numberValue.map { value in
                Int(exactly: value) ?? 100
            } ?? 100
            let sinceSeq = arguments["sinceSeq"]?.numberValue.flatMap { value in
                UInt64(exactly: value)
            }
            return output(await provider.consoleRead(webviewId: webviewId,
                                                     limit: max(1, min(1000, limit)), sinceSeq: sinceSeq, context: context))
        case "console_stop":
            return output(await provider.consoleStop(webviewId: webviewId, context: context))
        default:
            return .error("unknown op: \(op)")
        }
    }
}

extension WebInspectTool {
    private static let readContinuationGuide = """
        For more rows use offset=nextOffset and omit start and ref. For a truncated field request only that field \
        with start=nextStart and the same result’s ref and offset.
        """

    static let guide = """
        FIND THE PAGE
        - targets: live web containers (id, url, title, frame, visibility). Start here when unsure \
        which container the user means; other ops default to the largest visible one.

        SEE WHAT IT RENDERS
        - dom_summary (path?, maxNodes?): container and outline, including a sample of prominent \
        repeated content when detected. Expand specific subtrees by path.
        - read (requests): selected fields for one or more targets in one snapshot. Example \
        [{"selector":"article","fields":["path","ref","text"]},{"path":"0/2","fields":["html"]}]. \
        \(readContinuationGuide) A stale ref requires a fresh selection.
        - dom_query (selector | path): one node: nested text preview, box model, styles, scrollWidth \
        vs clientWidth, ancestor chain and the ancestor that limits the width ("why is it not full \
        width").
        - why_hidden (selector | path): display / visibility / opacity / zero size / clipped by an \
        ancestor / outside the viewport / covered by another element. Use it before guessing.
        - probe (x, y): the node at a point, in points in web view coordinates.
        - highlight (selector | path) / clear_highlight: native red outline that ignores touches and \
        does not touch the DOM; cleared on navigation or when the container hides. Use it instead of \
        eval to mark nodes.
        - page_source (kind?, maxBytes?): 'html' is the live DOM (what actually renders), 'resources' \
        lists loaded resources and failures.
        - Cross-origin iframes and closed shadow roots cannot be entered.

        RUN JS
        - eval (script, pageWorld?): returns the JSON-serializable result. Runs in the isolated world \
        unless pageWorld=true (needed for the page's own globals). Always asks the user; approval for \
        DOM reads does not cover JS or DOM writes.

        CONSOLE AND BRIDGE PROBLEMS
        - console_start / console_read (limit?, sinceSeq?) / console_stop: captures console.log / \
        info / warn / error, window 'error' and 'unhandledrejection'. Nothing is injected before \
        console_start and only later logs are captured: start, have the user retry, then read.
        - For a JS-bridge problem, also check the host app's own bridge-message capture tool if it \
        provides one; the native side of a bridge is not visible from the page.
        """
}
