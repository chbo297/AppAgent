//
//  AppStateTool.swift
//  AppAgent
//

import Foundation

/// On-demand, read-only host fields. Summaries for model requests are supplied separately.
public protocol HostStateQueryProvider: Sendable {
    var queryDescription: String { get }
    var queryParameters: Tool.Schema { get }
    func query(_ arguments: [String: JSONValue]) async throws -> Tool.Output
}

/// 让模型主动查一次宿主当前状态。
///
/// 无参数时读取会话的宿主摘要；按需字段由宿主注册的查询提供者读取。
public struct AppStateTool: SessionUIBoundTool {
    public let name = "app_state"
    private let queryProvider: (any HostStateQueryProvider)?

    public var description: String {
        let summary = "Read-only. With no arguments, read the latest host state summary as text fields."
        return [summary, queryProvider?.queryDescription].compactMap { value in
            value
        }.joined(separator: " ")
    }

    public var parameters: Tool.Schema {
        queryProvider?.queryParameters ?? Tool.Schema()
    }

    public let group: String = "custom"
    public let safetyLevel: Tool.SafetyLevel = .safe

    public init(queryProvider: (any HostStateQueryProvider)? = nil) {
        self.queryProvider = queryProvider
    }

    public func usesSessionUI(arguments: [String: JSONValue]) -> Bool {
        #if canImport(UIKit) && canImport(WebKit)
        return queryProvider is any HostVisiblePageProvider && arguments["scope"] == .string("page")
            && arguments["field"] == .string("visibleContent")
        #else
        return false
        #endif
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        if !arguments.isEmpty {
            guard let queryProvider else {
                return .error("This host supports only the summary query with no arguments.")
            }
            #if canImport(UIKit) && canImport(WebKit)
            if usesSessionUI(arguments: arguments), let provider = queryProvider as? any HostVisiblePageProvider {
                guard Set(arguments.keys).isSubset(of: ["scope", "field", "pageKind"]),
                      let binding = await SessionUIOperationBinding.originating(for: self, session: session) else {
                    return .error("Use visibleContent in the foreground session with optional pageKind.")
                }
                let context = try await HostInspectionAccess.context(arguments: [:], session: session, tool: name)
                return try await visibleContent(provider, binding: binding, context: context, kind: arguments["pageKind"])
            }
            #endif
            return try await queryProvider.query(arguments)
        }
        guard let fields = await session.hostStateReporter.readCurrentState() else {
            return .error("The host app has not provided any state.")
        }
        return .json(.object(fields.mapValues(JSONValue.string)))
    }
}

#if canImport(UIKit) && canImport(WebKit)
/// Opt in by declaring scope=page, field=visibleContent in the host query schema.
/// Return only the currently displayed host page. Do not load a view to answer a query.
public protocol HostVisiblePageProvider: HostStateQueryProvider {
    @MainActor func currentVisiblePage() -> HostVisiblePage?
}

extension AppStateTool {
    @MainActor
    private func visibleContent(_ provider: any HostVisiblePageProvider, binding: SessionUIOperationBinding,
                                context: HostInspectionContext, kind: JSONValue?) async throws -> Tool.Output {
        guard binding.isCurrent, let page = provider.currentVisiblePage(),
              kind == nil || kind == .string(page.kind),
              binding.sceneIdentifier == nil || context.sceneIdentifier == nil || binding.sceneIdentifier == context.sceneIdentifier else {
            return .error("The requested page is not active. Check the current page.")
        }
        let scope = HostInspectionContext(sceneIdentifier: binding.sceneIdentifier ?? context.sceneIdentifier)
        let output = try await page.read(context: scope)
        try Task.checkCancellation()
        guard binding.isCurrent, let current = provider.currentVisiblePage(), page.matches(current) else {
            return .error("The page changed during the read. Discarded stale content.")
        }
        return output
    }
}
#endif
