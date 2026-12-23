//
//  LLMExecutor.swift
//  AppAgent
//

import Foundation

// MARK: - LLM Executor

/// Drives the LLM provider ↔ tool execution cycle for a session.
///
/// Mounted as a persistent property on AISession. Each `run()` call resolves
/// the provider/model, resets per-run state, and drives the execution loop.
///
/// Responsibilities:
/// - System prompt assembly
/// - Tool resolution and parallel execution
/// - Provider streaming and retry
/// - Context compression
/// - Tool loop detection
public final class LLMExecutor: @unchecked Sendable {

    /// 发给模型的历史里最多保留几个带图的工具结果（截图等）的原图。
    /// 只留最近一张：真机一轮里连截 5 次，留两张时请求体在 500–830KB 之间来回，每轮首字慢 5–12 秒。
    static let recentToolImageLimit = 1

    /// 单次回复撞到输出上限（max_tokens）后，每轮最多自动续写几次。
    static let maxOutputContinuations = 3

    /// 续写时插给模型的指令（不展示）。措辞参照 Claude Code 的同类恢复提示；
    /// 有调用被截断时点名，否则模型常常原样再写一遍同样长的参数（实测 Kimi K3）。
    static func outputLimitResumeNote(discardedTools: [String]) -> String {
        var note = "[Output token limit hit. Resume directly from where you stopped: no apology, no recap. If the cut happened mid-sentence, continue mid-sentence. Break remaining work into smaller pieces.]"
        if !discardedTools.isEmpty {
            let names = discardedTools.map { "`\($0)`" }.joined(separator: ", ")
            note += "\n[Your call to \(names) was cut off by the output limit and was NOT executed. Call it again with arguments several times smaller; split long content across multiple calls.]"
        }
        return note
    }

    // MARK: - Dependencies (set once at init)

    private weak var session: AISession?
    private let retryPolicy: RetryPolicy
    private let compressor: (any ContextCompressor)?

    // MARK: - Thread Safety

    private let lock = ReadersWriterLock()

    /// The Task driving the run loop. Non-nil while running.
    private var _runTask: Task<Void, Never>?

    /// Identity of the run currently allowed to mutate session/UI state.
    private var _activeRunID: UUID?

    // 「这一轮发过终止事件了吗」是 per-run 的事实，已搬进 `TurnJournal`（一个 Bool）。
    // 放在这个长寿对象上时它需要 runID 作键 + 条数上限 + 淘汰策略，而淘汰策略正是
    // 一次真实 bug 的来源（按 `Set.first` 淘汰会误删当前 run，defer 兜底随即补发
    // 第二个 `.error`）。per-run 之后这套容器连同那类 bug 一起没了。

    /// 上一次把 turnRecord 写盘的时间（用于限流，见 `persistTurnState`）。
    private var _lastTurnPersistAt: Date?

    /// Current iteration number (1-based). Updated at the start of each iteration.
    @Locked
    public private(set) var currentIteration: Int = 0

    /// Whether the executor is currently running.
    var activeRunID: UUID? {
        lock.read {
            _activeRunID
        }
    }

    public var isRunning: Bool {
        activeRunID != nil
    }

    // MARK: - Init

    init(session: AISession,
         retryPolicy: RetryPolicy = RetryPolicy(),
         compressor: (any ContextCompressor)? = SimpleContextCompressor()) {
        self.session = session
        self.retryPolicy = retryPolicy
        self.compressor = compressor
    }

    // MARK: - Public API

    /// 一轮的请求从哪来：用户发言，或 App 代发（见 `AIAgentMessage.appRequest`）。
    public enum Request: Sendable {
        case user(String, attachments: [AIAgentMessage.Attachment], skillName: String? = nil)
        case app(String, trigger: String?)
    }

    /// Run the LLM execution loop for a user message.
    ///
    /// Integrates the full lifecycle: adds the user message, resolves the provider,
    /// manages UI state, drives the LLM ↔ tool loop, and updates the session on completion.
    public func run(
        _ text: String,
        attachments: [AIAgentMessage.Attachment] = []
    ) -> AsyncStream<AIAgentEvent> {
        run(.user(text, attachments: attachments))
    }

    /// Run the LLM execution loop for one request. 两种请求只在「怎么落进历史」上不同，其余完全一致。
    public func run(_ request: Request) -> AsyncStream<AIAgentEvent> {
        run(request, resultReference: nil)
    }

    func run(
        _ request: Request, resultReference: AIAgentResultReference?
    ) -> AsyncStream<AIAgentEvent> {
        let (outputStream, outputContinuation) = AsyncStream<AIAgentEvent>.makePair()
        let runID = UUID()

        // The output is an observation. Only the session controls this task's lifetime.
        let previous = lock.writeSync { () -> (UUID?, Task<Void, Never>?) in
            let previous = (_activeRunID, _runTask)
            _runTask = nil
            _activeRunID = runID
            session?.uiState.beginRunActivity(runID: runID)
            return previous
        }
        if let previousID = previous.0 {
            Logger.info("LLMExecutor", "replace: session=\(session?.id ?? "-") run=\(previousID) next=\(runID)")
        }
        previous.1?.cancel()

        let task = Task { [weak self] in
            guard let self else {
                outputContinuation.finish()
                return
            }

            let background = BackgroundActivity.Run { [weak self] in
                guard let self, let session = self.session, self.isActiveRun(runID) else { return }
                self.persistTurnState(session: session, force: true)
            }
            defer { background.release() }

            // 这一轮所有状态写入的唯一出口。依赖用闭包注入，journal 不认识 executor。
            let journal = TurnJournal(
                session: self.session,
                continuation: outputContinuation,
                runID: runID,
                isActive: { [weak self] in self?.isActiveRun(runID) ?? false },
                persist: { [weak self] session, force in
                    self?.persistTurnState(session: session, force: force)
                }
            )
            defer {
                if let session = self.session {
                    Task { [weak session] in
                        await session?.hostStateReporter.endRun(runID)
                    }
                }
                // 顺序要紧：先兜底补终止事件（这时 runID 还是 active，UI 状态才清得掉），
                // 再摘 task，最后关流。
                journal.finalizeIfNeeded()
                self.clearRunTask(runID: runID)
                self.session?.uiState.notifyChange(SessionUIState.runEndedKey)
                outputContinuation.finish()
            }

            guard let session = self.session else {
                journal.failed(AIAgentError.sessionReleased)
                return
            }

            guard !session.isHistoryReadOnly else {
                journal.failed(SessionLifecycleError.historyReadOnly)
                return
            }

            guard self.isActiveRun(runID), !Task.isCancelled else {
                journal.failed(AIAgentError.cancelled)
                return
            }

            // 先把 UI 拨到「刚开始」、落用户消息，再去等宿主状态：宿主慢的时候，
            // 用户至少看得到自己的话和「处理中」，也能按停止。
            journal.prepareUI()

            let turnID: Int
            let selectedName: String?
            let isPlainRequest: Bool
            var scopedReference: ResultReferenceScope?
            var referenceError: (any Error)?
            switch request {
            case .user(let text, let attachments, let skillName):
                selectedName = skillName
                isPlainRequest = attachments.isEmpty && skillName == nil && session.decisionParent == nil && resultReference == nil
                if let reference = resultReference {
                    do {
                        try reference.validate(in: session.id)
                        scopedReference = ResultReferenceScope(
                            session: ObjectIdentifier(session), runID: runID, reference: reference
                        )
                    } catch {
                        referenceError = error
                    }
                }
                turnID = session.addUserMessage(text, attachments: attachments, resultReference: scopedReference?.reference)
                Logger.info("LLMExecutor", "run: sessionId=\(session.id), text=\"\(text.prefix(100))\(text.count > 100 ? "..." : "")\", attachments=\(attachments.count), messageCount=\(session.messages.count)")
            case .app(let text, let trigger):
                selectedName = nil
                isPlainRequest = false
                turnID = session.addAppRequest(text, trigger: trigger)
                Logger.info("LLMExecutor", "run(app): sessionId=\(session.id), trigger=\(trigger ?? "-"), chars=\(text.count), messageCount=\(session.messages.count)")
            }
            journal.openTurn(turnID: turnID)
            if let referenceError {
                journal.failed(referenceError)
                return
            }
            await background.checkpoint()
            guard !Task.isCancelled else { journal.failed(AIAgentError.cancelled); return }

            if case .user = request, session.delegationDepth == 0, session.decisionParent == nil,
               self.isActiveRun(runID), let agent = session.agentMask?.agent {
                agent.delegate?.aiAgent(agent, session: session, didStartUserTurn: turnID)
            }

            let hasHostContextHistory = session.messages.contains { message in
                message.messageType == .hostState || message.messageType == .hostStateChange
            }
            await session.hostStateReporter.startRun(runID, hasHostContextHistory: hasHostContextHistory)
            guard self.isActiveRun(runID), !Task.isCancelled else {
                journal.failed(AIAgentError.cancelled)
                return
            }

            // Resolve provider from session
            guard let mask = session.agentMask, let agent = mask.agent else {
                let error = ModelError.providerError("No agent attached")
                Logger.error("LLMExecutor", "run: sessionId=\(session.id), no agent attached")
                // agent 还没 attach，所以不会回调 sessionDidEncounterError —— 与原行为一致。
                journal.failed(error)
                return
            }
            journal.attach(agent: agent)

            let modelSelection = session.modelSelectionSnapshot()
            guard let model = modelSelection.model else {
                let error = ModelError.providerError("No provider configured")
                Logger.error("LLMExecutor", "run: sessionId=\(session.id), no provider/model configured")
                journal.failed(error)
                return
            }

            // 记下这一轮实际用的模型（运行期回退后会再更新一次）。
            journal.recordModel(model.reference, stage: .preparing)

            let maxIter = mask.executionPolicy.maxIterations

            // Only temporary delegated sessions inherit the parent's turn grant.
            let inheritedGrant = session.decisionParent == nil ? nil : HostInspectionAccess.authorization
            let grant = inheritedGrant ?? HostInspectionAuthorization(session: session)
            defer { if inheritedGrant == nil { grant.invalidate() } }
            await withTaskCancellationHandler {
                await HostInspectionAccess.$authorization.withValue(grant) {
                    let selection = selectedName.map { name in
                        TurnSkillSelection(session: ObjectIdentifier(session), turnID: turnID, name: name)
                    }
                    await TurnSkillSelection.$current.withValue(selection) {
                        await AIAgentTurnRecord.$executingRunID.withValue(runID) {
                            await ResultReferenceScope.$current.withValue(scopedReference) {
                            await BackgroundActivity.$current.withValue(background) {
                                await self.runLoop(
                                    runID: runID,
                                    turnID: turnID,
                                    initialMessages: session.messages,
                                    isPlainRequest: isPlainRequest,
                                    model: model,
                                    modelSelectionGeneration: modelSelection.generation,
                                    maxIterations: maxIter,
                                    session: session,
                                    agent: agent,
                                    journal: journal,
                                    continuation: outputContinuation
                                )
                            }
                        }
                        }
                    }
                }
            } onCancel: {
                if inheritedGrant == nil { grant.invalidate() }
            }
        }

        let shouldCancelTask = lock.writeSync { () -> Bool in
            guard _activeRunID == runID else { return true }
            _runTask = task
            return false
        }
        if shouldCancelTask {
            task.cancel()
        }

        return outputStream
    }

    /// Cancel the current execution.
    public func cancel() {
        cancel(reason: "explicit")
    }

    func cancel(runID expected: UUID? = nil, reason: String) {
        let cancelled = lock.writeSync { () -> (id: UUID, task: Task<Void, Never>?)? in
            guard let runID = _activeRunID, expected == nil || expected == runID else {
                return nil
            }
            let task = _runTask
            _runTask = nil
            _activeRunID = nil
            session?.uiState.setStreaming(false)
            return (runID, task)
        }
        if let cancelled {
            cancelled.task?.cancel()
            Logger.info("LLMExecutor", "cancel: session=\(session?.id ?? "-") run=\(cancelled.id) reason=\(reason)")
        }
    }

    private func isActiveRun(_ runID: UUID) -> Bool {
        lock.read { _activeRunID == runID }
    }

    /// 把 turnRecord 的变化写盘。
    ///
    /// 阶段推进也写（这样进程被杀后能看出「上次卡在哪一步」），但**限流**：非强制写至多
    /// 每秒一次。不限流的话一轮要写好几遍整份会话 JSON（几十 KB），纯属浪费。
    /// 终局一定 `force: true`。
    private func persistTurnState(session: AISession, force: Bool) {
        guard let agent = session.agentMask?.agent,
              session.executionPolicy.autoPersist else { return }
        let shouldWrite: Bool = lock.writeSync {
            let now = Date()
            if !force, let last = _lastTurnPersistAt, now.timeIntervalSince(last) < 1.0 {
                return false
            }
            _lastTurnPersistAt = now
            return true
        }
        guard shouldWrite else { return }
        Task { [weak agent, weak session] in
            guard let agent, let session else { return }
            do {
                try await agent.sessionManager.saveSession(session)
            } catch {
                Logger.warning("LLMExecutor", "persistTurnState failed: \(error)")
            }
        }
    }


    private func clearRunTask(runID: UUID) {
        lock.writeSync {
            guard _activeRunID == runID else { return }
            _runTask = nil
            _activeRunID = nil
        }
    }

    // MARK: - System Prompt Assembly

    /// Assemble the final system prompt from profile, memory, tools, and session-level parts.
    ///
    /// - Parameter offer: 这一轮真正递给模型的工具清单及可加载组。由调用方解析一次传进来——自己再
    ///   解析一遍会二次命中 ToolCentral、并且让工厂工具多造一份实例。
    func assembleSystemPrompt(session: AISession,
                             offer: ToolOffer? = nil) async -> [ContentOrCacheControl<SystemPrompt>] {
        guard let mask = session.agentMask else {
            // No mask — minimal prompt
            var result: [ContentOrCacheControl<SystemPrompt>] = []
            result.append(.cacheControl)
            result.append(contentsOf: session.context.promptParts)
            return result
        }

        var result: [ContentOrCacheControl<SystemPrompt>] = []
        let profile = mask.profile
        var runtimeBuilders: [PromptBuilder] = []

        // 1. Prompt builders
        var runtimeTailStarted = false
        for builder in profile.promptBuilders {
            if case .closure = builder.content {
                runtimeTailStarted = true
            }
            if runtimeTailStarted {
                runtimeBuilders.append(builder)
            } else if case .text(let text) = builder.content {
                result.append(.content(SystemPrompt(text, kind: .sharedRules)))
            }
        }

        // Host definition is rendered once, alongside the fixed Agent definition.
        if let prompt = mask.hostProfile.systemPrompt {
            result.append(.content(prompt))
        }

        // Tool instructions share the fixed prefix; memory must not precede them.
        let resolvedOffer: ToolOffer
        if let offer {
            resolvedOffer = offer
        } else {
            resolvedOffer = await toolOffer(session: session)
        }
        if let instructions = profile.toolInstructions(for: resolvedOffer.tools) {
            result.append(.content(instructions))
        }
        if let sources = resolvedOffer.sourcesPrompt {
            result.append(.content(SystemPrompt(sources, kind: .sharedRules)))
        }

        // Cache placement is independent of the purpose of each segment.
        result.append(.cacheControl)

        if let memoryStore = mask.agent?.memoryStore {
            for prompt in await memoryStore.assembleMemoryPrompts() {
                result.append(.content(prompt))
            }
        }
        runtimeBuilders.append(contentsOf: session.context.defaultContext?.promptBuilders ?? [])
        for builder in runtimeBuilders {
            switch builder.content {
            case .text(let text):
                result.append(.content(SystemPrompt(text, kind: .turnRules)))
            case .closure(let resolver):
                if let text = await resolver(session) {
                    result.append(.content(SystemPrompt(text, kind: .turnRules)))
                }
            }
        }
        result.append(contentsOf: session.context.promptParts)

        return result
    }

    // MARK: - Tool Resolution

    struct ToolOffer: Sendable {
        let tools: [any ToolProtocol]
        let sourcesPrompt: String?

        let screenContext: (any MessageContextProvider)?

        init(tools: [any ToolProtocol], sourcesPrompt: String? = nil, screenContext: (any MessageContextProvider)? = nil) {
            self.screenContext = screenContext
            self.tools = tools
            self.sourcesPrompt = sourcesPrompt
        }
    }

    /// Apply current session policy, including tools that await loading.
    func policyFilteredTools(session: AISession) async -> [String: any ToolProtocol] {
        // Build policy chain: agent policy (from mask) → session policy
        var policies: [ToolCentral.ToolPolicy] = []
        if let agentPolicy = session.agentMask?.toolPolicy {
            policies.append(agentPolicy)
        }
        if let mask = session.agentMask {
            policies.append(.init(excludedNames: mask.profile.disabledBuiltInTools))
        }
        if let sessionPolicy = session.toolPolicy {
            policies.append(sessionPolicy)
        }

        // Eligible per-session instances override registry entries with the same name.
        // Tell the registry which instances we already have before it invokes any factories.
        let installedTools = session.installedTools
        let survivingInstalled = ToolCentral.ToolPolicy.apply(
            policies,
            to: Set(installedTools.keys),
            groupOf: {
                installedTools[$0]?.group
            }
        )
        var allTools = installedTools.filter {
            survivingInstalled.contains($0.key)
        }
        if let central = session.agentMask?.toolCentral {
            allTools = await central.resolveTools(policies: policies, overridingWith: allTools)
        }
        #if canImport(UIKit)
        // Apply after the merge so an older installed description cannot hide the agent override.
        allTools = AppAgentWorkspaceTool.configuredTools(
            allTools, for: session.agentMask?.agent, policies: policies
        )
        #endif

        return allTools
    }

    /// Get the current list of available tools (filtered, stably sorted by name).
    func availableTools(session: AISession) async -> [any ToolProtocol] {
        await toolOffer(session: session).tools
    }

    private func toolOffer(session: AISession) async -> ToolOffer {
        let tools = await policyFilteredTools(session: session)
        let eligible = tools.values.filter(\.enabled)
        let deferredGroups = Set(eligible.compactMap(\.deferredGroup))
        let loadedGroups = deferredGroups.isEmpty ? [] : session.loadedToolGroups(groupOf: { name in
            tools[name]?.deferredGroup
        })
        let canOfferLoader = eligible.contains { tool in
            tool.name == LoadToolsTool.toolName
                && (tool.deferredGroup.map {
                    loadedGroups.contains($0)
                } ?? true)
        }
        let pending = canOfferLoader ? deferredGroups.subtracting(loadedGroups) : []
        let sources = await session.agentMask?.toolCentral.requestToolSources(pendingGroups: pending)
        var offered = eligible.filter { tool in
            if tool.name == LoadToolsTool.toolName {
                return canOfferLoader && sources?.hasPendingGroups == true
            }
            guard let group = tool.deferredGroup else {
                return true
            }
            return loadedGroups.contains(group)
        }

        RuntimeInspectTool.configureUIParameters(in: &offered)
        return ToolOffer(
            tools: StableSort.byName(offered) {
                $0.name
            },
            sourcesPrompt: sources?.prompt,
            screenContext: eligible.compactMap {
                $0 as? WebInspectTool
            }.first.flatMap { web in
                (canOfferLoader || loadedGroups.contains(ToolGroups.webPage)) ? web.screenContext(for: session) : nil
            }
        )
    }

    // MARK: - Model Fallback

    /// 按 modelPolicy 顺序重新解析并逐个真实探测候选模型。
    ///
    /// 每个候选只会在本次调用中探测一次；返回的 attemptedKeys 由调用方合并到
    /// 本轮 triedModelKeys，避免探测失败的候选在下一次 fallback 分支中重复请求。
    private func resolveAndProbeNextModel(
        agent: AIAgent,
        policyRefs: [String],
        tried: Set<String>,
        requiresImages: Bool,
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>]
    ) async -> (
        next: ResolvedModel?,
        attemptedKeys: Set<String>
    ) {
        var attemptedKeys: Set<String> = []
        for ref in policyRefs {
            guard !Task.isCancelled else {
                break
            }
            guard let resolved = await agent.providerCentral.resolve(modelReference: ref) else {
                continue
            }
            let key = resolved.reference
            guard !tried.contains(key), !attemptedKeys.contains(key) else {
                continue
            }
            if requiresImages && !ModelImageSupport.allowsImages(resolved) {
                continue
            }
            attemptedKeys.insert(key)

            guard resolved.provider.modelSpec(for: resolved.modelId) != nil else {
                continue
            }
            guard await probeModel(
                model: resolved,
                messages: messages,
                system: system,
                tools: tools
            ) else {
                continue
            }
            return (
                next: resolved,
                attemptedKeys: attemptedKeys
            )
        }
        return (next: nil, attemptedKeys: attemptedKeys)
    }

    /// 用当前 session 的消息、系统提示和工具定义做一次最小真实流式请求。
    /// 这同时验证了候选的接口可达性和当前 session 的协议/上下文兼容性。
    private func probeModel(
        model: ResolvedModel,
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>]
    ) async -> Bool {
        guard !Task.isCancelled else {
            return false
        }
        await BackgroundActivity.current?.checkpoint()
        guard !Task.isCancelled else { return false }
        let provider = model.provider
        let timeout = min(max(provider.requestTimeout, 1), 20)
        let probeMessages = !ModelImageSupport.allowsImages(model)
            ? SimpleContextCompressor.retainingRecentImages(messages, keep: 0, allowsImages: false)
            : messages
        do {
            return try await Self.withTimeout(timeout) {
                let stream = ModelRequestLogContext.$origin.withValue("fallback_probe") {
                    provider.streamCompletion(messages: probeMessages, system: system, tools: tools, modelId: model.modelId)
                }
                for try await event in stream {
                    try Task.checkCancellation()
                    switch event {
                    case .textDelta(let text) where !text.isEmpty:
                        return true
                    case .toolCall:
                        return true
                    case .done(let stopReason):
                        if stopReason != .toolUse {
                            return true
                        }
                    default:
                        continue
                    }
                }
                throw ModelError.providerError("fallback probe returned no usable output")
            }
        } catch {
            if Task.isCancelled {
                return false
            }
            let classified = ErrorClassifier.classify(error)
            ModelImageSupport.recordRejection(classified, model: model, messages: probeMessages)
            Logger.warning(
                "LLMExecutor",
                "fallback probe failed: model=\(model.reference), reason=\(classified.reason)"
            )
            AppAgentDebugLog.shared.record(
                .failure,
                message: "回退模型可用性探测失败：\(classified.message)",
                provider: model.providerName,
                apiProtocol: provider.apiProtocol.rawValue,
                modelId: model.modelId,
                reason: "fallback_probe_\(classified.reason.rawValue)",
                statusCode: classified.statusCode
            )
            return false
        }
    }

    private static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                return try await body()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer {
                group.cancelAll()
            }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            return result
        }
    }

    // MARK: - Context Compaction (主动 / 报错后两处共用)

    /// 发给模型的估算长度超过窗口的这个比例就主动压缩。
    static let compactionTriggerRatio = 0.85

    /// 压缩目标：窗口的这个比例。留足余量，避免下一两次工具往返又顶到阈值。
    static let compactionTargetRatio = 0.4

    /// 把 `state.providerMessages` 压到窗口的 `compactionTargetRatio`。
    ///
    /// 压缩会把旧的宿主快照和工具结果（连同附在后面的使用手册）一起截掉，所以要让宿主基线失效、
    /// 下次强制重拍快照，并清空已下发的工具手册记录。返回 false = 没有压缩器或不知道窗口大小。
    private func compactProviderMessages(
        state: inout RunLoopState,
        session: AISession,
        reason: String
    ) async -> Bool {
        guard let compressor = self.compressor,
              let contextWindow = state.provider.modelSpec(for: state.modelId)?.contextWindow else {
            return false
        }
        let estimatedTokens = compressor.estimateTokens(messages: state.providerMessages)
        let targetTokens = Int(Double(contextWindow) * Self.compactionTargetRatio)
        let beforeCount = state.providerMessages.count
        state.providerMessages = await compressor.compress(
            messages: state.providerMessages,
            targetTokens: targetTokens
        )
        await session.hostStateReporter.invalidateModelBaseline()
        state.forceFullHostStateNextRequest = true
        state.messageContextSnapshot = nil
        session.deliveredToolGuides = []
        Logger.info("LLMExecutor", "context compressed (\(reason)): ~\(estimatedTokens) → target ~\(targetTokens) tokens, messages: \(beforeCount) → \(state.providerMessages.count)")
        // 压缩会改变模型看到的内容，诊断包里必须看得到，否则「答非所问」只能拼原始请求去查。
        AppAgentDebugLog.shared.record(
            .info,
            message: "上下文压缩（\(reason)）：估算 ~\(estimatedTokens) tokens，目标 ~\(targetTokens)（窗口 \(contextWindow)），消息 \(beforeCount) → \(state.providerMessages.count) 条",
            sessionId: session.id,
            provider: state.model.providerName,
            apiProtocol: state.provider.apiProtocol.rawValue,
            modelId: state.modelId,
            iteration: state.iteration,
            reason: "context_compressed"
        )
        return true
    }

    // MARK: - Model Switch (两处共用)

    /// 换下一个还没试过的模型，重跑这一轮。
    ///
    /// 流错误回退与协议异常（`stop=tool_use` 但 0 个调用）走的是**同一套动作**，
    /// 只有 `reason` 与 debug-log 文案不同，所以合在这里，别再各写一份。
    /// 副作用清单（顺序有讲究）：
    /// 1. 轮次预算守卫 —— 探测会真的发请求，预算用完就别探了；
    /// 2. 探测候选 → 取消守卫（探测期间用户可能按了停止）；
    /// 3. `triedModelKeys` 并入本次探测过的全部 key，避免回退绕圈；
    /// 4. 改 `state` 的 6 个字段（含 `retryCount = 0`：新模型重新给满重试额度）；
    /// 5. 仅当仍是 active run 且之前没被拒过，才把新模型发布回会话；
    ///    `expectedGeneration` 不匹配说明用户自己换过模型，此后不再尝试发布。
    private func switchToNextModel(
        reason: String,
        requiresImages: Bool = false,
        preferredImageModel: ResolvedModel? = nil,
        debugMessage: (_ from: String, _ to: String) -> String,
        state: inout RunLoopState,
        context: ModelSwitchContext
    ) async -> ModelSwitchOutcome {
        guard preferredImageModel != nil || state.iteration < context.maxIterations else {
            return .budgetExhausted
        }

        #if canImport(UIKit) && canImport(WebKit)
        await WebInspectHighlight.clear(runID: context.runID)
        #endif
        let next: ResolvedModel
        let needsImage = requiresImages || (state.model.isSettingsModel && (
            ModelImageSupport.requiresImage(state.providerMessages, turnID: context.turnID) ||
            Self.resumedImageID(in: state.currentMessages, session: context.session, turnID: context.turnID) != nil
        ))
        if let preferredImageModel {
            next = preferredImageModel
        } else if needsImage && state.model.isSettingsModel {
            guard let route = await ModelImageSupport.choose(
                current: state.model, agent: context.agent, excluding: state.triedModelKeys,
                withTools: !context.toolSegments.isEmpty
            ) else {
                return Task.isCancelled ? .cancelled : .noCandidateLeft
            }
            next = route
        } else {
            let fallback = await self.resolveAndProbeNextModel(
                agent: context.agent,
                policyRefs: context.agent.modelPolicy.map {
                    [$0.primary] + $0.fallbacks
                } ?? [],
                tried: state.triedModelKeys,
                requiresImages: needsImage,
                messages: state.providerMessages,
                system: context.systemParts,
                tools: context.toolSegments
            )
            state.triedModelKeys.formUnion(fallback.attemptedKeys)
            guard let resolved = fallback.next else {
                return Task.isCancelled ? .cancelled : .noCandidateLeft
            }
            next = resolved
        }
        guard !Task.isCancelled else {
            return .cancelled
        }
        state.triedModelKeys.insert(next.reference)
        if needsImage {
            state.canPublishFallback = false
        }

        state.forceFullHostStateNextRequest = true
        state.messageContextSnapshot = nil
        // 换模型要从完整历史重建「发给模型的视图」，而不是直接用原始历史：否则会带回已剔除的
        // 孤儿轮（Anthropic 连续 user 报错）、丢掉中断说明和最新请求上的上下文包装。
        state.providerMessages = await self.prepareMessagesForProvider(
            state.currentMessages,
            session: context.session,
            turnID: context.turnID,
            isFirstIteration: true
        )
        let from = "\(state.modelId)@\(state.provider.apiProtocol.rawValue)"
        state.model = next
        state.retryCount = 0

        Logger.info("LLMExecutor", "model fallback: \(from) → \(next.reference) (reason=\(reason))")
        AppAgentDebugLog.shared.record(
            .fallback,
            message: debugMessage(from, next.reference),
            sessionId: context.session.id,
            provider: next.providerName,
            apiProtocol: next.provider.apiProtocol.rawValue,
            modelId: next.modelId,
            iteration: state.iteration,
            reason: reason
        )

        if self.isActiveRun(context.runID) {
            context.session.advanceTurnStage(
                turnID: context.turnID, stage: .requesting, modelRef: next.reference, runID: context.runID
            )
        }
        if self.isActiveRun(context.runID), state.canPublishFallback {
            let published = context.session.switchModel(
                next,
                expectedGeneration: state.modelSelectionGeneration
            )
            if published {
                state.modelSelectionGeneration &+= 1
            } else {
                state.canPublishFallback = false
            }
        }
        return .switched
    }

    // MARK: - Run Loop


    private func runLoop(
        runID: UUID,
        turnID: Int,
        initialMessages: [AIAgentMessage],
        isPlainRequest: Bool,
        model: ResolvedModel,
        modelSelectionGeneration: UInt64,
        maxIterations: Int,
        session: AISession,
        agent: AIAgent,
        journal: TurnJournal,
        continuation: AsyncStream<AIAgentEvent>.Continuation
    ) async {
        // 这一轮会变的全部状态都在这里（原先是摊开的 11 个 var，见 RunLoopState）。
        // turnID 在创建用户消息时分配并传入，不能重读可能已被下一次 run 推进的 currentTurnID。
        var state = RunLoopState(
            initialMessages: initialMessages,
            model: model,
            modelSelectionGeneration: modelSelectionGeneration,
            initialModelKey: model.reference
        )

        func finishWithError(_ error: Error, messages: [AIAgentMessage]) {
            journal.failed(error, messages: messages)
        }

        /// 阶段推进的唯一入口。三层门控与顺序都在 `TurnJournal` 里。
        func setStage(_ stage: AIAgentRunStage) {
            journal.advanceStage(stage)
        }

        func discardPreparedHostContext(_ preparation: PreparedHostContext?) async {
            guard let preparation else {
                return
            }
            await session.hostStateReporter.discard(preparation)
        }

        func commitPreparedHostContext(_ preparation: PreparedHostContext?) async -> Bool {
            guard let preparation else {
                return true
            }
            do {
                try await session.hostStateReporter.commit(preparation)
                return true
            } catch {
                Logger.warning(
                    "LLMExecutor",
                    "host context commit rejected; forcing a fresh snapshot: \(error)"
                )
                await session.hostStateReporter.invalidateModelBaseline()
                return false
            }
        }

        defer {
            #if canImport(UIKit) && canImport(WebKit)
            Task { @MainActor in
                WebInspectHighlight.clear(runID: runID)
            }
            #endif
            if self.isActiveRun(runID) {
                session.uiState.setStreaming(false)
            }
        }

        var skillContext: AIAgentMessage?
        var didPrepareSkills = false

        // 每次请求都占用会话的总预算。传输重试沿用当前展示轮次，独立记录尝试次数。
        var preparation: Tool.PreviousResult?
        var loadedGroup: String?
        var inspection = InspectionSequence()
        let localValues = ToolLocalValues()

        // An empty retry consumes the request budget without advancing the tool sequence.
        var emptyRetries = 0
        var round = 0
        var retryingTransport = false
        while state.iteration < maxIterations {
            await BackgroundActivity.current?.checkpoint()
            guard !Task.isCancelled else {
                let error = AIAgentError.cancelled
                Logger.info("LLMExecutor", "cancelled at iteration \(state.iteration)")
                finishWithError(error, messages: state.currentMessages)
                return
            }

            // Verify session is still alive
            guard self.session != nil else {
                let error = AIAgentError.sessionReleased
                Logger.error("LLMExecutor", "session released during execution at iteration \(state.iteration)")
                finishWithError(error, messages: state.currentMessages)
                return
            }

            let iterationStarted = ProcessInfo.processInfo.systemUptime
            state.iteration += 1
            currentIteration = state.iteration
            if !retryingTransport {
                round += 1
                journal.advanceRound(round)
                continuation.yield(.started(turn: round))
            }
            retryingTransport = false
            Logger.info("LLMExecutor", "--- iteration \(state.iteration)/\(maxIterations) start, messageCount=\(state.currentMessages.count) ---")

            // 1. Get available tools (filtered, sorted)
            let offer = await toolOffer(session: session)
            let availableTools = offer.tools
            // Offer 与 execute 必须同源：下面 `executeSingleTool` 用 `tool(named:)` 查表，
            // 所以先把执行表对齐到刚算出的清单，避免「清单里有、执行时找不到」。
            session.syncInstalledTools(availableTools)
            if !didPrepareSkills {
                do {
                    skillContext = try await session.skillRequestContext(
                        tool: availableTools.compactMap { tool in
                            tool as? SkillTool
                        }.first,
                        selectedName: TurnSkillSelection.current?.name,
                        turnID: turnID
                    )
                    didPrepareSkills = true
                } catch {
                    finishWithError(error, messages: state.currentMessages)
                    return
                }
            }
            Logger.debug("LLMExecutor", "availableTools: [\(availableTools.map(\.name).joined(separator: ", "))]")

            // 2. Assemble system prompt（复用上面那份清单，别再解析一遍）
            let systemParts = await self.assembleSystemPrompt(session: session, offer: offer)
            let contentCount = systemParts.filter { if case .content = $0 { return true }; return false }.count
            let cacheCount = systemParts.filter { if case .cacheControl = $0 { return true }; return false }.count
            Logger.debug("LLMExecutor", "systemPrompt: \(contentCount) content segments, \(cacheCount) cache markers")

            // 3. Build tools array with cache control at the end
            var toolSegments: [ContentOrCacheControl<any ToolProtocol>] = availableTools.map { .content($0) }
            if !toolSegments.isEmpty {
                toolSegments.append(.cacheControl)
            }

            // 换模型那一步要用到的、这一轮内不变的上下文（两处共用，见 switchToNextModel）。
            let switchContext = ModelSwitchContext(
                session: session,
                agent: agent,
                runID: runID,
                turnID: turnID,
                maxIterations: maxIterations,
                systemParts: systemParts,
                toolSegments: toolSegments
            )

            // 4. Build the provider-only view once; the complete historical view
            // remains unchanged for UI, persistence and every terminal path.
            if state.iteration == 1 {
                state.providerMessages = await self.prepareMessagesForProvider(
                    state.currentMessages,
                    session: session,
                    turnID: turnID,
                    isFirstIteration: true
                )
            }
            // Project history before matching capabilities. Old images alone must not switch the model.
            let resumedImageID = Self.resumedImageID(in: state.currentMessages, session: session, turnID: turnID)
            func projectedImages(_ state: RunLoopState, allowed: Bool) -> [AIAgentMessage] {
                SimpleContextCompressor.retainingRecentImages(
                    state.providerMessages, keep: Self.recentToolImageLimit, currentTurnID: turnID,
                    allowsImages: allowed, resumedImageID: resumedImageID, sourceMessages: state.currentMessages,
                    defersHistoricalScreenshots: state.model.isSettingsModel || session.executionPolicy.defersHistoricalScreenshots
                )
            }
            state.providerMessages = projectedImages(state, allowed: true)
            let needsImage = resumedImageID != nil || ModelImageSupport.requiresImage(state.providerMessages, turnID: turnID)
            var preferred: ResolvedModel?
            if needsImage && state.model.isSettingsModel {
                guard let route = await ModelImageSupport.choose(
                    current: state.model, agent: agent, excluding: state.triedModelKeys.subtracting([state.model.reference]),
                    withTools: !toolSegments.isEmpty
                ) else {
                    let error = ModelError.providerError("暂时无法识别图片。请在模型配置中测速并启用支持图片的模型。")
                    finishWithError(Task.isCancelled ? AIAgentError.cancelled : error, messages: state.currentMessages)
                    return
                }
                preferred = route
            }
            let needsSwitch = preferred.map {
                $0.reference != state.model.reference
            } ?? (!ModelImageSupport.allowsImages(state.model) && agent.modelPolicy?.fallbacks.isEmpty == false)
            if needsImage && needsSwitch {
                let outcome = await switchToNextModel(
                    reason: "image_input_unsupported", requiresImages: true, preferredImageModel: preferred,
                    debugMessage: { from, to in
                        "图片任务临时切换 \(from) → \(to)"
                    },
                    state: &state, context: switchContext
                )
                if case .cancelled = outcome {
                    finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                    return
                }
                state.providerMessages = projectedImages(state, allowed: true)
            }
            if !ModelImageSupport.allowsImages(state.model) {
                state.providerMessages = projectedImages(state, allowed: false)
            }
            if state.iteration == 1 {
                Self.restoreToolGuides(in: state.providerMessages, session: session)
            }
            if let compressor = self.compressor,
               let contextWindow = state.provider.modelSpec(for: state.modelId)?.contextWindow,
               compressor.estimateTokens(messages: state.providerMessages)
                   > Int(Double(contextWindow) * Self.compactionTriggerRatio) {
                if await self.compactProviderMessages(state: &state, session: session, reason: "接近窗口上限") {
                    journal.notice("对话接近长度上限，已自动压缩较早的内容")
                }
            }

            // 5. Stream completion from provider
            var messagesForProvider = state.providerMessages
            if let skillContext,
               !messagesForProvider.contains(where: { message in
                   message.id == skillContext.id
               }) {
                let requestIndex = messagesForProvider.firstIndex { message in
                    message.turnID == turnID && message.opensTurn
                } ?? 0
                messagesForProvider.insert(skillContext, at: requestIndex)
            }
            let contextSnapshot = await messageContextSnapshot(
                session: session, previous: state.messageContextSnapshot, screenContext: offer.screenContext
            )
            guard self.isActiveRun(runID), !Task.isCancelled else {
                finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                return
            }

            // Read the host source after external facts have finished suspending.
            let preparedHostContext: PreparedHostContext?
            do {
                preparedHostContext = try await session.hostStateReporter.prepare(
                    runID: runID,
                    forceFullState: state.forceFullHostStateNextRequest
                )
            } catch {
                Logger.error("LLMExecutor", "host context preparation failed: \(error)")
                finishWithError(error, messages: state.currentMessages)
                return
            }
            state.forceFullHostStateNextRequest = false

            await BackgroundActivity.current?.checkpoint()
            // Host reads may also finish after cancellation or run replacement.
            guard self.isActiveRun(runID), !Task.isCancelled else {
                await discardPreparedHostContext(preparedHostContext)
                finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                return
            }
            let contextMessage = MessageContextFormatter.message(
                contextSnapshot, previous: state.messageContextSnapshot, turnID: turnID
            )
            let observations = [contextMessage, preparedHostContext?.message(turnID: turnID)].compactMap { message in
                message
            }
            Self.insertObservations(observations, into: &messagesForProvider)
            let requestID = UUID().uuidString
            let uiState = session.uiState
            uiState.beginRequest(.init(id: requestID, retry: state.retryCount), runID: runID, turnID: turnID)
            let activity = StreamIdleGuard.Activity { [weak uiState] phase in
                uiState?.advanceRequest(phase, requestID: requestID)
            }
            let timeouts = session.agentMask?.profile.modelRequestTimeouts(state.provider.baseURL) ?? ModelRequestTimeouts()
            activity.state.mutate {
                $0.timeouts = timeouts
                $0.metrics.firstContentBudget = timeouts.firstContent
            }
            var firstText: TimeInterval?
            var streamEnded: TimeInterval?
            var toolBatchMs: Int?
            defer {
                let metrics = activity.state.wrappedValue.metrics
                Logger.info("LLMExecutor", "requestMetrics request=\(requestID) iteration=\(state.iteration) round=\(round) "
                            + metrics.summary(iterationStarted: iterationStarted, firstText: firstText,
                                              streamEnded: streamEnded, toolBatchMs: toolBatchMs))
            }
            let providerStream = StreamIdleGuard.Activity.$current.withValue(activity) {
                ModelRequestLogContext.$requestID.withValue(requestID) {
                    state.provider.streamCompletion(
                        messages: messagesForProvider,
                        system: systemParts,
                        tools: toolSegments,
                        modelId: state.modelId
                    )
                }
            }
            let stream = StreamIdleGuard.wrap(
                providerStream,
                idleLimit: session.executionPolicy.streamIdleTimeout,
                activity: activity
            )
            // 请求已发出，等首个内容：卡在这一步基本是网络 / 鉴权 / 网关问题。
            setStage(.requesting)
            Logger.debug("LLMExecutor", "streamCompletion requested: request=\(requestID), session=\(session.id), iteration=\(state.iteration), provider=\(state.model.providerName), protocol=\(state.provider.apiProtocol.rawValue), model=\(state.modelId), messageCount=\(messagesForProvider.count), toolCount=\(toolSegments.count)")
            AppAgentDebugLog.shared.record(
                .request,
                message: "发起模型请求（消息 \(state.currentMessages.count) 条，工具 \(toolSegments.count) 个）",
                sessionId: session.id,
                requestId: requestID,
                provider: state.model.providerName,
                apiProtocol: state.provider.apiProtocol.rawValue,
                modelId: state.modelId,
                iteration: state.iteration
            )
            let streamStart = Date()

            // Consume the stream
            journal.beginAttempt()
            var assistantText = ""
            var renderer = ToolValueRenderer(localValues)
            var template: String?

            func emit(_ text: String) {
                guard !text.isEmpty else {
                    return
                }
                assistantText += text
                journal.contentDelta(text)
            }

            var toolCalls: [AIAgentMessage.ToolCall] = []
            var toolCallIDs: Set<String> = []
            var discardedToolNames: [String] = []
            var stopReason: ProviderStreamEvent.StopReason = .endTurn
            var receivedStopReason = false

            do {
                defer {
                    if streamEnded == nil {
                        streamEnded = ProcessInfo.processInfo.systemUptime
                    }
                }
                for try await event in stream {
                    try await BackgroundActivity.checkpoint()
                    switch event {
                    case .textDelta(let delta):
                        if firstText == nil && !delta.isEmpty {
                            firstText = ProcessInfo.processInfo.systemUptime
                        }
                        // Ordinary text stays on the streaming fast path. Retain a compact copy
                        // only from the first possible reference, even across delta boundaries.
                        if template == nil && delta.contains("{") {
                            template = assistantText
                        }
                        if template != nil {
                            template?.append(delta)
                            emit(renderer.render(delta, final: false))
                        } else {
                            emit(delta)
                        }

                    case .reasoningDelta(let delta):
                        // 思考过程只用于展示：进 uiState 与事件流，不写入消息历史。
                        journal.reasoningDelta(delta)

                    case .toolCall(let call):
                        // Results are keyed by call ID. Reject ambiguous batches before any tool runs.
                        guard toolCallIDs.insert(call.id).inserted else {
                            throw ModelError.malformedToolCall("同一次响应包含重复的工具调用 ID")
                        }
                        toolCalls.append(call)
                        setStage(.streaming)
                        journal.toolStarted(call)

                    case .discardedToolCall(let name):
                        discardedToolNames.append(name.isEmpty ? "tool" : name)

                    case .done(let reason):
                        stopReason = reason
                        receivedStopReason = true

                    case .usage(let input, let output):
                        continuation.yield(.usage(inputTokens: input, outputTokens: output))
                    }
                }
                emit(renderer.render(""))
                streamEnded = ProcessInfo.processInfo.systemUptime
                guard receivedStopReason else {
                    await discardPreparedHostContext(preparedHostContext)
                    if Task.isCancelled {
                        let error = AIAgentError.cancelled
                        Logger.info("LLMExecutor", "streamCancelled: iteration=\(state.iteration)")
                        finishWithError(error, messages: state.currentMessages)
                        return
                    }
                    state.forceFullHostStateNextRequest = true
                    let error = ModelError.providerError(
                        "Provider stream ended without a stop reason."
                    )
                    Logger.error(
                        "LLMExecutor",
                        "streamProtocolError: iteration=\(state.iteration), missing stop reason"
                    )
                    AppAgentDebugLog.shared.record(
                        .failure,
                        message: "模型响应流结束但缺少终止原因",
                        sessionId: session.id,
                        requestId: requestID,
                        provider: state.model.providerName,
                        apiProtocol: state.provider.apiProtocol.rawValue,
                        modelId: state.modelId,
                        iteration: state.iteration,
                        reason: "stream_protocol",
                        durationMs: Int(Date().timeIntervalSince(streamStart) * 1000)
                    )
                    finishWithError(error, messages: state.currentMessages)
                    return
                }
                Logger.info("LLMExecutor", "streamConsumed: textLength=\(assistantText.count), toolCalls=\(toolCalls.count)[\(toolCalls.map(\.name).joined(separator: ", "))], stopReason=\(stopReason)")
                // 协议异常由下方对应分支记 failure，不能先记成成功。
                if stopReason != .unknown && !(stopReason == .toolUse && toolCalls.isEmpty) {
                    AppAgentDebugLog.shared.record(
                        .success,
                        message: "模型返回完成（文本 \(assistantText.count) 字，工具调用 \(toolCalls.count) 次，stop=\(stopReason)）",
                        sessionId: session.id,
                        requestId: requestID,
                        provider: state.model.providerName,
                        apiProtocol: state.provider.apiProtocol.rawValue,
                        modelId: state.modelId,
                        iteration: state.iteration,
                        durationMs: Int(Date().timeIntervalSince(streamStart) * 1000)
                    )
                }
                state.retryCount = 0
            } catch where Task.isCancelled || ErrorClassifier.isCancellation(error) {
                await discardPreparedHostContext(preparedHostContext)
                let error = AIAgentError.cancelled
                Logger.info("LLMExecutor", "streamCancelled: iteration=\(state.iteration)")
                finishWithError(error, messages: state.currentMessages)
                return
            } catch {
                await discardPreparedHostContext(preparedHostContext)
                state.forceFullHostStateNextRequest = true
                let error: Error = ModelNetworkError(
                    error, baseURL: state.provider.baseURL,
                    secrets: [state.provider.apiKey] + Array(state.provider.customHeaders.values)
                ) ?? error
                let classified = ErrorClassifier.classify(error)
                let snapshot = activity.state.wrappedValue
                let connecting = snapshot.waitingForConnection
                var firstContentStalled = false
                var diagnostic = classified.message
                var stallReason: String?
                if case ModelError.streamStalled(let idle) = error {
                    firstContentStalled = snapshot.networkStarted && snapshot.firstContentAt == nil
                    let details = snapshot.stallDetails(idle: idle)
                    let limit = session.executionPolicy.streamIdleTimeout
                    diagnostic += " phase=\(details.phase) idlePolicy=\(limit)s deadline=\(snapshot.deadlineInterval(idleLimit: limit))s \(snapshot.diagnostic)"
                    stallReason = details.reason
                } else if connecting {
                    diagnostic += " phase=connecting"
                }

                let retryLimit = retryPolicy.limit(for: classified, waitingForConnection: connecting,
                                                   firstContentStalled: firstContentStalled)

                // 同一次超时只记一次失败，保留请求标识、超时阶段及流进度。
                Logger.error("LLMExecutor", "streamError: request=\(requestID), iteration=\(state.iteration), reason=\(classified.reason), retryable=\(classified.retryable), retryCount=\(state.retryCount)/\(retryLimit), error=\(diagnostic)")
                AppAgentDebugLog.shared.record(
                    .failure,
                    message: diagnostic,
                    sessionId: session.id,
                    requestId: requestID,
                    provider: state.model.providerName,
                    apiProtocol: state.provider.apiProtocol.rawValue,
                    modelId: state.modelId,
                    iteration: state.iteration,
                    reason: classified.reason.rawValue,
                    statusCode: classified.statusCode,
                    durationMs: Int(Date().timeIntervalSince(streamStart) * 1000)
                )

                // Retry the model request only. Tool effects and original images stay in history.
                if ModelImageSupport.recordRejection(classified, model: state.model, messages: messagesForProvider) {
                    if state.model.isSettingsModel {
                        await agent.modelProbes.rejectImages(for: state.model)
                    }
                    if state.iteration < maxIterations, assistantText.isEmpty, toolCalls.isEmpty {
                        journal.attemptDiscarded()
                        journal.notice("当前模型拒绝图片输入，原图已保留。")
                        continue
                    }
                }

                // 上下文超长：原样重发必然再失败。压缩一次再试；本轮已经压过还超，就不再重试。
                if classified.shouldCompress {
                    if !state.didReactiveCompaction,
                       await self.compactProviderMessages(state: &state, session: session, reason: "模型报上下文超长") {
                        state.didReactiveCompaction = true
                        journal.attemptDiscarded()
                        journal.notice("对话超出模型长度上限，已自动压缩较早的内容后重试")
                        continue
                    }
                } else if classified.retryable && state.retryCount < retryLimit
                            && (!classified.isTransportFailure || state.iteration < maxIterations) {
                    if assistantText.isEmpty && toolCalls.isEmpty && discardedToolNames.isEmpty {
                        emptyRetries += 1
                    }
                    state.retryCount += 1
                    let delay = classified.retryDelay ?? retryPolicy.delay(for: state.retryCount - 1)
                    Logger.info("LLMExecutor", "retrying in \(String(format: "%.1f", delay))s (attempt \(state.retryCount)/\(retryLimit))")
                    AppAgentDebugLog.shared.record(
                        .retry,
                        message: String(format: "%.1fs 后重试（%d/%d）", delay, state.retryCount, retryLimit),
                        sessionId: session.id,
                        requestId: requestID,
                        provider: state.model.providerName,
                        apiProtocol: state.provider.apiProtocol.rawValue,
                        modelId: state.modelId,
                        iteration: state.iteration,
                        attempt: state.retryCount,
                        reason: classified.reason.rawValue
                    )
                    if classified.isTransportFailure {
                        retryingTransport = true
                        let reason = stallReason ?? (connecting ? "尚未连上模型服务" : "模型请求中断")
                        journal.notice("第 \(round) 轮 · \(reason)，重试 \(state.retryCount)/\(retryLimit)", transient: true)
                    }
                    uiState.advanceRequest(.backoff, requestID: requestID)
                    do {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } catch {
                        finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                        return
                    }
                    // 重试和换模型一样要丢掉这次尝试已经吐出来的正文，否则界面上两截会接起来
                    // （`assistantText` 是每轮迭代的局部变量，重来时从空开始，但 uiState 不会）。
                    // 流被看门狗判死后重试是最常见的入口，漏了这一句就是「半截 + 完整」两遍。
                    journal.attemptDiscarded()
                    continue
                }

                // 重试用尽后，明确支持回退的错误可以切换模型；如果流已经产出
                // 部分正文或工具调用，即使是 5xx 中断也应切换，避免把半截响应
                // 作为最终结果暴露给用户。
                let hasPartialOutput = !assistantText.isEmpty || !toolCalls.isEmpty
                if classified.shouldFallback || (hasPartialOutput && !(error is ModelNetworkError) && classified.reason != .transport) {
                    guard state.iteration < maxIterations else {
                        finishWithError(
                            AIAgentError.maxIterationsReached(limit: maxIterations),
                            messages: state.currentMessages
                        )
                        return
                    }
                    // 顺序：先过预算守卫再清正文 —— 预算用完时这次尝试的正文还要留给终局 UI。
                    journal.attemptDiscarded()
                    switch await self.switchToNextModel(
                        reason: classified.reason.rawValue,
                        debugMessage: { from, to in "模型不可用，切换 \(from) → \(to)" },
                        state: &state,
                        context: switchContext
                    ) {
                    case .switched:
                        continue
                    case .cancelled:
                        await discardPreparedHostContext(preparedHostContext)
                        finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                        return
                    case .noCandidateLeft, .budgetExhausted:
                        break   // 落到下面「最终流错误」的收尾
                    }
                }

                // 最终流错误仍保留本次尝试已输出的正文，供终局 UI 接上错误详情。
                // 只在重试/回退都结束后写入；未执行的 toolCall 不能作为无结果的调用落库。
                if !assistantText.isEmpty {
                    var partial = AIAgentMessage(role: .assistant, content: [.text(assistantText)], turnID: turnID)
                    partial.providerTemplate = renderer.changed ? template : nil
                    state.currentMessages.append(partial)
                }
                finishWithError(error, messages: state.currentMessages)
                return
            }

            guard !Task.isCancelled else {
                await discardPreparedHostContext(preparedHostContext)
                finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                return
            }

            // 模型说「这一轮要调工具」却一个调用都没给：协议级异常（常见于 OpenAI 兼容端点的
            // `tool_calls` 流式格式和我们解析不上），**不能**当成「成功的回复」悄悄结束——
            // 界面上就是 loading 转一圈然后什么都没有，真机踩过。
            //
            // **带正文也算异常**：那点正文通常是「我来看看当前页面…」这类过场话（实测收到过一条
            // 光秃秃的 `...`）。当成答案收下就会写进消息历史，下一轮模型还会拿它当自己的上一句，
            // 并据此认为「这个问题我已经答过了」。
            if stopReason == .toolUse, toolCalls.isEmpty {
                await discardPreparedHostContext(preparedHostContext)
                state.forceFullHostStateNextRequest = true
                Logger.error(
                    "LLMExecutor",
                    "stopReason=toolUse 但没有解析到任何工具调用；model=\(state.modelId)@\(state.provider.apiProtocol.rawValue), textLength=\(assistantText.count)"
                )
                AppAgentDebugLog.shared.record(
                    .failure,
                    message: "模型返回 stop=tool_use 但没有任何工具调用（可能是该端点的 tool_calls 流式格式没被解析）",
                    sessionId: session.id,
                    requestId: requestID,
                    provider: state.model.providerName,
                    apiProtocol: state.provider.apiProtocol.rawValue,
                    modelId: state.modelId,
                    iteration: state.iteration,
                    reason: "toolUseWithoutCalls",
                    durationMs: Int(Date().timeIntervalSince(streamStart) * 1000)
                )
                // 同一个端点再请求一次还是同样的格式，重试没意义；直接按 modelPolicy 换下一个
                // 还没试过的模型/协议重跑这一轮（Anthropic 协议的 `tool_use` 块和 chat/completions
                // 的 `tool_calls` 分片是两套解析，换过去往往就通了）。
                guard state.iteration < maxIterations else {
                    finishWithError(
                        AIAgentError.maxIterationsReached(limit: maxIterations),
                        messages: state.currentMessages
                    )
                    return
                }
                switch await self.switchToNextModel(
                    reason: "toolUseWithoutCalls",
                    debugMessage: { from, to in "工具调用没解析到，切换 \(from) → \(to)" },
                    state: &state,
                    context: switchContext
                ) {
                case .switched:
                    journal.attemptDiscarded()
                    continue
                case .cancelled:
                    await discardPreparedHostContext(preparedHostContext)
                    finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                    return
                case .noCandidateLeft, .budgetExhausted:
                    let detail = assistantText.isEmpty
                        ? "（也没有正文）"
                        : "（只给了 \(assistantText.count) 字过场文本）"
                    finishWithError(
                        ModelError.providerError("模型声明要调用工具，但没有返回任何调用\(detail)。"),
                        messages: state.currentMessages
                    )
                    return
                }
            }

            if stopReason == .unknown {
                await discardPreparedHostContext(preparedHostContext)
                state.forceFullHostStateNextRequest = true
                let error = ModelError.providerError(
                    "Provider returned an unknown stop reason."
                )
                Logger.error(
                    "LLMExecutor",
                    "streamProtocolError: iteration=\(state.iteration), unknown stop reason"
                )
                AppAgentDebugLog.shared.record(
                    .failure,
                    message: "模型返回未知终止原因，详见同 request 的原始响应日志",
                    sessionId: session.id,
                    requestId: requestID,
                    provider: state.model.providerName,
                    apiProtocol: state.provider.apiProtocol.rawValue,
                    modelId: state.modelId,
                    iteration: state.iteration,
                    reason: "stream_protocol",
                    durationMs: Int(Date().timeIntervalSince(streamStart) * 1000)
                )
                finishWithError(error, messages: state.currentMessages)
                return
            }

            // The model has produced a complete, protocol-valid response. Only now
            // record what host state the model has seen. Tool execution may still fail,
            // but the provider did receive this host context successfully.
            let committedHostContext = await commitPreparedHostContext(preparedHostContext)

            // Ordinary facts succeeded independently of the host source's lease.
            // Preserve the prepared/compacted provider view, not the full history.
            state.providerMessages = messagesForProvider
            state.messageContextSnapshot = contextSnapshot
            let acceptedObservations = observations.filter { message in
                committedHostContext || !message.isHostContext
            }
            if !committedHostContext {
                state.providerMessages.removeAll { message in
                    observations.contains { observation in
                        observation.isHostContext && observation.id == message.id
                    }
                }
                state.forceFullHostStateNextRequest = true
            }
            Self.insertObservations(acceptedObservations, into: &state.currentMessages)

            // Commit before any tool/continuation await. A consumed host event must
            // survive cancellation, and a late commit can only add to its own turn.
            journal.commitMessages(state.currentMessages)
            guard self.isActiveRun(runID), !Task.isCancelled else {
                finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                return
            }

            // 6. Build assistant message
            var assistantParts: [AIAgentMessage.Content] = []
            if !assistantText.isEmpty {
                assistantParts.append(.text(assistantText))
            }
            for call in toolCalls {
                assistantParts.append(.toolUse(call))
            }
            if !assistantParts.isEmpty {
                var assistantMessage = AIAgentMessage(
                    role: .assistant, content: assistantParts, turnID: turnID
                )
                assistantMessage.providerTemplate = renderer.changed ? template : nil
                assistantMessage.originatingModelRef = state.model.reference
                assistantMessage.originatingRequestID = requestID
                state.currentMessages.append(assistantMessage)
                state.providerMessages.append(assistantMessage.forModel)
            }
            if toolCalls.isEmpty {
                journal.commitMessages(state.currentMessages)
            }

            // 7. If tool_use, execute tools and loop.
            // 撞到单次输出上限（max_tokens）时，已经完整收到的工具调用照常执行；
            // 写到一半的那个调用 mapper 已经丢掉，模型看到结果后会自己重发。
            if stopReason == .toolUse || stopReason == .maxTokens, !toolCalls.isEmpty {
                state.continuedText = ""
                // 工具阶段：卡在这里要么是工具自己慢/挂住，要么是在等用户拍板。
                setStage(.tooling)
                // History retains the model's tokens. Only the execution copy gets the real values.
                var invalidReferences = Set<String>()
                for index in toolCalls.indices {
                    let call = toolCalls[index]
                    guard call.arguments.values.contains(where: ToolValueRenderer.containsReference) else {
                        continue
                    }
                    var resolver = ToolValueRenderer(localValues)
                    let arguments = call.arguments.mapValues { value in
                        resolver.argument(value)
                    }
                    if resolver.invalid {
                        invalidReferences.insert(call.id)
                    } else {
                        toolCalls[index] = .init(id: call.id, name: call.name, arguments: arguments)
                    }
                }
                let batchStart = ProcessInfo.processInfo.systemUptime
                // Each step must be a single intact call, with no partial answer or discarded work.
                let intact = isPlainRequest && stopReason == .toolUse
                    && assistantText.isEmpty && discardedToolNames.isEmpty
                let eligible = intact && toolCalls.count == 1
                // Loading the exact tool group once is setup, never evidence of business success.
                let actionGroup = toolCalls.first.flatMap { call in
                    session.tool(named: call.name)?.deferredGroup
                }
                let afterLoad = loadedGroup != nil && loadedGroup == actionGroup
                let step = state.iteration - emptyRetries - (afterLoad ? 1 : 0)
                let format = toolCalls.first?.arguments[Tool.replyKey]
                let wantsReply = format != nil || toolCalls.first?.arguments[Tool.completionKey] == .bool(true)
                let afterInspection = eligible && format == nil && wantsReply
                    && inspection.allows(toolCalls[0], session: session, previousSteps: state.iteration - emptyRetries - 1)
                let direct = eligible && (step == 1 || afterInspection) && wantsReply
                    && toolCalls.first.flatMap { call in
                        session.tool(named: call.name)?.directCompletion
                    } != nil
                let (toolResultParts, terminalError, output, allSucceeded) = await Tool.$directCompletionRequested.withValue(direct) {
                    await ToolLocalValues.$current.withValue(localValues) {
                        await WebSearchTool.$runModel.withValue(state.model) {
                            await executeToolsConcurrently(
                                calls: toolCalls,
                                invalidReferences: invalidReferences,
                                session: session,
                                loopDetector: &state.loopDetector,
                                journal: journal
                            )
                        }
                    }
                }

                toolBatchMs = Int((ProcessInfo.processInfo.systemUptime - batchStart) * 1000)

                // Add tool results as a user message. Wire 上必须是 user 角色，但它们是
                // 这一轮内部的过程，不是用户又说了话——所以打上同一个 turnID。
                let toolResultMessage = AIAgentMessage(
                    role: .user, content: toolResultParts, turnID: turnID
                )
                state.currentMessages.append(toolResultMessage)

                if let terminalError {
                    finishWithError(terminalError, messages: state.currentMessages)
                    return
                }

                guard !Task.isCancelled else {
                    finishWithError(AIAgentError.cancelled, messages: state.currentMessages)
                    return
                }
                if intact && allSucceeded {
                    inspection.record(toolCalls, session: session)
                }
                let previous = preparation
                preparation = nil
                var completion: Tool.Completion?
                if eligible, let output, let call = toolCalls.first, let tool = session.tool(named: call.name) {
                    let arguments = Self.executableArguments(call.arguments)
                    let flag = call.arguments[Tool.completionKey]
                    if step == 1, loadedGroup == nil, tool is LoadToolsTool, flag == nil, format == nil,
                       case .text = output {
                        loadedGroup = LoadToolsTool.requestedGroup(in: arguments)
                    } else if wantsReply {
                        if step == 1 || afterInspection {
                            completion = tool.directCompletion?(arguments, output)
                        } else if step == 2, let previous, previous.origin == tool.origin {
                            completion = tool.completionAfterResult?(previous, arguments, output)
                        }
                    } else if step == 1, flag == nil || flag == .bool(false),
                              case .json(let receipt) = output {
                        preparation = Tool.PreviousResult(origin: tool.origin, localName: tool.localName,
                                                          arguments: arguments, receipt: receipt)
                    }
                }
                if let reply = completion?.reply(format: format),
                   !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, self.isActiveRun(runID) {
                    state.currentMessages.append(AIAgentMessage(role: .assistant, content: [.text(reply)], turnID: turnID))
                    journal.contentDelta(reply)
                    journal.answered(AIAgentFinish(text: reply, updatedMessages: state.currentMessages))
                    return
                }
                let loadsSkill = toolCalls.contains {
                    $0.name == "skill" && $0.arguments["op"] == .string("load")
                }
                let providerResult = loadsSkill
                    ? SimpleContextCompressor.reusingSkillLoads(toolResultMessage, in: state.providerMessages)
                    : toolResultMessage
                state.providerMessages.append(providerResult)
                var read: String?
                if toolCalls.count == 1, let call = toolCalls.first,
                   session.tool(named: call.name)?.safetyLevel(for: Self.executableArguments(call.arguments)) == .safe,
                   case .toolResult(let result)? = toolResultParts.first, result.images.isEmpty, result.file == nil,
                   result.truncated != true {
                    read = result.content
                }
                if state.loopDetector.repeatedRead(name: toolCalls.first?.name, text: read) {
                    state.providerMessages.append(.agentNote(
                        "Repeated reads returned the same result. Use the evidence or change how you check the remaining gap.",
                        turnID: turnID
                    ))
                }
                // Only persist tool calls together with their adjacent results.
                journal.commitMessages(state.currentMessages)
                continue
            }

            // 8. 撞到单次输出上限、又没有可执行的工具调用：保留已输出的部分，让模型接着写。
            // 做法参照 Claude Code：插一句不展示的指令「直接接着写、别道歉别复述」，
            // 每轮最多续 `maxOutputContinuations` 次，超过就带着已有内容收尾。
            if stopReason == .maxTokens {
                // 实测（2026-11）：GLM-5.3 / MiniMax-M3 续写时 300 tokens 全花在思考上、正文为空。
                // 再续多半一样，连续两次「既没正文也没被截断的调用」就停。被截断的调用不算空：模型要拆小重发。
                let producedNothing = assistantText.isEmpty && discardedToolNames.isEmpty
                state.emptyOutputLimitHits = producedNothing ? state.emptyOutputLimitHits + 1 : 0
                if state.outputContinuations < Self.maxOutputContinuations,
                   state.emptyOutputLimitHits < 2,
                   state.iteration < maxIterations {
                    state.outputContinuations += 1
                    state.continuedText = AIAgentMessage.joiningContinuation(state.continuedText, assistantText)
                    let note = AIAgentMessage.agentNote(
                        Self.outputLimitResumeNote(discardedTools: discardedToolNames),
                        turnID: turnID
                    )
                    state.currentMessages.append(note)
                    state.providerMessages.append(note)
                    journal.commitMessages(state.currentMessages)
                    Logger.info("LLMExecutor", "maxTokens: auto-continue \(state.outputContinuations)/\(Self.maxOutputContinuations), partialTextLength=\(assistantText.count)")
                    AppAgentDebugLog.shared.record(
                        .retry,
                        message: "回复达到单次输出上限，自动续写（\(state.outputContinuations)/\(Self.maxOutputContinuations)）",
                        sessionId: session.id,
                        requestId: requestID,
                        provider: state.model.providerName,
                        apiProtocol: state.provider.apiProtocol.rawValue,
                        modelId: state.modelId,
                        iteration: state.iteration,
                        attempt: state.outputContinuations,
                        reason: "max_tokens"
                    )
                    journal.notice("回复达到单次输出上限，正在接着输出…")
                    continue
                }
                Logger.warning("LLMExecutor", "maxTokens: stop continuing (continuations=\(state.outputContinuations), emptyHits=\(state.emptyOutputLimitHits))")
                journal.notice(state.emptyOutputLimitHits >= 2
                    ? "模型的思考过程连续占满了单次输出上限，已停止续写；可以调高单次输出上限后重试"
                    : "回复多次达到单次输出上限，已停止续写，下面是目前的内容")
            }

            // 9. Done — emit result
            let finalText = AIAgentMessage.joiningContinuation(state.continuedText, assistantText)
            let result = AIAgentFinish(text: finalText, updatedMessages: state.currentMessages)
            Logger.info("LLMExecutor", "completed: iteration=\(state.iteration), textLength=\(finalText.count), totalMessages=\(state.currentMessages.count)")

            // Update session state + 终局（三层门控、去重与事件都在 TurnJournal 里）
            journal.answered(result)
            return
        }

        // Exceeded max iterations
        Logger.warning("LLMExecutor", "maxIterationsReached: limit=\(maxIterations)")
        finishWithError(AIAgentError.maxIterationsReached(limit: maxIterations), messages: state.currentMessages)
    }

    /// Count only complete batches. Any gap (failed/skipped call, partial response,
    /// prior write or unrelated work) prevents completion for the rest of this turn.
    private struct InspectionSequence {
        private var steps = 0
        private var hasRead = false

        mutating func record(_ calls: [AIAgentMessage.ToolCall], session: AISession) {
            for call in calls {
                let arguments = LLMExecutor.executableArguments(call.arguments)
                guard call.arguments[Tool.completionKey] == nil || call.arguments[Tool.completionKey] == .bool(false),
                      call.arguments[Tool.replyKey] == nil,
                      let tool = session.tool(named: call.name),
                      tool.safetyLevel(for: arguments) == .safe else {
                    return
                }
                switch tool.inspectionRole(for: arguments) {
                case .setup:
                    continue
                case .read:
                    hasRead = true
                case .none, .finalAction:
                    return
                }
            }
            steps += 1
        }

        func allows(_ call: AIAgentMessage.ToolCall, session: AISession, previousSteps: Int) -> Bool {
            guard hasRead, steps == previousSteps, let tool = session.tool(named: call.name) else {
                return false
            }
            let arguments = LLMExecutor.executableArguments(call.arguments)
            return tool.inspectionRole(for: arguments) == .finalAction
        }
    }

    // MARK: - Parallel Tool Execution

    static func executionBatches<Element>(_ calls: [Element], canOverlap: (Element) -> Bool) -> [[Element]] {
        var batches: [[Element]] = []
        var reading = false
        for call in calls {
            let read = canOverlap(call)
            if reading && read {
                batches[batches.count - 1].append(call)
            } else {
                batches.append([call])
            }
            reading = read
        }
        return batches
    }

    /// Execute tool calls concurrently via TaskGroup.
    ///
    /// Phase 1: Sequential loop detection (ToolLoopDetector is a value type)
    /// Phase 2: Parallel execution via TaskGroup (each tool handles its own safety check + timeout)
    /// Phase 3: Reconstruct results in original call order
    private func executeToolsConcurrently(
        calls: [AIAgentMessage.ToolCall],
        invalidReferences: Set<String>,
        session: AISession,
        loopDetector: inout ToolLoopDetector,
        journal: TurnJournal
    ) async -> (results: [AIAgentMessage.Content], terminalError: Error?, singleOutput: Tool.Output?, allSucceeded: Bool) {

        // Phase 1: Sequential loop detection
        var preResults: [String: (content: AIAgentMessage.Content, event: AIAgentEvent?)] = [:]
        var executableCalls: [AIAgentMessage.ToolCall] = []

        for call in calls {
            if invalidReferences.contains(call.id) {
                let message = "Local value reference unavailable or too large. Read the field again in this turn."
                let receipt = AIAgentMessage.ToolCallResult(toolCallId: call.id, content: message, isError: true)
                preResults[call.id] = (.toolResult(receipt), .toolCallCompleted(toolCallId: call.id, result: .error(message)))
                continue
            }
            // 循环检测按「工具名 + 参数」做签名，所以必须用剥掉 `_why` 的那份：
            // 否则模型每次换一句理由就是新签名，精确重复检测直接失效。
            let loopResult = loopDetector.record(name: call.name,
                                                arguments: Self.executableArguments(call.arguments))
            switch loopResult {
            case .critical(let message):
                Logger.error("LLMExecutor", "toolLoopCritical: \(message)")
                let error = AIAgentError.toolLoopDetected(call.name)
                // The committed history must answer every call of this batch, or each later request is rejected.
                let results = calls.map { pending -> AIAgentMessage.Content in
                    if let pre = preResults[pending.id] {
                        if let event = pre.event {
                            recordToolEvent(event, journal: journal)
                        }
                        return pre.content
                    }
                    journal.toolFailed(id: pending.id, name: pending.name, error: error)
                    return .toolResult(AIAgentMessage.ToolCallResult(
                        toolCallId: pending.id,
                        content: "Error: Not executed. \(error.localizedDescription); the run was stopped.",
                        isError: true
                    ))
                }
                return (results: results, terminalError: error, singleOutput: nil, allSucceeded: false)
            case .warning(let message):
                Logger.warning("LLMExecutor", "toolLoopWarning: \(message)")
                let output = Tool.Output.text(message)
                preResults[call.id] = (.toolResult(AIAgentMessage.ToolCallResult(
                    toolCallId: call.id,
                    content: output.stringValue
                )), .toolCallCompleted(toolCallId: call.id, result: output))
            case .ok:
                executableCalls.append(call)
            }
        }

        // Phase 2: read-only calls run concurrently; anything that mutates runs one at
        // a time. Two parallel writes to the same view or file have no mutual exclusion,
        // so the speedup is not worth the interleaving. (Codex draws the same line via
        // the MCP `readOnlyHint`.)
        var executionResults: [String: (content: AIAgentMessage.Content, event: AIAgentEvent?)] = [:]

        if !executableCalls.isEmpty {
            let toolTimeout = session.executionPolicy.toolTimeoutNanoseconds
            // Freeze the original owner for the whole batch, including calls not yet started.
            let uiCalls = Set(executableCalls.filter { Self.usesUI($0, session: session) }.map(\.id))
            let binding = uiCalls.isEmpty ? nil : await SessionUIOperationBinding.capture(session)
            // A read after a mutation must observe its result. Only group adjacent safe, non-UI calls.
            let batches = Self.executionBatches(executableCalls) { call in
                let arguments = Self.executableArguments(call.arguments)
                let tool = session.tool(named: call.name)
                return !uiCalls.contains(call.id) && tool?.workspaceContentTool?.writesWorkspace(for: arguments) != true
                    && tool?.safetyLevel(for: arguments) == .safe
            }
            var priorUIFailed = false
            for batch in batches {
                if batch.count > 1 {
                    await withTaskGroup(of: (String, AIAgentMessage.Content, AIAgentEvent?).self) { group in
                        for call in batch {
                            group.addTask { [weak session] in
                                guard let session else {
                                    let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                                        toolCallId: call.id,
                                        content: "Error: Session released during tool execution",
                                        isError: true
                                    ))
                                    return (call.id, content, AIAgentEvent.toolCallFailed(
                                        toolCallId: call.id, name: call.name,
                                        error: AIAgentError.sessionReleased
                                    ))
                                }

                                return await Self.executeSingleTool(
                                    call: call,
                                    session: session,
                                    toolTimeout: toolTimeout
                                )
                            }
                        }

                        for await result in group {
                            executionResults[result.0] = (result.1, result.2)
                            if let event = result.2 {
                                recordToolEvent(event, journal: journal, content: result.1)
                            }
                        }
                    }
                    continue
                }
                guard let call = batch.first else {
                    continue
                }
                let usesUI = uiCalls.contains(call.id)
                let result = await Self.executeSingleTool(
                    call: call, session: session, toolTimeout: toolTimeout,
                    uiPlan: usesUI ? UIPlan(binding: binding, blocked: priorUIFailed) : nil
                )
                if usesUI, case .toolResult(let outcome) = result.1, outcome.isError {
                    priorUIFailed = true
                }
                executionResults[result.0] = (result.1, result.2)
                if let event = result.2 {
                    recordToolEvent(event, journal: journal, content: result.1)
                }
            }
        }

        // Phase 3: Reconstruct results in original call order
        var orderedResults: [AIAgentMessage.Content] = []
        var singleOutput: Tool.Output?
        var successfulCalls = 0

        for call in calls {
            if let pre = preResults[call.id] {
                if let event = pre.event {
                    recordToolEvent(event, journal: journal)
                }
                orderedResults.append(pre.content)
            } else if let exec = executionResults[call.id] {
                // 过程已在工具返回时记录，wire 结果仍按原始顺序排列。
                orderedResults.append(exec.content)
                let arguments = Self.executableArguments(call.arguments)
                if case .toolResult(let result) = exec.content, !result.isError,
                   case .toolCallCompleted(_, let output) = exec.event,
                   let tool = session.tool(named: call.name) {
                    successfulCalls += 1
                    if let replay = tool.chatActionArguments(for: arguments, result: output),
                       let actionContent = tool.chatAction(for: replay) {
                        journal.attachChatAction(ChatAction(toolName: call.name, arguments: replay,
                                                            content: actionContent))
                    }
                    if calls.count == 1 {
                        singleOutput = output
                    }
                }
            }
        }

        return (results: orderedResults, terminalError: nil, singleOutput: singleOutput, allSucceeded: successfulCalls == calls.count)
    }

    private func recordToolEvent(_ event: AIAgentEvent, journal: TurnJournal, content: AIAgentMessage.Content? = nil) {
        switch event {
        case .toolCallCompleted(let id, let result):
            var truncated: Bool?
            if case .toolResult(let receipt) = content {
                truncated = receipt.truncated
            }
            journal.toolCompleted(id: id, result: result, truncated: truncated)
        case .toolCallFailed(let id, let name, let error):
            journal.toolFailed(id: id, name: name, error: error)
        default:
            break
        }
    }

    /// Execute a single tool call with safety check and timeout.
    ///
    /// This is a static method to safely capture in TaskGroup child tasks.
    /// 同一会话里第一次调用带 `usageGuide` 的工具时，不论成败都把手册附在结果后面：
    /// 第一次调错参数正是最需要手册的时候。
    private static func executeSingleTool(
        call: AIAgentMessage.ToolCall,
        session: AISession,
        toolTimeout: UInt64, uiPlan: UIPlan? = nil
    ) async -> (String, AIAgentMessage.Content, AIAgentEvent?) {
        let outcome = await runSingleTool(call: call, session: session, toolTimeout: toolTimeout, uiPlan: uiPlan)
        guard let tool = session.tool(named: call.name), case .toolResult(let result) = outcome.1 else {
            return outcome
        }
        var sections: [String] = []
        if let guide = tool.usageGuide, !guide.isEmpty, session.claimToolGuide(call.name) {
            sections.append(guide)
        }

        // Only declared operations can allocate a guide key. The namespace is part of the tool name.
        if let op = call.arguments["op"]?.stringValue, let section = tool.operationGuides[op],
           !section.isEmpty, session.claimToolGuide(call.name, operation: op) {
            sections.append(section)
        }
        guard !sections.isEmpty else {
            return outcome
        }
        let guide = sections.joined(separator: "\n\n")
        let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
            toolCallId: result.toolCallId,
            content: result.content + Self.toolGuideSuffix(name: call.name, guide: guide),
            sourceAttachmentID: result.sourceAttachmentID,
            sourceScreenshotID: result.sourceScreenshotID,
            images: result.images,
            file: result.file,
            isError: result.isError, truncated: result.truncated
        ))
        return (outcome.0, content, outcome.2)
    }

    // Reuse only the exact current guide still visible to the model. A restored session
    // may have different tools, updated instructions or a compacted history.
    static func restoreToolGuides(in messages: [AIAgentMessage], session: AISession) {
        var delivered = Set<AISession.DeliveredGuide>()
        var calls = [String: AIAgentMessage.ToolCall]()
        for message in messages {
            for part in message.content {
                if case .toolUse(let call) = part {
                    calls[call.id] = call
                    continue
                }
                guard case .toolResult(let result) = part,
                      let call = calls.removeValue(forKey: result.toolCallId),
                      let tool = session.tool(named: call.name) else {
                    continue
                }
                let guide = tool.usageGuide ?? ""
                let op = call.arguments["op"]?.stringValue
                let section = op.flatMap {
                    tool.operationGuides[$0]
                } ?? ""

                func matches(_ text: String) -> Bool {
                    !text.isEmpty && result.content.hasSuffix(toolGuideSuffix(name: call.name, guide: text))
                }

                let both = !guide.isEmpty && !section.isEmpty && matches(guide + "\n\n" + section)
                if both || matches(guide) {
                    delivered.insert(.init(name: call.name, operation: nil))
                }
                if let op, both || matches(section) {
                    delivered.insert(.init(name: call.name, operation: op))
                }
            }
        }
        session.deliveredToolGuides = delivered
    }

    static func toolGuideSuffix(name: String, guide: String) -> String {
        "\n\n--- \(name) usage guide (sent once per conversation; follow it for later calls) ---\n\(guide)"
    }

    /// A user tap uses the same permission, preflight and timeout path as the
    /// original call. It does not append model messages or open a new turn.
    static func performChatAction(_ action: ChatAction, session: AISession) async -> String? {
        let call = AIAgentMessage.ToolCall(id: UUID().uuidString, name: action.toolName,
                                           arguments: action.arguments)
        let binding = await SessionUIOperationBinding.capture(session)
        let offered = await session.executor.availableTools(session: session)
        let plan = usesUI(call, session: session) ? UIPlan(binding: binding, blocked: false) : nil
        guard let offeredTool = offered.first(where: {
            $0.name == action.toolName
        }),
              let installedTool = session.tool(named: action.toolName),
              installedTool.group == offeredTool.group,
              installedTool.enabled,
              installedTool.chatAction(for: action.arguments) != nil else {
            return "此入口已不可用"
        }
        let (_, content, _) = await runSingleTool(call: call, session: session,
                                                  toolTimeout: session.executionPolicy.toolTimeoutNanoseconds,
                                                  installedTool: installedTool, uiPlan: plan)
        if case .toolResult(let result) = content, result.isError {
            return result.content
        }
        return nil
    }

    private struct UIPlan: Sendable {
        let binding: SessionUIOperationBinding?
        let blocked: Bool
    }

    private static func usesUI(_ call: AIAgentMessage.ToolCall, session: AISession) -> Bool {
        guard let tool = session.tool(named: call.name) else { return false }
        let base = (tool as? HostTool)?.base ?? tool
        return (base as? any SessionUIBoundTool)?.usesSessionUI(arguments: executableArguments(call.arguments)) == true
    }

    private static func runSingleTool(
        call: AIAgentMessage.ToolCall,
        session: AISession,
        toolTimeout: UInt64,
        installedTool: (any ToolProtocol)? = nil, uiPlan: UIPlan?
    ) async -> (String, AIAgentMessage.Content, AIAgentEvent?) {
        let argsDescription = describeArgumentsForLog(call.arguments)
        Logger.info("LLMExecutor", "toolExec: name=\(call.name), id=\(call.id), args={\(argsDescription)}")

        do {
            await BackgroundActivity.current?.checkpoint()
            try Task.checkCancellation()
            if uiPlan?.blocked == true {
                throw ToolExecutionAccess.Rejection(reason: "An earlier UI step failed. Recheck the current page before continuing.")
            }
            guard let tool = installedTool ?? session.tool(named: call.name) else {
                Logger.warning("LLMExecutor", "toolNotFound: name=\(call.name), id=\(call.id)")
                let err = AIAgentError.toolNotFound(call.name)
                // 回给模型一份可用的工具清单，否则它只会反复猜名字空转。
                let available = session.installedTools.keys.sorted().joined(separator: ", ")
                let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                    toolCallId: call.id,
                    content: "Error: Tool '\(call.name)' not found. "
                        + "Available tools: \(available.isEmpty ? "(none)" : available). "
                        + "Do not retry this name — either call one of the listed tools or answer without tools.",
                    isError: true
                ))
                return (call.id, content, .toolCallFailed(toolCallId: call.id, name: call.name, error: err))
            }

            // The offered list is a snapshot; a tool may have been disabled while the model ran.
            try requireEnabled(tool)

            // Per-call safety level: a multi-op tool reports `list` and `delete` differently.
            let toolArguments = Self.executableArguments(call.arguments)
            let level = tool.safetyLevel(for: toolArguments)

            // Mutation boundary. Refused outright rather than prompted — an out-of-bounds
            // call should fail like a sandbox violation, not become a dialog.
            let mutationPolicy = session.executionPolicy.toolMutationPolicy
            if Self.isBlockedByMutationPolicy(mutationPolicy, level: level) {
                Logger.info("LLMExecutor", "toolBlockedByReadOnly: name=\(call.name), id=\(call.id), safetyLevel=\(level.rawValue)")
                let err = AIAgentError.toolExecutionDenied(call.name)
                let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                    toolCallId: call.id,
                    content: "Error: '\(call.name)' would change runtime state (safety level: \(level.rawValue)) "
                        + "but the agent is running read-only. Use an inspection-only operation instead.",
                    isError: true
                ))
                return (call.id, content, .toolCallFailed(toolCallId: call.id, name: call.name, error: err))
            }

            // `_why` 是元参数：模型用它说明为什么需要这次危险操作，卡片才能给出有意义的
            // 提示。它不属于工具的入参，执行前剥掉（循环检测那边也用同一份）。
            let justification = call.arguments["_why"]?.stringValue
            // 静态判定就能确定失败的调用，在弹授权卡之前拒掉。放在授权之前而不是执行之前是
            // 关键：否则用户会为一个不可能成功的操作点「允许」（真机实测一次 4.9 秒），
            // 而且会逐渐养成盲签的习惯。
            if let rejection = await tool.preflightRejection(for: toolArguments, session: session) {
                Logger.info("LLMExecutor",
                            "toolPreflightRejected: name=\(call.name), id=\(call.id), reason=\(rejection)")
                let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                    toolCallId: call.id, content: "Error: \(rejection)", isError: true
                ))
                let err = AIAgentError.toolExecutionFailed(toolName: call.name,
                                                           underlying: PreflightError(errorDescription: rejection))
                return (call.id, content, .toolCallFailed(toolCallId: call.id, name: call.name, error: err))
            }

            // Host policy is independent of remembered approvals and tool safety.
            // Pass every executable argument so multi-op tools retain their full meaning.
            try await ToolExecutionAccess.requireAllowed(tool, arguments: toolArguments, session: session)

            // Preflight and the gate can suspend. Disabled tools must not prompt.
            try requireEnabled(tool)

            var oneTimePermissionID: String?
            // Host permissions take precedence. Other sensitive operations use the same
            // approval store, keyed by operation and safety level.
            let permission = session.requiredPermission(for: tool, arguments: toolArguments)
                ?? ToolOperationPermission.required(
                    for: Self.approvalKey(tool: call.name, arguments: toolArguments), level: level
                )
            if let permission {
                let authorization = await session.permissionAuthorization(permission, tool: call.name, detail: justification)
                if case .oneTime = authorization { oneTimePermissionID = permission.id }
                if case .denied(let rejection) = authorization {
                    let err = AIAgentError.toolExecutionDenied(call.name)
                    let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                        toolCallId: call.id, content: "Error: \(rejection)", isError: true
                    ))
                    return (call.id, content, .toolCallFailed(toolCallId: call.id, name: call.name, error: err))
                }
                if Task.isCancelled {
                    Logger.info("LLMExecutor", "toolAbandonedAfterPermission: name=\(call.name), id=\(call.id)")
                    let err = AIAgentError.toolExecutionDenied(call.name)
                    let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                        toolCallId: call.id,
                        content: "Error: Run was cancelled while waiting for permission of '\(call.name)'",
                        isError: true
                    ))
                    return (call.id, content, .toolCallFailed(toolCallId: call.id, name: call.name, error: err))
                }
                try requireEnabled(tool)
            }

            // 授权通过后、执行前再验一次。等用户作答的工具（clarify、权限/选择卡片）
            // 不套超时：一直等到作答、跳过或会话被取消。
            let startTime = CFAbsoluteTimeGetCurrent()
            let invocation = uiPlan.map {
                ToolExecutionAccess.UIInvocation(
                    tool: tool, session: session, arguments: toolArguments, binding: $0.binding,
                    oneTimePermissionID: oneTimePermissionID
                )
            }
            defer { invocation?.active.wrappedValue = false }
            await BackgroundActivity.current?.checkpoint()
            try Task.checkCancellation()
            let result = try await ToolExecutionAccess.$uiInvocation.withValue(invocation) {
                if tool.waitsForUser {
                    try await ToolExecutionAccess.requireAllowed(tool, arguments: toolArguments, session: session)
                    try await BackgroundActivity.checkpoint()
                    try requireEnabled(tool)
                    return try await tool.execute(arguments: toolArguments, session: session)
                }
                return try await Self.executeToolWithTimeout(
                    tool, arguments: toolArguments, session: session, timeout: toolTimeout
                )
            }
            let duration = CFAbsoluteTimeGetCurrent() - startTime
            let budget = tool.outputMaxBytes ?? session.executionPolicy.toolOutputMaxBytes
            // 预算只管文本；图片走多模态通道，截断它只会得到一张坏图。
            let text = result.stringValue
            let payload = Self.clampToolOutput(text, maxBytes: budget, toolName: call.name)
            let attachments = result.images.compactMap { image -> AIAgentMessage.ImageAttachment? in
                guard image.sourceAttachmentID == nil, image.sourceScreenshotID == nil else {
                    return nil
                }
                return AIAgentMessage.ImageAttachment(data: image.data, mediaType: image.mediaType)
            }
            let resultPreview = payload.prefix(500)
            Logger.info("LLMExecutor", "toolResult: name=\(call.name), id=\(call.id), duration=\(String(format: "%.2f", duration))s, images=\(attachments.count), result=\"\(resultPreview)\(payload.count > 500 ? "...(\(payload.count) chars)" : "")\"")
            // 工具可以不抛异常而返回 .error；wire 和历史 UI 都依赖这个结构化标志。
            let isError: Bool
            if case .error = result { isError = true } else { isError = false }
            let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                toolCallId: call.id,
                content: payload,
                sourceAttachmentID: result.images.first?.sourceAttachmentID,
                sourceScreenshotID: result.images.first?.sourceScreenshotID,
                images: attachments,
                file: result.chatFile,
                isError: isError, truncated: budget > 0 && text.utf8.count > budget ? true : nil
            ))
            return (call.id, content, .toolCallCompleted(toolCallId: call.id, result: result))
        } catch {
            Logger.error("LLMExecutor", "toolError: name=\(call.name), id=\(call.id), error=\(error)")
            let content = AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                toolCallId: call.id,
                content: "Error: \(error.localizedDescription)",
                isError: true
            ))
            return (call.id, content, .toolCallFailed(toolCallId: call.id, name: call.name, error: error))
        }
    }

    /// 硬超时执行一个工具：到点按超时失败返回，不再等不合作的工具收尾
    /// （旧实现把超时塞进任务组，组退出时要等所有子任务，卡死的工具会让超时永远发不出来）。
    /// 超时时工具任务收到协作取消；迟到的结果直接丢弃，已发生的副作用不回滚——
    /// 工具实现必须正确响应取消（见 docs/ToolSafety.md）。
    private static func executeToolWithTimeout(
        _ tool: any ToolProtocol,
        arguments: [String: JSONValue],
        session: AISession,
        timeout: UInt64
    ) async throws -> Tool.Output {
        let race = ToolTimeoutRace()
        let clock = ToolTimeoutClock(limit: timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work = Task {
                    do {
                        // Recheck immediately before execution.
                        try await ToolExecutionAccess.requireAllowed(tool, arguments: arguments, session: session)
                        let output = try await ToolTimeoutClock.$current.withValue(clock) {
                            try await BackgroundActivity.checkpoint()
                            try requireEnabled(tool)
                            return try await tool.execute(arguments: arguments, session: session)
                        }
                        race.win {
                            continuation.resume(returning: output)
                        }
                    } catch {
                        race.win {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                let watchdog = Task {
                    do {
                        try await clock.waitForTimeout()
                    } catch {
                        // 整个 run 被取消：立刻收尾，不拖到超时点。
                        race.win {
                            continuation.resume(throwing: CancellationError())
                        }
                        return
                    }
                    race.win {
                        work.cancel()
                        continuation.resume(throwing: AIAgentError.toolExecutionTimedOut(toolName: tool.name))
                    }
                }
                race.arm([work, watchdog])
            }
        } onCancel: {
            race.cancelTasks()
        }
    }

    /// 工具执行与看门狗的双方竞速：只允许一方恢复 continuation（恢复两次会直接崩）。
    /// 赢的一方取消两个任务；外部取消先到时，arm 落座的任务也被立刻取消。
    private final class ToolTimeoutRace: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        private var cancelled = false
        private var tasks: [Task<Void, Never>] = []

        func arm(_ tasks: [Task<Void, Never>]) {
            lock.lock()
            let shouldCancel = claimed || cancelled
            if !shouldCancel {
                self.tasks = tasks
            }
            lock.unlock()
            if shouldCancel {
                for task in tasks {
                    task.cancel()
                }
            }
        }

        func cancelTasks() {
            lock.lock()
            cancelled = true
            let tasks = self.tasks
            lock.unlock()
            for task in tasks {
                task.cancel()
            }
        }

        func win(_ body: () -> Void) {
            lock.lock()
            if claimed {
                lock.unlock()
                return
            }
            claimed = true
            let tasks = self.tasks
            lock.unlock()
            for task in tasks {
                task.cancel()
            }
            body()
        }
    }

    private struct PreflightError: LocalizedError {
        let errorDescription: String?
    }

    private struct DisabledToolError: LocalizedError {
        let name: String

        var errorDescription: String? {
            "Tool '\(name)' is disabled. Do not retry it unless it is enabled again."
        }
    }

    private static func requireEnabled(_ tool: any ToolProtocol) throws {
        guard tool.enabled else {
            throw DisabledToolError(name: tool.name)
        }
    }

    /// 递给工具执行的参数：剥掉授权说明和任务完整性标记。
    /// 执行、循环检测、授权记忆键都必须用这一份，三处口径才一致。
    static func executableArguments(_ arguments: [String: JSONValue]) -> [String: JSONValue] {
        guard arguments["_why"] != nil || arguments[Tool.completionKey] != nil || arguments[Tool.replyKey] != nil else {
            return arguments
        }
        var stripped = arguments
        stripped.removeValue(forKey: "_why")
        stripped.removeValue(forKey: Tool.completionKey)
        stripped.removeValue(forKey: Tool.replyKey)
        return stripped
    }

    /// 会话级授权的记忆键：工具 + op 粒度。整个工具级会太粗（批了 `list` 就等于批了
    /// `delete`），单次调用级太细（同一个 op 每次都问）。
    static func approvalKey(tool: String, arguments: [String: JSONValue]) -> String {
        let op = arguments["op"]?.stringValue ?? arguments["action"]?.stringValue ?? "*"
        return "\(tool):\(op)"
    }

    /// Whether the mutation boundary refuses this call. Split out so the rule is
    /// testable without standing up a session and a provider.
    static func isBlockedByMutationPolicy(_ policy: Tool.MutationPolicy,
                                         level: Tool.SafetyLevel) -> Bool {
        policy == .readOnly && level > .safe
    }

    /// Keep one tool result from eating the context window.
    ///
    /// Cuts on a UTF-8 byte budget (that is what the wire and the tokenizer care
    /// about), snaps back to the last line boundary so the model never sees half a
    /// record, and appends how much was dropped plus what to do about it. The hint
    /// matters: without it the model retries the same broad call.
    ///
    /// 边界都在**字节**上找，不要混用字符距离：CJK 一个字符 3 字节，拿字符数去比
    /// `maxBytes / 2` 的话行边界回退几乎永不触发；直接按字节前缀解码还会在多字节字符
    /// 中间切出一个 U+FFFD 替换符。
    static func clampToolOutput(_ text: String, maxBytes: Int, toolName: String) -> String {
        guard maxBytes > 0 else { return text }
        let data = Data(text.utf8)
        guard data.count > maxBytes else { return text }

        // 先在字节上找切点：优先切到后半段里最后一个换行，否则退到不劈开字符的边界。
        var cut = maxBytes
        let head = data.prefix(maxBytes)
        if let newline = head.lastIndex(of: 0x0A), newline > maxBytes / 2 {
            cut = newline
        } else {
            // UTF-8 续字节是 10xxxxxx，往前退到一个字符起始字节。
            while cut > 0, data[cut] & 0xC0 == 0x80 { cut -= 1 }
        }

        let kept = String(decoding: data.prefix(cut), as: UTF8.self)
        let dropped = max(0, data.count - cut)
        Logger.info("LLMExecutor", "toolOutputTruncated: name=\(toolName), kept=\(cut)B, dropped=\(dropped)B, budget=\(maxBytes)B")
        return kept + "\n\n…[truncated: \(dropped) of \(data.count) bytes dropped to stay inside the "
            + "\(maxBytes)-byte tool output budget. Narrow the request — filter, paginate, "
            + "or target a specific path/section — instead of repeating this call.]"
    }

    private static func describeArgumentsForLog(_ arguments: [String: JSONValue]) -> String {
        arguments.keys.sorted().map { key in
            let value = arguments[key] ?? .null
            return "\(key)=\(describeValueForLog(value))"
        }.joined(separator: ", ")
    }

    private static func describeValueForLog(_ value: JSONValue) -> String {
        switch value {
        case .string(let string):
            return "<string:\(string.count) chars>"
        case .number:
            return "<number>"
        case .bool:
            return "<bool>"
        case .null:
            return "null"
        case .array(let values):
            return "<array:\(values.count) items>"
        case .object(let object):
            return "<object:\(object.count) keys>"
        }
    }

    // MARK: - Message Context Injection

    /// Wrap the last user text message with context entries for the provider.
    /// Only applies on the first iteration (not during tool-use loops).
    /// 丢掉「用户问了、但这一轮什么都没产出」的孤儿轮次：失败或被中断的提问。
    ///
    /// 这些消息必须留在 `session.messages` 里（界面要显示用户气泡 + 那条错误），但**不能再发给
    /// 模型**。实测一个 demo 会话里同一句「当前页面有哪些功能」堆了 4 条无人应答的 user 消息：
    /// ① wire 上出现连续多条 `user`（Anthropic 侧对角色交替严格）；② 模型自己在思考里写
    /// 「用户问了好几次」，被历史带跑；③ 白烧 token（52 条消息 ≈ 9.9k prompt tokens）。
    ///
    /// 判据只用 Core 打的 `turnID`，不靠位置猜：这一轮有 assistant 消息就留下。正在跑的那一轮
    /// （`keeping`）永远保留——它的 assistant 消息还没写进历史。消息没有编号时，无从判断，一律留下。
    ///
    /// 例外：**紧挨在当前轮之前**的那个孤儿轮，用户往往是在补充或纠正它。真机上「移除写着册的
    /// 按钮」被打断后用户补了一句「测试的测」（纠正语音识别），整轮丢掉后模型把它当成连通测试。
    /// 这一轮只留用户原话，后面补一条说明，user / assistant 依旧交替。
    static func strippingOrphanTurns(
        _ messages: [AIAgentMessage],
        keeping currentTurnID: Int?
    ) -> [AIAgentMessage] {
        var turnsWithAssistant: Set<Int> = []
        for message in messages where message.role == .assistant {
            if let turnID = message.turnID { turnsWithAssistant.insert(turnID) }
        }
        let carriedTurnID = precedingOrphanTurn(
            messages,
            currentTurnID: currentTurnID,
            turnsWithAssistant: turnsWithAssistant
        )
        var result: [AIAgentMessage] = []
        var carried: [AIAgentMessage] = []
        for message in messages {
            // Successful observations remain useful even when a later tool wait
            // was cancelled before the turn produced an assistant/result pair.
            if message.messageType == .context || message.isHostContext {
                result.append(message)
                continue
            }
            guard let turnID = message.turnID else {
                result.append(message)
                continue
            }
            if turnID == currentTurnID || turnsWithAssistant.contains(turnID) {
                if turnID == currentTurnID, !carried.isEmpty {
                    result.append(contentsOf: carried)
                    result.append(AIAgentMessage(
                        role: .assistant,
                        content: [.text("[This request was interrupted before any reply was produced. The user's next message may refine or correct it.]")],
                        turnID: carriedTurnID,
                        messageType: .assistant,
                        source: .agent,
                        displayPolicy: .hidden
                    ))
                    carried.removeAll()
                }
                result.append(message)
            } else if turnID == carriedTurnID, message.role == .user, message.source == .user {
                carried.append(message)
            }
        }
        return result
    }

    /// Providers reject a tool call without a result in the next message. History can still hold one when
    /// a run stops between the two, so the provider view answers it with an error instead.
    static func closingUnansweredToolCalls(_ messages: [AIAgentMessage]) -> [AIAgentMessage] {
        var result: [AIAgentMessage] = []
        var index = messages.startIndex
        while index < messages.endIndex {
            let message = messages[index]
            result.append(message)
            index += 1
            let calls = message.role == .assistant ? message.toolCalls : []
            guard !calls.isEmpty else {
                continue
            }
            var reply: AIAgentMessage?
            if index < messages.endIndex, messages[index].role == .user,
               messages[index].content.contains(where: { part in
                   Self.toolResultID(part) != nil
               }) {
                reply = messages[index]
                index += 1
            }
            let answered = Set(reply?.content.compactMap(Self.toolResultID) ?? [])
            let missing = calls.filter { call in
                !answered.contains(call.id)
            }.map { call in
                AIAgentMessage.Content.toolResult(AIAgentMessage.ToolCallResult(
                    toolCallId: call.id,
                    content: "Error: The run stopped before this tool call returned a result.",
                    isError: true
                ))
            }
            guard let reply else {
                result.append(AIAgentMessage(role: .user, content: missing, turnID: message.turnID))
                continue
            }
            guard !missing.isEmpty else {
                result.append(reply)
                continue
            }
            var content = reply.content
            let lastResult = content.lastIndex { part in
                Self.toolResultID(part) != nil
            }
            content.insert(contentsOf: missing, at: lastResult.map(content.index(after:)) ?? content.startIndex)
            result.append(SimpleContextCompressor.replacingContent(of: reply, with: content))
        }
        return result
    }

    private static func toolResultID(_ part: AIAgentMessage.Content) -> String? {
        guard case .toolResult(let result) = part else {
            return nil
        }
        return result.toolCallId
    }

    private static func precedingOrphanTurn(
        _ messages: [AIAgentMessage],
        currentTurnID: Int?,
        turnsWithAssistant: Set<Int>
    ) -> Int? {
        guard let currentTurnID,
              let firstCurrent = messages.firstIndex(where: { message in
                  message.turnID == currentTurnID
              }),
              firstCurrent > 0,
              let previous = messages[firstCurrent - 1].turnID,
              previous != currentTurnID,
              !turnsWithAssistant.contains(previous) else {
            return nil
        }
        return previous
    }

    static func resumedImageID(in messages: [AIAgentMessage], session: AISession, turnID: Int) -> String? {
        let requests = messages.reversed().lazy.filter(\.isGenuineUserInput)
        guard let current = requests.first, current.turnID == turnID, current.attachments.isEmpty,
              ["继续", "continue", "resume"].contains(current.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
              let previous = requests.dropFirst().first, let previousID = previous.turnID,
              let outcome = session.turnRecord(turnID: previousID)?.outcome else {
            return nil
        }
        switch outcome {
        case .cancelled, .interrupted, .failed:
            return previous.attachments.last { attachment in
                attachment.image != nil
            }?.id
        case .answered, .empty:
            return nil
        }
    }

    func prepareMessagesForProvider(
        _ rawMessages: [AIAgentMessage],
        session: AISession,
        turnID: Int,
        isFirstIteration: Bool
    ) async -> [AIAgentMessage] {
        let messages = Self.closingUnansweredToolCalls(Self.strippingOrphanTurns(rawMessages, keeping: turnID))
        if messages.count != rawMessages.count {
            Logger.debug(
                "LLMExecutor",
                "provider history: message count \(rawMessages.count) -> \(messages.count)"
            )
        }

        var projected = SimpleContextCompressor.compactingEarlierSkillLoads(
            messages, currentTurnID: turnID, deferReferences: session.executionPolicy.defersHistoricalSkillReferences
        )
        for index in projected.indices {
            if projected[index].providerTemplate != nil || projected[index].originatingModelRef != nil {
                projected[index] = projected[index].forModel
            } else if projected[index].resultReference != nil {
                projected[index] = projected[index].projectingResultReference(for: turnID)
            }
        }
        if session.executionPolicy.defersHistoricalScreenshots,
           let index = projected.lastIndex(where: {
               $0.turnID == turnID && $0.isGenuineUserInput
           }),
           let request = rawMessages.last(where: {
               $0.id == projected[index].id
           }),
           let capture = SessionScreenshots.explicitlySelected(
               in: request.text, before: turnID, history: SessionScreenshots(rawMessages)
           ),
           let tool = await availableTools(session: session).first(where: {
               $0 is SessionTool
           }),
           session.requiredPermission(for: tool, arguments: capture.readArguments) == nil {
            do {
                try await ToolExecutionAccess.requireAllowed(tool, arguments: capture.readArguments, session: session)
                if tool.enabled {
                    let image = capture.image
                    let attachment = AIAgentMessage.Attachment(
                        id: capture.id, kind: .image, name: "Historical screenshot",
                        mediaType: image.mediaType,
                        byteCount: image.base64.utf8.count / 4 * 3 - image.base64.suffix(2).filter {
                            $0 == "="
                        }.count,
                        image: image
                    )
                    let message = projected[index]
                    projected[index] = SimpleContextCompressor.replacingContent(
                        of: message, with: [
                            .text("[User selected historical screenshot \(capture.id), captured_at_unix=\(capture.date.timeIntervalSince1970).]"),
                            .attachment(attachment)
                        ] + message.content
                    )
                }
            } catch {
                // A denied read remains a reference and can never supply image bytes.
            }
        }
        return projected
    }

    /// Facts precede a new request; tool continuations retain call/result adjacency.
    private static func insertObservations(_ observations: [AIAgentMessage], into messages: inout [AIAgentMessage]) {
        let index: Int
        if let last = messages.last, last.isGenuineUserInput || last.isAppRequest {
            index = messages.count - 1
        } else {
            index = messages.count
        }
        messages.insert(contentsOf: observations, at: index)
    }

    func messageContextSnapshot(
        session: AISession, previous: MessageContextSnapshot?, screenContext: (any MessageContextProvider)? = nil
    ) async -> MessageContextSnapshot {
        var scopes: [String: [MessageContextEntry]] = [:]

        // Facts stay current; cache optimization must not freeze a changing value.
        scopes["runtime"] = await BuiltInMessageContext().messageContext()
        var agentEntries: [MessageContextEntry] = []
        for provider in session.context.defaultContext?.messageContextProviders ?? [] {
            agentEntries.append(contentsOf: await provider.messageContext())
        }
        scopes["agent"] = agentEntries
        var sessionEntries: [MessageContextEntry] = []
        for provider in session.context.messageContextProviders {
            sessionEntries.append(contentsOf: await provider.messageContext())
        }
        if let screenContext {
            sessionEntries.append(contentsOf: await screenContext.messageContext())
        }
        scopes["session"] = sessionEntries
        return MessageContextSnapshot(scopes: scopes)
    }
}
