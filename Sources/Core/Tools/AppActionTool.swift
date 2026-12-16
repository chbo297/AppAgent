//
//  AppActionTool.swift
//  AppAgent
//

import Foundation

/// Tool that executes business actions registered by the host app.
///
/// Thin wrapper over `AppActionProvider`. The agent can trigger pre-registered
/// operations like "add_to_cart", "toggle_favorite", "submit_order", etc.
public struct AppActionTool: ToolProtocol, SessionUIBoundTool {
    public let name = "app_action"
    public let description = """
        Execute a business action within the app. \
        Call with no arguments to list available actions. \
        Provide 'action' and optional 'parameters' to execute. \
        A not_foreground result means the UI step was skipped; do not automatically repeat the action.
        """
    public let parameters = Tool.Schema(
        properties: [
            "action": .string(description: "Action name to execute. Omit to list available actions."),
            "_why": .string(description: "One sentence on why this action is needed."),
            "parameters": .object(
                description: "Key-value parameters for the action."
            )
        ],
        required: []
    )
    public let group: String = "custom"

    // Host-registered actions use normal app flows, like user interaction or public OpenAPI.
    // Execute without an SDK approval card; readOnly and the host execution gate still apply.
    public let safetyLevel: Tool.SafetyLevel = .moderate

    private let provider: any AppActionProvider

    public init(provider: any AppActionProvider) {
        self.provider = provider
    }

    public func usesSessionUI(arguments: [String: JSONValue]) -> Bool {
        arguments["action"]?.stringValue?.isEmpty == false
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        // No action → list available actions
        guard let actionName = arguments["action"]?.stringValue, !actionName.isEmpty else {
            let actions = await provider.availableActions()
            let items: [JSONValue] = actions.map { a in
                var obj: [String: JSONValue] = [
                    "name": .string(a.name),
                    "description": .string(a.description)
                ]
                if !a.required.isEmpty {
                    obj["required_parameters"] = .array(a.required.map { .string($0) })
                }
                return .object(obj)
            }
            return .json(.object([
                "available_actions": .array(items),
                "count": .number(Double(items.count))
            ]))
        }

        try Task.checkCancellation()
        let binding = await SessionUIOperationBinding.originating(for: self, session: session)
        try await ToolExecutionAccess.authorizePreparation(self, arguments: arguments, session: session)
        let params = arguments["parameters"]?.objectValue ?? [:]
        let execution = try await provider.prepareAction(
            action: actionName, parameters: params, session: session, sceneIdentifier: binding?.sceneIdentifier
        )
        try Task.checkCancellation()
        switch execution {
        case .completed(let output):
            return output
        case .updateUI(let update):
            return try await binding?.commit(self, arguments: arguments, perform: update)
                ?? .error("not_foreground: UI step skipped. Data work may already have completed. Do not retry automatically.")
        }
    }
}
