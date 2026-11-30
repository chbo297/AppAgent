//
//  AIAgentMask.swift
//  AppAgent
//

import Foundation

/// Immutable configuration snapshot captured at session creation time.
///
/// Sessions hold this via `let agentMask`, decoupling them from live AIAgent mutations.
/// Also carries a thread-safe weak back-reference to the source AIAgent, so sessions
/// reach AIAgent exclusively through `agentMask.agent`.
///
/// When AIAgent config changes, newly created sessions automatically get a fresh snapshot
/// via `AIAgent.buildMask()`, which is called by `AISessionManager.createSession()`.
public struct AIAgentMask: Sendable {
    public let profile: AIAgentProfile

    /// Fixed definition only. Dynamic inputs remain on the agent/session contexts.
    public let hostProfile: HostAppProfile
    public let toolPolicy: ToolCentral.ToolPolicy?
    public let toolCentral: ToolCentral
    public let skillsManager: SkillsManager?

    /// Execution policy frozen together with the profile.
    public var executionPolicy: AIAgentExecutionPolicy {
        profile.executionPolicy
    }

    /// Thread-safe weak back-reference to the source AIAgent.
    /// Stored as `let` (reference-type); internal state mutated via WeakLocked's lock.
    private let _agent: WeakLocked<AIAgent>

    /// The owning AIAgent (weak reference, thread-safe).
    public var agent: AIAgent? {
        _agent.wrappedValue
    }

    public init(
        profile: AIAgentProfile,
        hostProfile: HostAppProfile = HostAppProfile(),
        toolPolicy: ToolCentral.ToolPolicy? = nil,
        toolCentral: ToolCentral,
        agent: AIAgent? = nil
    ) {
        self.profile = profile
        self.hostProfile = hostProfile
        self.toolPolicy = toolPolicy
        self.toolCentral = toolCentral
        self.skillsManager = agent?.skillsManager
        self._agent = WeakLocked(wrappedValue: agent)
    }
}
