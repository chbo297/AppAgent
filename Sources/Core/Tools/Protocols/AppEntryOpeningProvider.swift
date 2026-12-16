//
//  AppEntryOpeningProvider.swift
//  AppAgent
//

import Foundation

/// Submits navigation synchronously on the main actor after the SDK checks the session binding.
public typealias AppEntryNavigation = @MainActor @Sendable () throws -> Void

/// Protocol for host apps to expose openable product entries to the agent.
///
/// An entry is a product-level destination: opening it may present one page or
/// start a multi-page flow. Entries belong to the host, not AppAgent's
/// settings/debug/chat UI. The provider is responsible for this boundary;
/// entry keys are not an ownership proof.
public protocol AppEntryOpeningProvider: Sendable {
    /// List all openable entries (so the LLM knows what's available).
    func availableEntries() async -> [AppEntry]

    /// Opt individual entries and parameter combinations into manual reopening.
    func chatAction(for entryKey: String, parameters: [String: JSONValue]) -> ChatActionPresentation?

    /// Prepare an entry for the originating session. Asynchronous work may update that session's data.
    /// Put all UI changes in the returned closure. The SDK may discard it if the session switched
    /// or the task was cancelled. Submit navigation in the closure itself, without deferring it.
    ///
    /// A normal return from the closure means the host accepted/submitted the request. It does not
    /// confirm that the destination is visible or that the flow has completed.
    /// Throw when the request cannot be accepted/submitted. Once submitted, do not
    /// throw solely because presentation is pending or its completion is unknown;
    /// reporting failure at that point can cause a duplicate request on retry.
    func prepareEntry(
        entryKey: String, parameters: [String: JSONValue], session: AISession
    ) async throws -> AppEntryNavigation

    /// Multi-scene hosts should capture this scene as the navigation target. The SDK waits
    /// for that same scene to become active before invoking the returned closure. A nil
    /// identifier means the request has no scene target.
    func prepareEntry(
        entryKey: String, parameters: [String: JSONValue], session: AISession, sceneIdentifier: String?
    ) async throws -> AppEntryNavigation
}

extension AppEntryOpeningProvider {
    public func prepareEntry(
        entryKey: String, parameters: [String: JSONValue], session: AISession, sceneIdentifier: String?
    ) async throws -> AppEntryNavigation {
        try await prepareEntry(entryKey: entryKey, parameters: parameters, session: session)
    }

    public func chatAction(for entryKey: String, parameters: [String: JSONValue]) -> ChatActionPresentation? {
        nil
    }
}

/// Describes an openable product entry within the host app.
public struct AppEntry: Sendable {
    /// Entry identifier (e.g., "home", "profile", "order_detail").
    public let key: String
    /// Human-readable entry name.
    public let name: String
    /// Human-readable description for the LLM.
    public let description: String
    /// Accepted parameters as a JSON Schema; nil when the entry takes no parameters.
    public let parameterSchema: Tool.Schema?

    public init(key: String, name: String, description: String, parameterSchema: Tool.Schema? = nil) {
        self.key = key
        self.name = name
        self.description = description
        self.parameterSchema = parameterSchema
    }
}
