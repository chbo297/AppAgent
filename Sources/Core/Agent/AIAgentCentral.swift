import Foundation

/// The reserved multi-Agent registry.
///
/// The SDK currently exposes `AIAgent.default` as the host-facing entry point. The
/// registry remains in the core so multiple Agents can be restored later without
/// moving lifecycle ownership back into UI or host code.
public actor AIAgentCentral {

    /// The registry used by the default host-facing Agent.
    public static let `default` = AIAgentCentral(sharedDefault: true)

    /// Well-known name for the process-wide default Agent.
    public static let mainName = AIAgent.mainName

    private var agents: [String: AIAgent] = [:]
    private var mainInitialization: (
        id: UUID,
        agent: AIAgent,
        task: Task<AIAgent, Never>,
        current: Locked<Bool>
    )?
    private let mainProviderCentral: ModelProviderCentral
    private let loadEndpointSettings: @Sendable () async -> AppAgentEndpointSettings
    private let managedCreationEnabled: Bool
    private var mainInitializationWaitObserver: (@Sendable () -> Void)?

    /// The management factory is retained for the future multi-Agent lifecycle.
    /// The default registry rejects managed creation until that mode is enabled.
    @discardableResult
    public func create(
        name: String,
        profile: AIAgentProfile = AIAgentProfile(),
        hostProfile: HostAppProfile = .fromBundle(),
        context: AIAgentContext = AIAgentContext(),
        toolCentral: ToolCentral = .default,
        providerCentral: ModelProviderCentral = .default,
        modelPolicy: ModelPolicy? = nil,
        toolPolicy: ToolCentral.ToolPolicy? = nil,
        memoryStorage: any MemoryStorage = FileMemoryStorage(),
        sessionStorage: any SessionStorage = FileSessionStorage(),
        skillsManager: SkillsManager = SkillsManager(),
        fileResources: FileResourceRegistry? = nil,
        appActionProvider: (any AppActionProvider)? = nil,
        hostInfoProvider: (any HostInfoProvider)? = nil,
        sessionSelectionStore: any SessionSelectionStore = UserDefaultsSessionSelectionStore()
    ) async throws -> AIAgent {
        guard managedCreationEnabled else {
            throw AgentManagementError.managedCreationDisabled
        }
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

    public init(
        mainProviderCentral: ModelProviderCentral = .default,
        loadEndpointSettings: @escaping @Sendable () async -> AppAgentEndpointSettings = {
            AppAgentSettingsStore.loadOrDefault()
        }
    ) {
        self.mainProviderCentral = mainProviderCentral
        self.loadEndpointSettings = loadEndpointSettings
        managedCreationEnabled = false
    }

    init(
        managedCreationEnabled: Bool,
        mainProviderCentral: ModelProviderCentral = .default,
        loadEndpointSettings: @escaping @Sendable () async -> AppAgentEndpointSettings = {
            AppAgentSettingsStore.loadOrDefault()
        }
    ) {
        self.mainProviderCentral = mainProviderCentral
        self.loadEndpointSettings = loadEndpointSettings
        self.managedCreationEnabled = managedCreationEnabled
    }

    private init(sharedDefault: Bool) {
        mainProviderCentral = .default
        loadEndpointSettings = {
            AppAgentSettingsStore.loadOrDefault()
        }
        managedCreationEnabled = !sharedDefault
    }

    // MARK: - Removal

    /// Remove an Agent from a private registry.
    @discardableResult
    public func remove(name: String) -> AIAgent? {
        guard managedCreationEnabled else {
            return nil
        }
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

    /// Get an Agent by name from the registry.
    public func agent(named name: String) async -> AIAgent? {
        if !managedCreationEnabled {
            return name == Self.mainName ? AIAgent.default : nil
        }
        if name == Self.mainName, let mainInitialization {
            mainInitializationWaitObserver?()
            return await mainInitialization.task.value
        }
        return agents[name]
    }

    /// The reusable process-wide default Agent, named `main`.
    public var main: AIAgent {
        get async {
            if !managedCreationEnabled {
                return AIAgent.default
            }
            if let mainInitialization {
                mainInitializationWaitObserver?()
                return await mainInitialization.task.value
            }
            if let existing = agents[Self.mainName] {
                return existing
            }

            // Reserve the name, but publish only after endpoint configuration is complete.
            let agent = AIAgent(
                id: Self.mainName,
                providerCentral: mainProviderCentral
            )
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

    /// Resolve an optional caller-supplied Agent without configuring or replacing it.
    public func resolveAgent(_ agent: AIAgent? = nil) async -> AIAgent {
        if let agent {
            return agent
        }
        return await main
    }

    /// Observe calls that join a pending private-registry `main` initialization.
    func setMainInitializationWaitObserver(_ observer: (@Sendable () -> Void)?) {
        mainInitializationWaitObserver = observer
    }

    /// All registered Agent names in a private registry.
    public var registeredNames: [String] {
        if !managedCreationEnabled {
            return [Self.mainName]
        }
        return StableSort.byName(Array(agents.keys))
    }

    /// All registered Agents as `(name, agent)` pairs.
    public var allAgents: [(name: String, agent: AIAgent)] {
        if !managedCreationEnabled {
            return [(name: Self.mainName, agent: AIAgent.default)]
        }
        return StableSort.byName(
            agents.map {
                (name: $0.key, agent: $0.value)
            },
            key: \.name
        )
    }
}

public enum AgentManagementError: LocalizedError {
    case managedCreationDisabled

    public var errorDescription: String? {
        "Managed Agent creation is reserved for the SDK and is currently disabled for host modules."
    }
}

/// Resources installed together, before the first session can capture them.
final class AgentRuntime: @unchecked Sendable {
    @Locked var profile: AIAgentProfile
    @Locked var hostProfile: HostAppProfile
    @Locked var toolCentral: ToolCentral
    @Locked var providerCentral: ModelProviderCentral
    @Locked var modelPolicy: ModelPolicy?
    @Locked var toolPolicy: ToolCentral.ToolPolicy?
    let context: AIAgentContext
    let sessionManager: AISessionManager
    let sessionSelectionStore: any SessionSelectionStore
    let memoryStore: MemoryStore
    let skillsManager: SkillsManager
    let appActionProvider: (any AppActionProvider)?
    let hostInfoProvider: (any HostInfoProvider)?

    init(
        profile: AIAgentProfile = AIAgentProfile(),
        hostProfile: HostAppProfile = .fromBundle(),
        context: AIAgentContext = AIAgentContext(),
        toolCentral: ToolCentral = .default,
        providerCentral: ModelProviderCentral = .default,
        modelPolicy: ModelPolicy? = nil,
        toolPolicy: ToolCentral.ToolPolicy? = nil,
        memoryStorage: any MemoryStorage = FileMemoryStorage(),
        sessionStorage: any SessionStorage = FileSessionStorage(),
        skillsManager: SkillsManager = SkillsManager(),
        appActionProvider: (any AppActionProvider)? = nil,
        hostInfoProvider: (any HostInfoProvider)? = nil,
        sessionSelectionStore: any SessionSelectionStore = UserDefaultsSessionSelectionStore()
    ) {
        _profile = Locked(wrappedValue: profile)
        _hostProfile = Locked(wrappedValue: hostProfile)
        _toolCentral = Locked(wrappedValue: toolCentral)
        _providerCentral = Locked(wrappedValue: providerCentral)
        _modelPolicy = Locked(wrappedValue: modelPolicy)
        _toolPolicy = Locked(wrappedValue: toolPolicy)
        self.context = context
        self.sessionManager = AISessionManager(storage: sessionStorage)
        self.sessionSelectionStore = sessionSelectionStore
        self.memoryStore = MemoryStore(config: profile.memoryConfig, storage: memoryStorage)
        self.skillsManager = skillsManager
        self.appActionProvider = appActionProvider
        self.hostInfoProvider = hostInfoProvider
    }
}

public enum AgentConfigurationError: LocalizedError {
    case alreadyConfiguredOrInUse

    public var errorDescription: String? {
        "Configure AIAgent.default once, before the first use of its resources or sessions."
    }
}
