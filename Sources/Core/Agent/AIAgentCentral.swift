//
//  AIAgentCentral.swift
//  AppAgent
//

import Foundation

/// AIAgent 总站 — 所有 AIAgent 实例的唯一工厂和注册中心。
///
/// AIAgent.init 是 internal，外部只能通过 AIAgentCentral 创建 agent。
/// A default "main" agent is lazily created from saved endpoint settings
/// when first accessed. Explicitly registered agents keep their configuration.
///
/// Usage:
///   let agent = await AIAgentCentral.default.create(name: "main", profile: myProfile)
///   let found = await AIAgentCentral.default.agent(named: "main")
///   let main  = await AIAgentCentral.default.main
public actor AIAgentCentral {

    /// The default instance, used by most apps.
    public static let `default` = AIAgentCentral()

    /// Well-known name for the main agent.
    public static let mainName = "main"

    private var agents: [String: AIAgent] = [:]
    private var mainInitialization: (id: UUID, agent: AIAgent, task: Task<AIAgent, Never>, current: Locked<Bool>)?
    private let mainProviderCentral: ModelProviderCentral
    private let loadEndpointSettings: @Sendable () async -> AppAgentEndpointSettings
    private var mainInitializationWaitObserver: (@Sendable () -> Void)?

    func setMainInitializationWaitObserver(_ observer: (@Sendable () -> Void)?) {
        mainInitializationWaitObserver = observer
    }

    public init(
        mainProviderCentral: ModelProviderCentral = .default,
        loadEndpointSettings: @escaping @Sendable () async -> AppAgentEndpointSettings = {
            AppAgentSettingsStore.loadOrDefault()
        }
    ) {
        self.mainProviderCentral = mainProviderCentral
        self.loadEndpointSettings = loadEndpointSettings
    }

    // MARK: - Factory

    /// Create and register an agent. This is the only way to create an AIAgent.
    ///
    /// If an agent with the same name already exists, return it unchanged.
    /// The `name` parameter becomes the agent's `id`.
    ///
    /// - Parameters:
    ///   - name: Unique name for this agent (becomes `agent.id`).
    ///   - profile: AIAgent profile (prompts, identity, memory, tool settings).
    ///   - hostProfile: Fixed host-app definition. Default: the main Bundle's App name.
    ///   - context: Shared runtime inputs retained by reference. Default: a new empty context.
    ///   - toolCentral: Tool registry. Default: `.default`.
    ///   - providerCentral: Provider registry. Default: `.default`.
    ///   - modelPolicy: Model selection policy (primary + fallbacks). Default: nil.
    ///   - toolPolicy: Tool filtering policy. Default: nil.
    ///   - memoryStorage: Storage backend for long-term memory. Default: FileMemoryStorage.
    ///   - sessionStorage: Storage backend for session persistence. Default: FileSessionStorage.
    ///   - sessionSelectionStore: Last selected session preference, keyed by agent ID.
    ///   - skillsManager: Skills manager. Default: auto-configured.
    /// - Returns: The existing agent, or a newly created and registered AIAgent.
    @discardableResult
    public func create(
        name: String,
        profile: AIAgentProfile = AIAgentProfile(),
        hostProfile: HostAppProfile = .fromBundle(),
        context: AIAgentContext = AIAgentContext(),
        toolCentral: ToolCentral = .`default`,
        providerCentral: ModelProviderCentral = .`default`,
        modelPolicy: ModelPolicy? = nil,
        toolPolicy: ToolCentral.ToolPolicy? = nil,
        memoryStorage: any MemoryStorage = FileMemoryStorage(),
        sessionStorage: any SessionStorage = FileSessionStorage(),
        skillsManager: SkillsManager = SkillsManager(),
        fileResources: FileResourceRegistry? = nil,
        appActionProvider: (any AppActionProvider)? = nil,
        hostInfoProvider: (any HostInfoProvider)? = nil,
        sessionSelectionStore: any SessionSelectionStore = UserDefaultsSessionSelectionStore()
    ) async -> AIAgent {
        if name == Self.mainName, let mainInitialization {
            mainInitializationWaitObserver?()
            return await mainInitialization.task.value
        }
        if let existing = agents[name] {
            return existing
        }
        var configuredProfile = profile
        if let fileResources {
            configuredProfile.fileResources = fileResources
        }
        let agent = AIAgent(
            id: name,
            profile: configuredProfile,
            hostProfile: hostProfile,
            context: context,
            toolCentral: toolCentral,
            providerCentral: providerCentral,
            modelPolicy: modelPolicy,
            toolPolicy: toolPolicy,
            memoryStorage: memoryStorage,
            sessionStorage: sessionStorage,
            skillsManager: skillsManager,
            appActionProvider: appActionProvider,
            hostInfoProvider: hostInfoProvider,
            sessionSelectionStore: sessionSelectionStore
        )
        agents[name] = agent
        Logger.info("AIAgentCentral", "created: name=\(name)")
        return agent
    }

    // MARK: - Removal

    /// Remove an agent by name.
    /// Returns the removed agent, or nil if not found.
    @discardableResult
    public func remove(name: String) -> AIAgent? {
        let removed = agents.removeValue(forKey: name)
            ?? (name == Self.mainName ? mainInitialization?.agent : nil)
        if name == Self.mainName {
            mainInitialization?.current.mutate {
                $0 = false
            }
            mainInitialization = nil
        }
        if removed != nil {
            Logger.info("AIAgentCentral", "removed: name=\(name)")
        }
        return removed
    }

    // MARK: - Retrieval

    /// Get an agent by name.
    public func agent(named name: String) async -> AIAgent? {
        if name == Self.mainName, let mainInitialization {
            mainInitializationWaitObserver?()
            return await mainInitialization.task.value
        }
        return agents[name]
    }

    /// The reusable "main" agent. Saved endpoint settings are applied only on implicit creation.
    public var main: AIAgent {
        get async {
            if let mainInitialization {
                mainInitializationWaitObserver?()
                return await mainInitialization.task.value
            }
            if let existing = agents[Self.mainName] {
                return existing
            }

            // Reserve the name, but publish only after endpoint configuration is complete.
            let agent = AIAgent(id: Self.mainName, providerCentral: mainProviderCentral)
            let id = UUID()
            let current = Locked(wrappedValue: true)
            let initialization = Task {
                let settings = await loadEndpointSettings()
                await agent.applyInitialEndpointSettings(settings, whileCurrent: current)

                // Removal/recreation invalidates this reservation; never republish the old agent.
                if mainInitialization?.id == id {
                    agents[Self.mainName] = agent
                    mainInitialization = nil
                    Logger.info("AIAgentCentral", "created: name=\(Self.mainName)")
                }
                return agent
            }
            mainInitialization = (id, agent, initialization, current)
            return await initialization.value
        }
    }

    /// Resolve an optional caller-supplied agent without configuring or replacing it.
    public func resolveAgent(_ agent: AIAgent? = nil) async -> AIAgent {
        if let agent {
            return agent
        }
        return await main
    }

    /// All registered agent names (stably sorted).
    public var registeredNames: [String] {
        StableSort.byName(Array(agents.keys))
    }

    /// All registered agents as (name, agent) pairs, sorted by name.
    public var allAgents: [(name: String, agent: AIAgent)] {
        StableSort.byName(agents.map {
            (name: $0.key, agent: $0.value)
        }, key: \.name)
    }
}
