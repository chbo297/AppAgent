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
public struct AppStateTool: ToolProtocol {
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

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        if !arguments.isEmpty {
            guard let queryProvider else {
                return .error("This host supports only the summary query with no arguments.")
            }
            return try await queryProvider.query(arguments)
        }
        guard let fields = await session.hostStateReporter.readCurrentState() else {
            return .error("The host app has not provided any state.")
        }
        return .json(.object(fields.mapValues(JSONValue.string)))
    }
}
