import Foundation

/// A small selection preference keyed by agent identity, not by a UI/controller namespace.
/// Implementations must support synchronous, thread-safe access without calling back into the agent.
public protocol SessionSelectionStore: Sendable {
    func selectedSessionID(agentID: String) -> String?
    func record(sessionID: String, agentID: String)
}

/// Stores only session IDs. Inject a separate UserDefaults suite for tests or isolated installations.
public final class UserDefaultsSessionSelectionStore: SessionSelectionStore, AppAgentRuntimeOwned, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func selectedSessionID(agentID: String) -> String? {
        defaults.string(forKey: key(agentID))
    }

    public func record(sessionID: String, agentID: String) {
        defaults.set(sessionID, forKey: key(agentID))
    }

    private func key(_ agentID: String) -> String {
        "com.appagent.lastSelectedSession.\(agentID)"
    }
}
