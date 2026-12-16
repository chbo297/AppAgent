//
//  AppActionProvider.swift
//  AppAgent
//

import Foundation

/// The outcome of asynchronous action preparation.
public enum AppActionExecution: Sendable {
    /// A business or data operation completed without changing the visible interface.
    case completed(Tool.Output)
    /// The SDK runs this closure synchronously if the originating UI binding is still current.
    case updateUI(@MainActor @Sendable () throws -> Tool.Output)
}

/// Protocol for host apps to expose executable business actions to the agent.
///
/// Actions are pre-registered operations the agent can trigger
/// (e.g., "add_to_cart", "toggle_favorite", "submit_order").
/// Expose only host-owned business actions; do not use this provider to bypass
/// inspection scope for AppAgent settings, UI or raw conversation storage.
public protocol AppActionProvider: Sendable {
    /// List all available actions (so the LLM knows what it can do).
    func availableActions() async -> [AppAction]
    /// Execute data work for the originating session. Return any visible effect as `.updateUI`.
    /// Submit the UI change directly in the closure.
    func prepareAction(
        action: String, parameters: [String: JSONValue], session: AISession
    ) async throws -> AppActionExecution

    /// Multi-scene hosts should capture this scene as the target of any returned UI closure.
    /// The identifier may be nil for data-only requests with no bound scene.
    func prepareAction(
        action: String, parameters: [String: JSONValue], session: AISession, sceneIdentifier: String?
    ) async throws -> AppActionExecution
}

extension AppActionProvider {
    public func prepareAction(
        action: String, parameters: [String: JSONValue], session: AISession, sceneIdentifier: String?
    ) async throws -> AppActionExecution {
        try await prepareAction(action: action, parameters: parameters, session: session)
    }
}

/// Describes an executable action within the host app.
public struct AppAction: Sendable {
    /// Action identifier (e.g., "add_to_cart").
    public let name: String
    /// Human-readable description for the LLM.
    public let description: String
    /// Describes accepted parameters as JSON Schema properties.
    public let parameters: [String: JSONSchema]
    /// Required parameter names.
    public let required: [String]

    public init(name: String, description: String,
                parameters: [String: JSONSchema] = [:], required: [String] = []) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.required = required
    }
}
