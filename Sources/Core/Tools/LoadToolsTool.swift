//
//  LoadToolsTool.swift
//  AppAgent
//
//  按需加载工具组。组内工具平时不随请求发送（省上下文），系统提示词只列组名和用途；
//  模型调用本工具后，本会话之后的请求才带上这些工具的完整定义。
//

import Foundation

public struct LoadToolsTool: ToolProtocol {
    public static let toolName = "load_tools"

    public let name = LoadToolsTool.toolName
    public let description = """
        Load a group of tools listed under "Tools loaded on demand" in the system prompt. \
        Wait for the result. New tools and parameters are available from the next request.
        """
    public let parameters = Tool.Schema(
        properties: [
            "group": .string(description: "Group name from the system prompt, e.g. \"debug\".")
        ],
        required: ["group"]
    )
    public let group = ToolGroups.core
    public let safetyLevel: Tool.SafetyLevel = .safe

    public init() {}

    static func requestedGroup(in arguments: [String: JSONValue]) -> String? {
        guard let name = arguments["group"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return nil
        }
        return name
    }

    public func inspectionRole(for arguments: [String: JSONValue]) -> Tool.InspectionRole {
        .setup
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        guard let requested = Self.requestedGroup(in: arguments) else {
            return .error("'group' is required.")
        }
        guard let central = session.agentMask?.toolCentral else {
            return .error("No tool registry is attached to this session.")
        }
        let tools = await session.executor.policyFilteredTools(session: session)
        let eligible = tools.values.filter(\.enabled)
        let groups = await central.deferredGroupSummaries(for: Set(eligible.compactMap(\.deferredGroup)))
        guard groups[requested] != nil else {
            let known = groups.keys.sorted().joined(separator: ", ")
            return .error("Tool group '\(requested)' is unavailable in this session. Available: \(known.isEmpty ? "none" : known).")
        }
        try Task.checkCancellation()
        session.markToolGroupsLoaded([requested])
        let names = eligible.filter {
            $0.deferredGroup == requested
        }.map(\.name).sorted()
        let lines = names.map {
            "- \($0)"
        }
        return .text("Loaded tool group '\(requested)':\n" + lines.joined(separator: "\n"))
    }
}
