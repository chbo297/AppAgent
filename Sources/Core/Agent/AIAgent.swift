//
//  AIAgent.swift
//  AppAgent
//

import Foundation

/// Top-level facade for the agent system.
///
/// Owns session lifecycle, memory, and skills. Each AIAgent holds references to
/// a `ToolCentral` and a `ModelProviderCentral` — defaulting to `.default`
/// but injectable for testing or multi-registry scenarios.
///
/// The app configures the single default Agent before starting its first session.
public final class AIAgent: @unchecked Sendable {

    /// Well-known identity of the process-wide default Agent.
    public static let mainName = "main"

    public static let `default` = AIAgent()

    /// 每个实例独立拥有模型测速。页面只订阅，任务不会反向持有 Agent。
    @MainActor private var probeManager: AppAgentModelProbeManager?
    @MainActor var modelProbes: AppAgentModelProbeManager {
        if let probeManager {
            return probeManager
        }
        let manager = AppAgentModelProbeManager(cache: AppAgentModelProbeCache(owner: id))
        probeManager = manager
        return manager
    }

    /// 供常驻 Agent 的宿主在关闭 SDK 时调用。终止本实例的测速并释放临时草稿，保留已保存接口的历史结果。
    @MainActor public func stopModelProbes() {
        probeManager?.reset()
        probeManager = nil
    }

    private struct Startup: Sendable {
        var runtime: AgentRuntime?
        var preparation: Task<Void, Never>?
    }

    private let startup = Locked(wrappedValue: Startup())
    private let loadSavedSettings: Bool

    /// Taking the default reference alone does not pick a configuration. Once resources
    /// are requested they are stable for the rest of the process.
    private func resources(_ state: inout Startup) -> AgentRuntime {
        if let runtime = state.runtime {
            return runtime
        }
        let runtime = AgentRuntime()
        runtime.sessionManager.agent = self
        state.runtime = runtime
        return runtime
    }

    private var runtime: AgentRuntime {
        startup.mutate {
            resources(&$0)
        }
    }

    init() {
        id = Self.mainName
        loadSavedSettings = true
    }

    // MARK: - Identity

    /// Stable storage identity.
    public let id: String

    // MARK: - Configuration (the "what")

    /// AIAgent profile: prompts, identity, memory, tool settings.
    public var profile: AIAgentProfile {
        get {
            runtime.profile
        }
        set {
            runtime.profile = newValue
        }
    }

    /// Fixed host-app definition, snapshotted when building a mask.
    public var hostProfile: HostAppProfile {
        get {
            runtime.hostProfile
        }
        set {
            runtime.hostProfile = newValue
        }
    }

    /// Shared runtime inputs. Masks never copy these into their fixed configuration.
    public var context: AIAgentContext {
        runtime.context
    }

    /// Tool filtering policy applied to all sessions created by this agent.
    /// Combined with session-level toolPolicy when resolving available tools.
    public var toolPolicy: ToolCentral.ToolPolicy? {
        get {
            runtime.toolPolicy
        }
        set {
            runtime.toolPolicy = newValue
        }
    }

    /// Tool central for this agent. Defaults to `.default` if not overridden at init.
    public var toolCentral: ToolCentral {
        get {
            runtime.toolCentral
        }
        set {
            runtime.toolCentral = newValue
        }
    }

    /// UI 扩展提供的不可变工具描述，限定到本 Agent，不污染共享 registry。
    @Locked
    var workspaceToolOverride: AppAgentWorkspaceTool? = nil

    /// Model selection policy for this agent (e.g., primary + fallbacks in "providerName/modelId" format).
    /// If nil, falls back to providerCentral.resolveDefault().
    public var modelPolicy: ModelPolicy? {
        get {
            runtime.modelPolicy
        }
        set {
            runtime.modelPolicy = newValue
        }
    }

    /// 宿主 UI 注入的「切换到某个会话」钩子。核心没有 current session 概念（那是 UI 概念），
    /// 由 `AppAgentViewController` 安装；未安装时 `session` 的 `switch` 会明确报未支持。
    @Locked
    public var activateSessionHandler: (@Sendable (String) -> Bool)?

    /// Provider central for this agent. Defaults to `.default` if not overridden at init.
    public var providerCentral: ModelProviderCentral {
        get {
            runtime.providerCentral
        }
        set {
            runtime.providerCentral = newValue
        }
    }

    // MARK: - Infrastructure (the "how")

    /// AISession lifecycle manager.
    public var sessionManager: AISessionManager {
        runtime.sessionManager
    }

    private var sessionSelectionStore: any SessionSelectionStore {
        runtime.sessionSelectionStore
    }

    /// Memory store coordinating long-term and hot memory.
    public var memoryStore: MemoryStore {
        runtime.memoryStore
    }

    /// Skills manager for skill discovery and lifecycle.
    public var skillsManager: SkillsManager {
        runtime.skillsManager
    }

    /// Optional host action bridge. When provided, `app_action` is registered
    /// with the SDK built-ins so every host can expose its own core actions
    /// through the same default tool.
    private var appActionProvider: (any AppActionProvider)? {
        runtime.appActionProvider
    }

    /// Optional host metadata extension used by the default `host_info` tool.
    private var hostInfoProvider: (any HostInfoProvider)? {
        runtime.hostInfoProvider
    }

    /// Delegate for lifecycle callbacks.
    @WeakLocked
    public var delegate: AIAgentDelegate?

    /// Wait until built-in tool registration is complete. Called automatically by `createSession`.
    public func ensureReady() async {
        let preparation = startup.mutate { state -> Task<Void, Never> in
            if let task = state.preparation {
                return task
            }
            let runtime = resources(&state)
            let task = Task {
                if loadSavedSettings && runtime.modelPolicy == nil {
                    await runtime.providerCentral.applyEndpointSettings(AppAgentSettingsStore.loadOrDefault(), to: self)
                }
                if runtime.profile.registerBuiltInTools {
                    await installBuiltInTools()
                }
            }
            state.preparation = task
            return task
        }
        await preparation.value
    }

    /// Build a fresh AIAgentMask snapshot from the agent's current configuration.
    /// Each call creates a new mask; existing sessions keep their own masks unchanged.
    public func buildMask() -> AIAgentMask {
        AIAgentMask(
            profile: self.profile,
            hostProfile: self.hostProfile,
            toolPolicy: self.toolPolicy,
            toolCentral: self.toolCentral,
            agent: self
        )
    }

    /// Isolated fixture initializer. Host code uses `default`.
    ///
    /// - Parameters:
    ///   - id: Storage identity for the fixture.
    ///   - profile: AIAgent profile (prompts, identity, memory, tool settings).
    ///   - hostProfile: Fixed host-app definition. Default: the main Bundle's App name.
    ///   - context: Shared runtime inputs retained by reference. Default: a new empty context.
    ///   - toolCentral: Tool registry for this agent. Default: `.default`.
    ///   - providerCentral: Provider registry for this agent. Default: `.default`.
    ///   - modelPolicy: Model selection policy (primary + fallbacks). Default: nil.
    ///   - memoryStorage: Storage backend for long-term memory. Default: FileMemoryStorage.
    ///   - sessionStorage: Storage backend for session persistence. Default: FileSessionStorage.
    ///   - sessionSelectionStore: Last selected session preference, keyed by agent ID.
    ///   - skillsManager: Skills manager. Default: auto-configured.
    init(
        id: String,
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
        appActionProvider: (any AppActionProvider)? = nil,
        hostInfoProvider: (any HostInfoProvider)? = nil,
        sessionSelectionStore: any SessionSelectionStore = UserDefaultsSessionSelectionStore()
    ) {
        self.id = id
        loadSavedSettings = false
        let runtime = AgentRuntime(profile: profile, hostProfile: hostProfile, context: context,
                                   toolCentral: toolCentral, providerCentral: providerCentral, modelPolicy: modelPolicy,
                                   toolPolicy: toolPolicy, memoryStorage: memoryStorage, sessionStorage: sessionStorage,
                                   skillsManager: skillsManager, appActionProvider: appActionProvider,
                                   hostInfoProvider: hostInfoProvider, sessionSelectionStore: sessionSelectionStore)
        runtime.sessionManager.agent = self
        startup.mutate {
            $0.runtime = runtime
        }
    }

    /// Install the host definition once, before using resources or starting UI.
    public func configure(
        profile: AIAgentProfile = AIAgentProfile(), hostProfile: HostAppProfile = .fromBundle(),
        context: AIAgentContext = AIAgentContext(), toolCentral: ToolCentral = .default,
        providerCentral: ModelProviderCentral = .default, modelPolicy: ModelPolicy? = nil,
        toolPolicy: ToolCentral.ToolPolicy? = nil, memoryStorage: any MemoryStorage = FileMemoryStorage(),
        sessionStorage: any SessionStorage = FileSessionStorage(), skillsManager: SkillsManager = SkillsManager(),
        appActionProvider: (any AppActionProvider)? = nil, hostInfoProvider: (any HostInfoProvider)? = nil,
        sessionSelectionStore: any SessionSelectionStore = UserDefaultsSessionSelectionStore()
    ) throws {
        let configured = AgentRuntime(profile: profile, hostProfile: hostProfile, context: context,
                                      toolCentral: toolCentral, providerCentral: providerCentral, modelPolicy: modelPolicy,
                                      toolPolicy: toolPolicy, memoryStorage: memoryStorage, sessionStorage: sessionStorage,
                                      skillsManager: skillsManager, appActionProvider: appActionProvider,
                                      hostInfoProvider: hostInfoProvider, sessionSelectionStore: sessionSelectionStore)
        configured.sessionManager.agent = self
        let installed = startup.mutate { state in
            guard state.runtime == nil else {
                return false
            }
            state.runtime = configured
            return true
        }
        guard installed else {
            throw AgentConfigurationError.alreadyConfiguredOrInUse
        }
    }

    // MARK: - Provider Resolution

    /// Resolve the model provider and model ID to use for requests.
    ///
    /// Resolution order:
    /// 1. `modelPolicy.primary` against `providerCentral`
    /// 2. `providerCentral.resolveDefault()` as fallback
    public func resolveProvider() async -> ResolvedModel? {
        await ensureReady()
        if let ref = modelPolicy?.primary,
           let result = await providerCentral.resolve(modelReference: ref) {
            return result
        }
        return await providerCentral.resolveDefault()
    }

    /// Apply a provider/model update to this agent and every existing session.
    ///
    /// The session selection is replaced atomically. A run that already captured
    /// its provider continues with the old snapshot; the next run reads the new
    /// provider and model.
    @discardableResult
    public func applyProviderUpdate(
        _ selected: ResolvedModel,
        modelPolicy: ModelPolicy? = nil
    ) -> Int {
        if let modelPolicy {
            self.modelPolicy = modelPolicy
        }

        var updatedCount = 0
        for session in sessionManager.allSessions {
            if session.switchModel(selected) {
                updatedCount += 1
            }
        }

        Logger.info(
            "AIAgent",
            "applyProviderUpdate: sessions=\(updatedCount), reference=\(selected.reference)"
        )
        return updatedCount
    }

    // MARK: - Built-in Tool Registration

    /// Register all SDK built-in tools into the tool central.
    /// Called automatically on init when `profile.registerBuiltInTools` is true.
    public func registerBuiltInTools() async {
        await ensureReady()
        await installBuiltInTools()
    }

    private func installBuiltInTools() async {
        let disabled = profile.disabledBuiltInTools

        // 按需加载：debug 组（ToolCentral 预置）平时只在提示词里占一行，load_tools 后才发完整定义。
        await toolCentral.register(LoadToolsTool())

        // Phase 1: Core tools
        if !disabled.contains("clarify") {
            await toolCentral.register(ClarifyTool())
        }
        if !disabled.contains("memory") {
            await toolCentral.register(MemoryTool())
        }
        if !disabled.contains("todo") {
            await toolCentral.register(TodoTool())
        }

        // Phase 2: File tools
        if !disabled.contains("file") {
            await toolCentral.register(FileTool(registry: profile.fileResources))
        }

        // Phase 2: Unified progressive skill tool
        if !disabled.contains("skill") {
            await toolCentral.register(SkillTool())
        }

        // Host action bridge. The provider is host-owned, while the tool
        // contract and execution policy remain part of the SDK.
        if !disabled.contains("app_action"), let appActionProvider {
            await toolCentral.register(AppActionTool(provider: appActionProvider))
        }

        // Phase 3: Media tools
        if !disabled.contains("text_to_speech") {
            await toolCentral.register(TextToSpeechTool(deferredGroup: ToolGroups.feedback))
        }

        // Phase 4: Advanced tools
        if !disabled.contains("delegate_task") {
            await toolCentral.register(DelegateTaskTool(deferredGroup: ToolGroups.research))
        }
        if !disabled.contains("session") {
            await toolCentral.register(SessionTool())
        }

        // System tools
        if !disabled.contains("clipboard") {
            await toolCentral.register(ClipboardTool())
        }
        if !disabled.contains("haptic") {
            await toolCentral.register(HapticTool(deferredGroup: ToolGroups.feedback))
        }

        // Hosted web search and direct reading of known URLs are independently configurable.
        if !disabled.contains("web_search") {
            await toolCentral.registerDefaultWebSearch()
        }
        if !disabled.contains("web_fetch") {
            await toolCentral.register(WebFetchTool(deferredGroup: ToolGroups.research))
        }

        // Phase 5: Host-introspection storage tools (group "host-storage")
        if !disabled.contains("app_user_defaults") {
            await toolCentral.register(AppUserDefaultsTool())
        }
        if !disabled.contains("device_info") {
            await toolCentral.register(DeviceInfoTool(deferredGroup: ToolGroups.environment))
        }
        if !disabled.contains("host_info") {
            await toolCentral.register(HostInfoTool(provider: hostInfoProvider, deferredGroup: ToolGroups.environment))
        }

        // Host runtime (group "host-runtime"). Requires UIKit for the default provider; hosts on
        // other platforms can register their own. app_ui is everyday; app_runtime_inspect is debug.
        #if canImport(UIKit)
        let runtimeProvider = DefaultRuntimeInspectProvider()
        if !disabled.contains(RuntimeInspectTool.uiToolName) {
            await toolCentral.register(RuntimeInspectTool.ui(provider: runtimeProvider))
        }
        if !disabled.contains(RuntimeInspectTool.objectsToolName) {
            await toolCentral.register(RuntimeInspectTool(provider: runtimeProvider))
        }
        if !disabled.contains("screenshot") {
            await toolCentral.register(ScreenshotTool())
        }
        if !disabled.contains("workspace") {
            await toolCentral.register(AppAgentWorkspaceTool())
        }
        #endif

        Logger.info("AIAgent", "registerBuiltInTools: registered built-in tools (disabled: \(disabled))")
    }

    // MARK: - AISession Convenience

    /// Restore once, then atomically select the last selected active session, the most recent
    /// active session, or a first session. Concurrent starts cannot publish duplicate first sessions.
    /// This does not activate UI; ordinary createSession remains independent of selection.
    public func prepareInitialSession() async throws -> AISession {
        try Task.checkCancellation()
        await ensureReady()
        while true {
            try Task.checkCancellation()
            let result = try await sessionManager.prepareInitialSession(selectionStore: sessionSelectionStore)
            if result.created {
                delegate?.aiAgent(self, didCreateSession: result.session)
            }
            try Task.checkCancellation()

            // A lifecycle operation or explicit selection may win after the queued operation
            // completes. Do not return an archived instance or overwrite that newer selection.
            if let selected = lastSelectedSession {
                return selected
            }
            if sessionManager.isActive(result.session) {
                return result.session
            }
        }
    }

    /// Remember a selection only if this is the exact active instance owned by this agent.
    @discardableResult
    public func recordSelectedSession(_ session: AISession) -> Bool {
        sessionManager.recordSelectedSession(session, selectionStore: sessionSelectionStore)
    }

    /// The persisted selection if it still refers to an active session. No UI shadow state.
    public var lastSelectedSession: AISession? {
        sessionManager.lastSelectedSession(selectionStore: sessionSelectionStore)
    }

    /// Create a new session.
    @discardableResult
    public func createSession(
        title: String = "New Chat",
        modelReference: String? = nil,
        toolPolicy: ToolCentral.ToolPolicy? = nil
    ) async -> AISession {
        // Wait for built-in tool registration to complete
        await ensureReady()

        // Resolve provider + model: prefer explicit modelReference, then agent's modelPolicy.primary
        let ref = modelReference ?? modelPolicy?.primary
        let model: ResolvedModel?
        if let ref, let selected = await providerCentral.resolve(modelReference: ref) {
            model = selected
        } else {
            model = await providerCentral.resolveDefault()
        }

        let session = await sessionManager.createSession(title: title, toolPolicy: toolPolicy, model: model)
        delegate?.aiAgent(self, didCreateSession: session)
        return session
    }

    /// Restore sessions once per agent lifetime. Failed loads remain retryable.
    public func restoreAll() async throws {
        // 恢复会话时会从 toolCentral 解析工具表。内置工具的注册是 init 里丢出去的
        // 异步 Task，若不等就绪就解析，拿到的是「注册到一半」的残缺工具集（注册顺序
        // 靠后的 web_fetch / screenshot 会缺），而模型看到的清单是实时全集，于是
        // 出现「清单里有、执行时 Tool not found」。所以必须先等就绪。
        await ensureReady()
        _ = try await sessionManager.restoreAllIfNeeded()
    }

    /// Move a conversation to recoverable history.
    public func archiveSession(_ id: String) async throws {
        try await sessionManager.archiveSession(id)
        delegate?.aiAgent(self, didArchiveSession: id)
    }

    /// Find a session by ID.
    public func session(id: String) -> AISession? {
        sessionManager.session(id: id)
    }

    /// All sessions sorted by updatedAt descending.
    public var allSessions: [AISession] {
        sessionManager.allSessions
    }

    // MARK: - Memory Convenience

    /// Add an entry to long-term memory.
    public func addMemory(_ entry: MemoryEntry) async throws {
        try await memoryStore.addLongTerm(entry)
    }

    /// Search long-term memory.
    public func searchMemory(query: String, limit: Int = 10) async -> [MemoryEntry] {
        await memoryStore.searchLongTerm(query: query, limit: limit)
    }

    /// Set a hot memory value.
    public func setHotMemory(key: String, value: String) async {
        await memoryStore.setHot(key: key, value: value)
    }

    // MARK: - Internal Callbacks

    /// Called by AISession when a run is rejected before starting (e.g. concurrency limit).
    /// Forwarded to the delegate; no run lifecycle callbacks follow.
    func sessionDidRejectRun(_ session: AISession, error: Error) {
        Logger.info("AIAgent", "sessionDidRejectRun: sessionId=\(session.id), error=\(error)")
        delegate?.aiAgent(self, session: session, didRejectRun: error)
    }

    /// Called by AISession after a successful agent run. Handles auto-save and delegate notification.
    func sessionDidCompleteRun(_ session: AISession, result: AIAgentFinish) {
        let autoPersist = session.executionPolicy.autoPersist
        Logger.info("AIAgent", "sessionDidCompleteRun: sessionId=\(session.id), textLength=\(result.text.count), autoPersist=\(autoPersist)")
        delegate?.aiAgent(self, session: session, didCompleteRun: result)
        if autoPersist && session.isDirty {
            Task { [weak self] in
                do {
                    try await self?.sessionManager.saveSession(session)
                    session.clearDirty()
                } catch {
                    Logger.error("AIAgent", "autoPersist failed: sessionId=\(session.id), error=\(error)")
                    if let self = self {
                        self.delegate?.aiAgent(self, session: session, didEncounterError: error)
                    }
                }
            }
        }
    }

    /// Called by AISession when an error occurs.
    func sessionDidEncounterError(_ session: AISession, error: Error) {
        Logger.error("AIAgent", "sessionDidEncounterError: sessionId=\(session.id), error=\(error)")
        delegate?.aiAgent(self, session: session, didEncounterError: error)
    }
}
