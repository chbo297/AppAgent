//
//  AISession.swift
//  AppAgent
//

import Foundation

/// A single agent conversation session.
/// Pure context holder — stores conversation state, tools, and config.
/// Execution is delegated to the mounted `LLMExecutor`. iOS 15+ / macOS 12+.
/// Thread-safe via property wrappers.
public final class AISession: @unchecked Sendable {
    public struct ModelSelection: Sendable {
        public let model: ResolvedModel?
        public let generation: UInt64

        public var provider: (any ModelProvider)? {
            model?.provider
        }

        public var modelId: String? {
            model?.modelId
        }
    }

    public let id: String
    public let createdAt: Date
    let lifecycle = SessionLifecycleState()
    public let metadata: [String: String]?
    public let recoveryState: SessionSnapshot.RecoveryState

    public var isHistoryReadOnly: Bool {
        recoveryState.isReadOnly
    }

    // MARK: - Thread-Safe Properties (backed by property wrappers)

    @TrackedLocked
    public var title: String

    @TrackedLocked
    public private(set) var updatedAt: Date

    @TrackedLocked
    public private(set) var messages: [AIAgentMessage]

    /// Immutable configuration snapshot from the AIAgent at session creation time.
    /// Also carries a weak back-reference to the source AIAgent via `agentMask.agent`.
    public let agentMask: AIAgentMask?

    /// Effective execution policy for this session.
    ///
    /// Managed sessions receive a frozen policy from `agentMask`. Detached
    /// sessions created explicitly for tests or utility code use the SDK
    /// defaults.
    public var executionPolicy: AIAgentExecutionPolicy {
        var policy = agentMask?.executionPolicy ?? .default

        // 委派会话只在本次任务内存活，未在会话仓库注册。进度和终局都不写盘。
        if delegationDepth > 0 {
            policy.autoPersist = false
        }
        return policy
    }

    /// The model provider for this session. Resolved at creation time; can be re-pointed at
    /// runtime via `switchModel(...)`（切换只影响随后发起的 run）。
    public var provider: (any ModelProvider)? {
        currentModelSelection().provider
    }

    /// The model ID for this session (e.g., "Claude Opus 4.6").
    public var modelId: String? {
        currentModelSelection().modelId
    }

    /// Selection metadata for UI and diagnostics; a run obtains its revocable lease separately.
    var selectedModel: ResolvedModel? {
        currentModelSelection().model
    }

    /// Atomically read the provider/model pair used by one run.
    public func modelSelectionSnapshot() -> ModelSelection {
        currentModelSelection(forRun: true)
    }

    private func currentModelSelection(forRun: Bool = false) -> ModelSelection {
        $modelSelection.mutate { selection in
            // Also covers sessions being created/restored while clear enumerates the manager.
            let agent = agentMask?.agent
            if agent?.isEndpointConfigurationCleared == true,
               selection.model != nil {
                resetModelSelection(&selection)
            }
            guard forRun, let model = selection.model, let agent else {
                return selection
            }
            // Bind the revocation lease while holding the selection lock. Clear must
            // reset this selection before a later valid apply can publish a new lease.
            return ModelSelection(
                model: ResolvedModel(providerName: model.providerName, modelId: model.modelId,
                                     provider: agent.endpointProviderForRun(model.provider)),
                generation: selection.generation
            )
        }
    }

    @Locked
    private var modelSelection: ModelSelection

    @Locked
    public private(set) var installedTools: [String: any ToolProtocol]

    /// UI state intermediary — tools and LLMExecutor update this, UI layer observes via onChange.
    public let uiState: SessionUIState

    /// Runtime tool filtering policy for this session.
    /// Combined with agent-level policy (from mask) when resolving available tools.
    @Locked
    public var toolPolicy: ToolCentral.ToolPolicy?

    /// Session-scoped runtime inputs and reporting baseline, independent of history and UI.
    public let context: AISessionContext

    /// 当前这一轮「用户提问 → agent 答复」的编号。`addUserMessage` 时递增，
    /// agent 侧产生的消息（工具调用 / 工具结果）都打上同一个号，作为它们的归属。
    @Locked
    public private(set) var currentTurnID: Int = 0

    /// 每一轮的阶段与终局（按 turnID 索引），**随快照落盘**。见 `AIAgentTurnRecord`。
    ///
    /// UI 的 loading / 阶段指示条 / 终态（有回复 · 空 · 失败 · 已停止 · 上次中断）全读这里，
    /// 不再依赖进程内的 `uiState`——切会话、重建列表、重启 App 看到的都是同一份事实。
    @TrackedLocked
    public private(set) var turnRecords: [Int: AIAgentTurnRecord] = [:]

    /// 本会话里选了「在本会话中允许」的权限 id，**随快照落盘**。
    /// 「始终允许」不记在这里，见 `AppAgentPermissionStore`。
    @TrackedLocked
    public internal(set) var permissionGrants: Set<String> = []

    /// 对话面板展开时停的档位，**随快照落盘**。面板展开 / 收成小球是界面状态，见 `uiBinding`。
    @TrackedLocked
    public internal(set) var chatPanel: SessionChatPanel = .half

    /// 本会话的工作区数据，**随快照落盘**。后台会话也能改；界面只在它是当前会话时按它刷新。
    @TrackedLocked
    internal var displayedWorkspace = SessionWorkspace()

    /// Serializes the visible selection, the current tool run and publication into turn history.
    let workspaceLock = NSRecursiveLock()
    @TrackedLocked internal var selectedWorkspaceRunID: UUID?
    var workspaceStore = WorkspaceStore()
    var workspaceDraft: WorkspaceTransaction?
    var workspaceBindingGeneration = UUID()

    public var workspace: SessionWorkspace {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        guard let runID = AIAgentTurnRecord.executingRunID, let draft = workspaceDraft, draft.runID == runID else {
            return displayedWorkspace
        }

        return draft.staged ?? displayedWorkspace
    }

    /// 本会话和对话界面的绑定状态（连同写入方）。只在内存里，由 AppAgent 界面层写入，
    /// 不影响任何数据写入。公开读取见 `uiBinding`。
    @Locked
    var uiBindingRecord: SessionUIBindingRecord? = nil

    // Independent tools share a FIFO only while committing UI to this session.
    let uiSubmissions = ConcurrencyLimiter(limit: 1)

    /// 界面数据（面板档位、工作区）已有一次合并保存在排队。只在内存里，见 `AISession+Workspace`。
    @Locked
    var interfaceSavePending = false

    /// 按工具和操作记录随结果下发的说明。操作为空表示通用手册。
    /// 只在内存中保存，每轮按模型可见的回执恢复，压缩时清空。
    struct DeliveredGuide: Hashable {
        let name: String
        let operation: String?
    }

    @Locked
    var deliveredToolGuides: Set<DeliveredGuide> = []

    /// 原子地登记「这次要下发 name 的手册」；同一批并发调用里只有一个能拿到 true。
    func claimToolGuide(_ name: String, operation: String? = nil) -> Bool {
        $deliveredToolGuides.mutate { delivered in
            delivered.insert(DeliveredGuide(name: name, operation: operation)).inserted
        }
    }

    /// 由宿主预加载或经 `load_tools` 加载的按需工具组（内存）。
    @Locked
    private var loadedToolGroupsInMemory: Set<String> = []

    /// 从内存登记和历史中的成功回执恢复已加载组。
    func loadedToolGroups(groupOf: (String) -> String?) -> Set<String> {
        var groups = loadedToolGroupsInMemory
        var pending: [String: String] = [:]
        for message in messages {
            for part in message.content {
                switch part {
                case .toolUse(let call):
                    let group = call.name == LoadToolsTool.toolName
                        ? LoadToolsTool.requestedGroup(in: call.arguments)
                        : groupOf(call.name)
                    pending[call.id] = group
                case .toolResult(let result):
                    if let group = pending.removeValue(forKey: result.toolCallId), !result.isError {
                        groups.insert(group)
                    }
                default:
                    break
                }
            }
        }
        return groups
    }

    func markToolGroupsLoaded(_ groups: Set<String>) {
        $loadedToolGroupsInMemory.mutate {
            $0.formUnion(groups)
        }
    }

    /// Delegation depth (0 = top-level session, 1 = sub-session, ...).
    public let delegationDepth: Int

    /// 谁来呈现「等用户拍板」的请求。默认走进程级注册表（AppAgent 面板挂载时注册进去），
    /// 测试里可以换成一个假的 responder。
    @Locked
    public var decisionResponders: DecisionResponderCentral = .default

    /// Delegated requests retain their parent boundary and use the root's responders.
    /// Set before starting the child; an in-flight decision rejects reparenting.
    @Locked
    public var decisionParent: AISession? = nil

    /// Host-selected scene, frozen by the turn authorization (not model-controlled).
    @Locked
    public var inspectionSceneIdentifier: String? = nil

    /// A hard host opt-out, checked on both sides of every SDK authorization await.
    @Locked
    public var allowsAppAgentInspection: Bool = true

    /// The LLM execution engine mounted on this session.
    public private(set) var executor: LLMExecutor!

    /// 这个会话的宿主状态汇报器：每次请求模型前读宿主状态，只把模型还不知道的部分发出去。
    ///
    /// 同一个宿主来源可以装在多个会话上，但「模型已经看到了什么」只属于这个会话。
    public var hostStateReporter: HostStateReporter {
        context.hostStateReporter
    }

    // MARK: - Computed Properties

    var messageRevision: UInt64 {
        $messages.revision
    }

    var turnRecordRevision: UInt64 {
        $turnRecords.revision
    }

    /// Whether the executor is currently running.
    public var isRunning: Bool { executor.isRunning }

    // MARK: - Dirty Tracking

    /// Whether any persistable property has been modified since last `clearDirty()`.
    public var isDirty: Bool {
        _title.isDirty || _updatedAt.isDirty || _messages.isDirty || _turnRecords.isDirty
            || _permissionGrants.isDirty || _chatPanel.isDirty || _displayedWorkspace.isDirty || _selectedWorkspaceRunID.isDirty
    }

    /// Clear dirty flags after successful persistence.
    public func clearDirty() {
        _title.clearDirty()
        _updatedAt.clearDirty()
        _messages.clearDirty()
        _turnRecords.clearDirty()
        _permissionGrants.clearDirty()
        _chatPanel.clearDirty()
        _displayedWorkspace.clearDirty()
        _selectedWorkspaceRunID.clearDirty()
    }

    public init(id: String,
         title: String = "New Chat",
         agentMask: AIAgentMask? = nil,
         context: AISessionContext? = nil,
         installedTools: [String: any ToolProtocol] = [:],
         messages: [AIAgentMessage] = [],
         model: ResolvedModel? = nil,
         createdAt: Date = Date(),
         updatedAt: Date? = nil,
         turnRecords: [AIAgentTurnRecord] = [],
         delegationDepth: Int = 0,
         metadata: [String: String]? = nil,
         permissionGrants: Set<String> = [],
         chatPanel: SessionChatPanel = .half,
         workspace: SessionWorkspace = SessionWorkspace(), selectedWorkspaceRunID: UUID? = nil,
         workspaceStore: WorkspaceStore = .init(), recoveryState: SessionSnapshot.RecoveryState = .complete) {
        self.id = id
        self.createdAt = createdAt
        self.metadata = metadata
        self.recoveryState = recoveryState
        self._updatedAt = TrackedLocked(wrappedValue: updatedAt ?? createdAt, isEqual: ==)
        self._title = TrackedLocked(wrappedValue: title, isEqual: ==)
        self._messages = TrackedLocked(wrappedValue: messages)
        self.agentMask = agentMask
        self.context = context ?? AISessionContext(defaultContext: agentMask?.agent?.context)
        self._modelSelection = Locked(wrappedValue: ModelSelection(model: model, generation: 0))
        self._installedTools = Locked(wrappedValue: installedTools)
        // 从已有消息接着数，否则恢复出来的会话再来一条提问会复用第一轮的号，
        // agent 的来回就会被划到旧的一轮里去。
        self._currentTurnID = Locked(wrappedValue: max(messages.compactMap(\.turnID).max() ?? 0,
                                                       turnRecords.map(\.turnID).max() ?? 0))
        self.workspaceStore = recoveryState == .chatOnly ? WorkspaceStore() : workspaceStore
        var records: [Int: AIAgentTurnRecord] = [:]
        for var record in turnRecords {
            if recoveryState.isReadOnly {
                record.chatAction = nil
            }
            if let ref = record.workspaceReference {
                guard recoveryState != .chatOnly, let snapshot = workspaceStore.content(ref), snapshot.hasContent,
                      record.outcome == .answered, record.runID != nil,
                      SessionWorkspaceLimits.violation(in: snapshot) == nil else {
                    record.workspaceReference = nil
                    records[record.turnID] = record
                    continue
                }
            }
            records[record.turnID] = record
        }
        self._turnRecords = TrackedLocked(wrappedValue: records)
        self._permissionGrants = TrackedLocked(wrappedValue: permissionGrants, isEqual: ==)
        self._chatPanel = TrackedLocked(wrappedValue: chatPanel, isEqual: ==)
        let selectedRecord = selectedWorkspaceRunID.flatMap { runID in
            records.values.first { record in
                record.runID == runID
            }
        }
        var restoredWorkspace = recoveryState == .chatOnly ? SessionWorkspace() : workspace
        if let selectedRecord, !selectedRecord.isFinished {
            restoredWorkspace.isShown = false
        }
        self._displayedWorkspace = TrackedLocked(wrappedValue: restoredWorkspace, isEqual: ==)
        let restoredSelection = selectedRecord?.workspaceReference == nil ? nil : selectedWorkspaceRunID
        self._selectedWorkspaceRunID = TrackedLocked(wrappedValue: restoredSelection, isEqual: ==)
        self._toolPolicy = Locked(wrappedValue: nil)
        self._decisionResponders = Locked(wrappedValue: .default)
        self.uiState = SessionUIState()
        if let model {
            uiState.set(SessionUIState.activeModelKey, value: model.reference)
        }
        self.delegationDepth = delegationDepth
        // LLMExecutor is initialized below after all stored properties are set
        self.executor = LLMExecutor(session: self)
        if agentMask?.agent?.isEndpointConfigurationCleared == true {
            resetModelSelection()
        }
    }

    // MARK: - Host Context

    /// Override the agent context's default state source for this session and read once.
    @discardableResult
    public func installHostStateProvider(
        _ provider: any HostStateProvider
    ) async throws -> Bool {
        try await context.installHostStateProvider(provider)
    }

    /// Clear the session override and return to the shared agent context's source.
    public func removeHostStateProvider() async {
        await context.removeHostStateProvider()
    }

    // MARK: - Tool Management

    /// Refresh installedTools using diff — preserves existing instances, adds new ones, removes stale ones.
    public func reinstallTools(replacing names: Set<String> = []) async {
        guard let central = agentMask?.toolCentral else { return }

        var policies: [ToolCentral.ToolPolicy] = []
        if let agentPolicy = agentMask?.toolPolicy {
            policies.append(agentPolicy)
        }
        if let mask = agentMask {
            policies.append(.init(excludedNames: mask.profile.disabledBuiltInTools))
        }
        if let sessionPolicy = toolPolicy {
            policies.append(sessionPolicy)
        }

        let resolvedTools = await central.resolveTools(policies: policies)
        #if canImport(UIKit)
        let newTools = AppAgentWorkspaceTool.configuredTools(
            resolvedTools, for: agentMask?.agent, policies: policies
        )
        #else
        let newTools = resolvedTools
        #endif

        $installedTools.mutate { installed in
            var merged: [String: any ToolProtocol] = [:]
            for (name, newTool) in newTools {
                #if canImport(UIKit)
                // Workspace is immutable metadata, not a stateful per-session tool.
                if newTool is AppAgentWorkspaceTool {
                    merged[name] = newTool
                    continue
                }
                #endif
                if let existing = installed[name], !names.contains(name) {
                    merged[name] = existing
                } else {
                    merged[name] = newTool
                }
            }
            installed = merged
        }
    }

    // MARK: - Agent Interaction

    /// Send a message and get a stream of agent events.
    ///
    /// Concurrency admission is gated here — the single authoritative entry point for
    /// starting a run. If the parallel-run limit is reached, the run is rejected: the
    /// agent's delegate is notified via `didRejectRun` and an immediately-finished empty
    /// stream is returned (no `.error` event, so the rejection does not pollute history).
    public func sendMessage(
        _ text: String,
        attachments: [AIAgentMessage.Attachment] = [],
        skillName: String? = nil,
        resultReference: AIAgentResultReference? = nil
    ) -> AsyncStream<AIAgentEvent> {
        startRun(.user(text, attachments: attachments, skillName: skillName), resultReference: resultReference)
    }

    /// Available inside a tool executing this turn. The host must recheck object
    /// validity and permissions at execution, even when a reference is present.
    public var activeResultReference: AIAgentResultReference? {
        guard let scope = ResultReferenceScope.current, scope.session == ObjectIdentifier(self),
              scope.runID == executor.activeRunID, !Task.isCancelled,
              Date() < scope.reference.expiresAt else {
                  return nil
              }
        return scope.reference
    }

    /// App 代替用户发起一轮：`text` 作为这一轮的请求发给模型，面板不显示用户气泡，只显示 agent 的回复。
    ///
    /// 用于宿主自己发起的场景（如启动时把用户近况交给模型做推荐）。并发上限、终止事件、
    /// turnRecord 与 `sendMessage` 完全一致；`trigger` 原样记在消息上，供宿主区分来源。
    public func sendAppRequest(
        _ text: String,
        trigger: String? = nil
    ) -> AsyncStream<AIAgentEvent> {
        startRun(.app(text, trigger: trigger))
    }

    private func startRun(
        _ request: LLMExecutor.Request,
        resultReference: AIAgentResultReference? = nil
    ) -> AsyncStream<AIAgentEvent> {
        if let agent = agentMask?.agent {
            if let stream = agent.sessionManager.startRunIfAdmitted(for: self, {
                lifecycle.start {
                    executor.run(request, resultReference: resultReference)
                }
            }) {
                return stream
            }
            let limit = agent.sessionManager.governor.limit
            Logger.info("AISession", "run rejected by concurrency limit: sessionId=\(id), limit=\(limit)")
            agent.sessionDidRejectRun(self, error: AIAgentError.concurrencyLimitReached(limit: limit))
            return AsyncStream { $0.finish() }
        }
        return lifecycle.start {
            executor.run(request, resultReference: resultReference)
        }
    }

    /// Add a user message to the conversation history. Starts a new turn.
    /// Returns the allocated turn ID so a run never has to read a later run's current ID.
    @discardableResult
    public func addUserMessage(
        _ text: String,
        attachments: [AIAgentMessage.Attachment] = []
    ) -> Int {
        addUserMessage(text, attachments: attachments, resultReference: nil)
    }

    func addUserMessage(
        _ text: String,
        attachments: [AIAgentMessage.Attachment],
        resultReference: AIAgentResultReference?
    ) -> Int {
        // 取号必须是一次临界区：`+= 1` 是读-改-写两次加锁，旧 run 还没排干时两条提问
        // 可能拿到同一个号，展示层就会把两轮并成一轮。
        let turnID = $currentTurnID.mutate { value -> Int in
            value += 1
            return value
        }
        let isFirstUserMessage = $messages.mutate { history in
            // 只看用户真的说过的话：App 代发的请求不算，否则先推荐后提问的会话永远不会自动起标题。
            let first = !history.contains { message in
                message.isGenuineUserInput
            }
            history.append(.user(text, attachments: attachments, turnID: turnID, resultReference: resultReference))
            return first
        }
        updatedAt = Date()
        // Codex-style auto-naming: derive the session title from the first user
        // message, but only while the title is still a default placeholder so a
        // user-chosen (renamed) title is never clobbered.
        if isFirstUserMessage, Self.isDefaultTitle(title),
           let derived = Self.deriveTitle(from: text) {
            title = derived
            // Persist the freshly derived title right away so the session list
            // shows a meaningful name even before the first run completes.
            if let manager = agentMask?.agent?.sessionManager {
                let snapshot = self
                Task { try? await manager.saveSession(snapshot) }
            }
        }
        return turnID
    }

    /// 追加一条 App 代发的请求并开新一轮，返回这一轮的编号。不改会话标题。
    @discardableResult
    func addAppRequest(_ text: String, trigger: String?) -> Int {
        let turnID = $currentTurnID.mutate { value -> Int in
            value += 1
            return value
        }
        $messages.mutate { history in
            history.append(.appRequest(text, trigger: trigger, turnID: turnID))
        }
        updatedAt = Date()
        return turnID
    }

    /// Rename the session. Marks the session dirty so it will be persisted;
    /// does not change `updatedAt` so renaming never reorders the session list.
    public func rename(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        title = trimmed
    }

    /// Placeholder titles that auto-naming is allowed to overwrite.
    static let defaultTitles: Set<String> = ["New Chat", "New Session", "对话", "未命名会话", ""]

    static func isDefaultTitle(_ title: String) -> Bool {
        defaultTitles.contains(title.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Derive a concise, single-line title from a user message (≤24 chars).
    static func deriveTitle(from text: String, maxLength: Int = 24) -> String? {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let trimmed = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= maxLength { return trimmed }
        return String(trimmed.prefix(maxLength)) + "…"
    }

    /// Replace the entire message history.
    public func updateMessages(_ new: [AIAgentMessage]) {
        messages = new
        // 灌进来的历史可能已经带着轮次号（恢复快照、压缩回写、样例对话）。计数器只往前走，
        // 否则下一条提问会复用旧号，新一轮被并进历史里的某一轮。
        let highest = new.compactMap(\.turnID).max() ?? 0
        $currentTurnID.mutate { $0 = max($0, highest) }
        updatedAt = Date()
    }

    /// Merge only this turn's newly accepted messages under the existing history lock.
    /// A late run must not overwrite newer turns or restore a cleared history.
    func commitTurnMessages(_ accepted: [AIAgentMessage], turnID: Int) {
        let turnMessages = accepted.filter { message in
            message.turnID == turnID
        }
        let acceptedIDs = Set(turnMessages.map(\.id))
        let changed = $messages.mutate { history -> Bool in
            // Turn numbers can be reused after clearHistory; require a surviving
            // message identity from this accepted turn, not just its number.
            guard let last = history.lastIndex(where: { message in
                message.turnID == turnID && acceptedIDs.contains(message.id)
            }) else {
                return false
            }
            var insertionIndex = last + 1
            var changed = false
            // Existing IDs are immutable anchors. Insert missing messages in their
            // accepted order, including observations before the original request.
            for message in turnMessages.reversed() {
                if let existing = history.firstIndex(where: { saved in
                    saved.turnID == turnID && saved.id == message.id
                }) {
                    insertionIndex = existing
                } else {
                    history.insert(message, at: insertionIndex)
                    changed = true
                }
            }
            return changed
        }
        if changed {
            updatedAt = Date()
        }
    }

    /// Clear all messages.
    public func clearHistory() {
        uiState.clearRunActivities()
        messages = []
        deliveredToolGuides = []
        $loadedToolGroupsInMemory.mutate { groups in
            groups.removeAll()
        }
        workspaceLock.lock()
        currentTurnID = 0
        turnRecords = [:]
        selectedWorkspaceRunID = nil
        displayedWorkspace = SessionWorkspace()
        workspaceStore = WorkspaceStore()
        workspaceBindingGeneration = UUID()
        workspaceDraft = nil
        workspaceLock.unlock()
        workspaceDidChange()
        updatedAt = Date()
    }

    // MARK: - Turn Records（阶段与终局，唯一真相）

    /// 取某一轮的记录。
    public func turnRecord(turnID: Int) -> AIAgentTurnRecord? {
        turnRecords[turnID]
    }

    /// 开一轮：`LLMExecutor` 在 `.preparing` 时调用。同号重开（重试）会覆盖旧记录。
    /// `runID` 把记录绑到这次运行：clearHistory 归零编号后，旧 run 的迟到写入
    /// 与复用同号的新记录 runID 对不上，会被下面的归属校验丢弃。
    func openTurnRecord(turnID: Int, modelRef: String?, runID: UUID? = nil) {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        workspaceDraft = runID.map { id in
            let visible = uiBinding?.isWorkspaceVisible == true && displayedWorkspace.isShown && displayedWorkspace.hasContent
            let base = workspaceStore.selection
            let target = base?.workspaceID ?? UUID()
            return WorkspaceTransaction(runID: id, openingPageRunID: visible ? selectedWorkspaceRunID : nil,
                                        base: base, target: target, head: workspaceStore.latest(target))
        }
        $turnRecords.mutate {
            $0[turnID] = AIAgentTurnRecord(
                turnID: turnID, stage: .preparing, modelRef: modelRef, roundCount: 0, runID: runID
            )
        }
    }

    /// 归属校验：编号会因 clearHistory 复用，写记录必须认出自哪个 run。
    /// nil == nil 也算匹配（手工开出的记录可能不带 runID）。
    private func turnRecord(_ record: AIAgentTurnRecord, isOwnedBy runID: UUID?) -> Bool {
        record.runID == runID
    }

    /// 执行循环开始时记轮数；只增不减，迟到的更新不能改写终局。
    func advanceTurnRound(turnID: Int, roundCount: Int, runID: UUID? = nil) {
        $turnRecords.mutate {
            guard var record = $0[turnID], turnRecord(record, isOwnedBy: runID), !record.isFinished else {
                return
            }
            record.roundCount = max(record.roundCount ?? 0, roundCount)
            $0[turnID] = record
        }
    }

    func attachChatAction(_ action: ChatAction, turnID: Int, runID: UUID) {
        $turnRecords.mutate { records in
            guard var record = records[turnID], record.runID == runID, !record.isFinished else {
                return
            }
            if record.chatAction?.content.isPrimary == true && action.content.isPrimary != true {
                return
            }
            record.chatAction = action
            records[turnID] = record
        }
    }

    static let reminderAttachedKey = "reminderAttached"

    public func attachReminder(_ id: UUID) {
        let turn = currentTurnID
        let run = AIAgentTurnRecord.executingRunID
        let attached = $turnRecords.mutate { records in
            guard var record = records[turn], turnRecord(record, isOwnedBy: run), !record.isFinished,
                  record.reminderIDs?.contains(id) != true else {
                return false
            }
            record.reminderIDs = (record.reminderIDs ?? []) + [id]
            records[turn] = record
            return true
        }
        if attached {
            uiState.notifyChange(Self.reminderAttachedKey)
        }
    }

    /// 记一条给用户的过程说明；终局之后的迟到说明不再写入。
    func appendTurnNotice(turnID: Int, text: String, runID: UUID? = nil) {
        $turnRecords.mutate {
            guard var record = $0[turnID], turnRecord(record, isOwnedBy: runID), !record.isFinished else {
                return
            }
            record.notices = (record.notices ?? []) + [text]
            $0[turnID] = record
        }
    }

    /// 推进阶段。记录已经有终局了就不再动它（终局是不可逆的）。
    func advanceTurnStage(turnID: Int, stage: AIAgentRunStage, modelRef: String? = nil,
                          requestStartedAt: Date? = nil, runID: UUID? = nil) {
        $turnRecords.mutate {
            guard var record = $0[turnID], turnRecord(record, isOwnedBy: runID), record.outcome == nil else {
                return
            }
            record.stage = stage
            if let requestStartedAt {
                record.requestStartedAt = requestStartedAt
            }
            if let modelRef = modelRef { record.modelRef = modelRef }
            $0[turnID] = record
        }
    }

    /// 关一轮：写入终局。**一轮只能通过这里结束**，重复调用只有第一次生效。
    func closeTurnRecord(turnID: Int, outcome: AIAgentTurnRecord.Outcome, stage: AIAgentRunStage? = nil,
                         runID: UUID? = nil, failureReason: FailoverReason? = nil) {
        workspaceLock.lock()
        var published = false
        var windowChanged = false
        $turnRecords.mutate {
            guard var record = $0[turnID], turnRecord(record, isOwnedBy: runID), record.outcome == nil else {
                return
            }
            if let draft = workspaceDraft, draft.runID == runID {
                var result = draft.staged ?? displayedWorkspace
                let canCommit = (outcome == .answered || outcome == .empty) && draft.hasWorkspaceContent
                    && draft.pending.isEmpty && !draft.invalidated && workspaceStore.latest(draft.target) == draft.head
                    && SessionWorkspaceLimits.violation(in: result) == nil
                if canCommit && result.hasContent {
                    result.isShown = !draft.keepHidden
                    result.togglePosition = displayedWorkspace.togglePosition
                    if !draft.detached && draft.previous == nil { workspaceStore.remember(displayedWorkspace) }
                    let ref = workspaceStore.publish(result, target: draft.target, base: draft.base, cache: draft.cache)
                    record.workspaceReference = ref
                    if !draft.detached {
                        workspaceStore.selection = ref
                        displayedWorkspace = result
                        selectedWorkspaceRunID = runID
                    } else if let selection = workspaceStore.selection, selection.workspaceID == draft.target,
                              var refreshed = workspaceStore.content(selection) {
                        // Keep the user's template, but don't let the old window undo
                        // this Item's committed state on the next save.
                        refreshed.isShown = displayedWorkspace.isShown
                        refreshed.togglePosition = displayedWorkspace.togglePosition
                        displayedWorkspace = refreshed
                    }
                    published = true
                } else if canCommit, !draft.detached, !draft.explicitTarget, draft.previous == nil,
                          workspaceStore.selection == nil, !displayedWorkspace.hasContent, !result.slots.isEmpty {
                    // A host may prepare hidden slots before the first page. Preserve their data
                    // without publishing a blank version or replacing an existing selection.
                    displayedWorkspace.slots = result.slots
                    displayedWorkspace.slotTypes = result.slotTypes
                    windowChanged = true
                } else if !draft.detached, selectedWorkspaceRunID == draft.runID, let previous = draft.previous {
                    var restored = previous.content
                    restored.togglePosition = displayedWorkspace.togglePosition
                    displayedWorkspace = restored
                    selectedWorkspaceRunID = previous.runID
                    workspaceBindingGeneration = UUID()
                    windowChanged = true
                }
                workspaceDraft = nil
            }
            record.outcome = published ? .answered : outcome
            record.failureReason = failureReason?.rawValue
            record.endedAt = Date()
            if let stage = stage { record.stage = stage }
            $0[turnID] = record
        }
        workspaceLock.unlock()
        if published || windowChanged {
            workspaceDidChange()
        }
    }

    /// 恢复会话时调用：把没有终局的轮次标成 `.interrupted`。
    ///
    /// 进程死过一次，这些轮次不可能自己回来（SSE 断了、工具 Task 没了），而且**绝不自动重放**
    /// ——工具有副作用。UI 把它渲染成「上次中断」，要不要重问交给用户。
    /// - Returns: 被标记的轮次号。
    @discardableResult
    public func markUnfinishedTurnsAsInterrupted() -> [Int] {
        var marked: [Int] = []
        $turnRecords.mutate {
            for (turnID, record) in $0 where record.outcome == nil {
                var updated = record
                updated.outcome = .interrupted
                updated.endedAt = record.endedAt ?? Date()
                $0[turnID] = updated
                marked.append(turnID)
            }
        }
        if !marked.isEmpty {
            Logger.info("AISession", "markUnfinishedTurnsAsInterrupted: id=\(id), turns=\(marked.sorted())")
        }
        return marked
    }

    /// 切换本会话使用的模型（`"providerName/modelId"` 引用，由 providerCentral 解析）。
    /// 只影响之后发起的 run；正在进行的 run 继续用原模型。
    /// - Returns: 解析并切换成功返回 true；引用无法解析返回 false。
    @discardableResult
    public func switchModel(reference: String) async -> Bool {
        let generation = modelSelectionSnapshot().generation
        guard let central = agentMask?.agent?.providerCentral,
              let resolved = await central.resolve(modelReference: reference) else {
            Logger.warning("AISession", "switchModel: 无法解析模型引用 \(reference)")
            return false
        }
        return switchModel(resolved, expectedGeneration: generation)
    }

    @discardableResult
    public func switchModel(_ selected: ResolvedModel, expectedGeneration: UInt64? = nil) -> Bool {
        guard agentMask?.agent?.isEndpointConfigurationCleared != true,
              selected.provider.modelSpec(for: selected.modelId) != nil else {
            return false
        }
        let generation = expectedGeneration ?? modelSelection.generation
        let didSwitch = $modelSelection.mutate { selection -> Bool in
            if selection.generation != generation || agentMask?.agent?.isEndpointConfigurationCleared == true {
                return false
            }
            selection = ModelSelection(
                model: selected,
                generation: selection.generation &+ 1
            )
            uiState.set(SessionUIState.activeModelKey, value: selected.reference)
            return true
        }
        guard didSwitch else {
            Logger.info(
                "AISession",
                "switchModel ignored stale generation: sessionId=\(id), reference=\(selected.reference)"
            )
            return false
        }

        updatedAt = Date()
        Logger.info("AISession", "switchModel: sessionId=\(id) → \(selected.reference)")
        AppAgentDebugLog.shared.record(
            .info,
            message: "会话切换模型 → \(selected.reference)",
            sessionId: id,
            provider: selected.providerName,
            apiProtocol: selected.provider.apiProtocol.rawValue,
            modelId: selected.modelId
        )
        return true
    }

    /// Revoke the provider snapshot and fallback publication generation without touching history.
    /// AIAgentMask contains no model policy; fallback policy lives on the owning agent.
    func resetModelSelection() {
        $modelSelection.mutate { selection in
            resetModelSelection(&selection)
        }
    }

    private func resetModelSelection(_ selection: inout ModelSelection) {
        selection = ModelSelection(
            model: nil,
            generation: selection.generation &+ 1
        )
        if let _: String = uiState.get(SessionUIState.activeModelKey) {
            uiState.remove(SessionUIState.activeModelKey)
        }
    }

    /// Cancel the current agent run.
    public func cancel() {
        Logger.info("AISession", "cancel: sessionId=\(id), wasRunning=\(isRunning)")
        executor.cancel()
    }

    /// Look up a specific tool by type.
    public func tool<T: ToolProtocol>(_ type: T.Type) -> T? {
        installedTools.values.first { $0 is T } as? T
    }

    /// Look up a tool by name.
    public func tool(named name: String) -> (any ToolProtocol)? {
        installedTools[name]
    }

    /// 把本 session 的工具表对齐到「这一次真正递给模型的那一份」。
    ///
    /// 模型看到的工具清单由 `LLMExecutor.availableTools` 每次迭代实时从 toolCentral
    /// 解析，而执行时的查找走 `tool(named:)` 读的是 `installedTools`。两者若不同源就会
    /// 出现「清单里有、执行时找不到」——模型照着清单调用，拿回一句 Tool not found。
    /// 所以每轮迭代前把执行表按**名字**对齐到清单：只补新增、删掉不再提供的。
    ///
    /// 保留同名同组的会话实例，避免丢掉工具已积累的状态。同名工具换组时使用本次清单的实例，
    /// 防止已经被分组策略筛掉的旧实例继续执行。
    func syncInstalledTools(_ tools: [any ToolProtocol]) {
        $installedTools.mutate { installed in
            var next: [String: any ToolProtocol] = [:]
            next.reserveCapacity(tools.count)
            for tool in tools {

                // app_ui 复用原 provider，但可用参数随本次调试工具清单变化。
                if (tool as? RuntimeInspectTool)?.facet == .ui {
                    next[tool.name] = tool
                    continue
                }
                #if canImport(UIKit)
                if tool is AppAgentWorkspaceTool {
                    next[tool.name] = tool
                    continue
                }
                #endif
                if let existing = installed[tool.name], existing.group == tool.group {
                    next[tool.name] = existing
                } else {
                    next[tool.name] = tool
                }
            }
            installed = next
        }
    }

    // MARK: - 等用户拍板

    /// 请求一个需要用户拍板的决定。工具/executor 只调这一个入口，不关心谁来回答。
    ///
    /// 子到根的宿主策略（deny 优先）→ 根会话的 responder → 兜底拒绝。
    /// Pending 只注册在根会话；取消同步清理，不等待不合作的宿主 responder 返回。
    public func requestDecision(_ request: DecisionRequest) async -> DecisionOutcome {
        let fallback = Self.fallbackOutcome(for: request)
        guard !Task.isCancelled, let chain = decisionPolicyChain(), let root = chain.last,
              decisionBoundariesAllow(request, chain: chain) else { return fallback }
        let pending = DecisionPendingRegistration(state: root.uiState, request: request)
        let waiter = DecisionWaiter(onSettle: { pending.clear() })
        return await withTaskCancellationHandler {
            waiter.start { [self] in
                let policy = await decisionHostPolicy(for: request, chain: chain)
                guard !Task.isCancelled, matchesDecisionPolicyChain(chain),
                      decisionBoundariesAllow(request, chain: chain) else { return fallback }
                if let policy { return policy }

                let responders = root.decisionResponders.responders
                guard !responders.isEmpty, pending.install() else { return fallback }
                for responder in responders {
                    guard !Task.isCancelled, matchesDecisionPolicyChain(chain),
                          decisionBoundariesAllow(request, chain: chain) else { return fallback }
                    if let outcome = await responder.respond(to: request, session: root) {
                        guard !Task.isCancelled, matchesDecisionPolicyChain(chain),
                              decisionBoundariesAllow(request, chain: chain) else { return fallback }
                        // Approval can never override a restriction imposed while UI was open.
                        let latest = await decisionHostPolicy(for: request, chain: chain)
                        guard !Task.isCancelled, matchesDecisionPolicyChain(chain),
                              decisionBoundariesAllow(request, chain: chain) else { return fallback }
                        if latest == .deny { return .deny }
                        if request.isSkippable {
                            return latest ?? outcome
                        }
                        if let latest, !Self.isApproval(latest) {
                            return .deny
                        }
                        // An allowOnce host policy cannot be expanded by a session-wide UI answer.
                        if latest == .allowOnce, outcome == .allowForSession || outcome == .allowAlways {
                            return .allowOnce
                        }
                        return outcome
                    }
                }
                return fallback
            }
            let outcome = await waiter.value()
            guard !Task.isCancelled, !waiter.isCancelled, matchesDecisionPolicyChain(chain),
                  decisionBoundariesAllow(request, chain: chain) else { return fallback }
            return outcome
        } onCancel: {
            waiter.cancel(returning: fallback)
        }
    }

    /// Strong snapshot across awaits; cycles are invalid, not a reason to skip an ancestor.
    func decisionPolicyChain() -> [AISession]? {
        var chain: [AISession] = []
        var seen = Set<ObjectIdentifier>()
        var current: AISession? = self
        while let session = current {
            guard seen.insert(ObjectIdentifier(session)).inserted else { return nil }
            chain.append(session)
            current = session.decisionParent
        }
        return chain
    }

    func matchesDecisionPolicyChain(_ expected: [AISession]) -> Bool {
        guard let current = decisionPolicyChain(), current.count == expected.count else { return false }
        return zip(current, expected).allSatisfy { $0.0 === $0.1 }
    }

    /// Non-interactive only. Call under a DecisionWaiter cancellation gate. A child's
    /// allow is provisional until every ancestor has had an opportunity to deny it.
    func decisionHostPolicy(for request: DecisionRequest, chain: [AISession]) async -> DecisionOutcome? {
        var selected: DecisionOutcome?
        for session in chain {
            guard !Task.isCancelled, matchesDecisionPolicyChain(chain),
                  decisionBoundariesAllow(request, chain: chain) else { return .deny }
            guard let agent = session.agentMask?.agent, let delegate = agent.delegate else { continue }
            guard let outcome = await delegate.aiAgent(agent, session: session, policyFor: request) else {
                continue
            }
            if outcome == .deny { return .deny }
            if request.isSkippable {
                if selected == nil { selected = outcome }
            } else {
                guard Self.isApproval(outcome) else {
                    return .deny
                }
                if selected == nil || outcome == .allowOnce { selected = outcome }
            }
        }
        guard !Task.isCancelled, matchesDecisionPolicyChain(chain),
              decisionBoundariesAllow(request, chain: chain) else { return .deny }
        return selected
    }

    private func decisionBoundariesAllow(_ request: DecisionRequest, chain: [AISession]) -> Bool {
        guard case let .appAgentInspection(scope, isMutation) = request else { return true }
        do {
            try HostInspectionAccess.checkBoundaries(scope: scope, isMutation: isMutation, chain: chain)
            return true
        } catch { return false }
    }

    /// 没人能回答时的结果：授权类一律拒绝，澄清类当作没回答。
    private static func fallbackOutcome(for request: DecisionRequest) -> DecisionOutcome {
        switch request {
        case .privateNetworkAccess, .toolAuthorization, .appAgentInspection, .permission: return .deny
        case .clarification, .reminder:
            return .answer(nil)
        }
    }

    private static func isApproval(_ outcome: DecisionOutcome) -> Bool {
        outcome == .allowOnce || outcome == .allowForSession || outcome == .allowAlways
    }

    // MARK: - Persistence

    /// Create a snapshot for persistence.
    public func toSnapshot() -> SessionSnapshot {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        // On interruption restore the last valid selection, never publish a partial preview.
        let previous = selectedWorkspaceRunID == workspaceDraft?.runID ? workspaceDraft?.previous : nil
        return SessionSnapshot(
            id: id,
            title: title,
            createdAt: createdAt,
            updatedAt: updatedAt,
            messages: messages,
            metadata: metadata,
            turnRecords: turnRecords.values.sorted { $0.turnID < $1.turnID },
            executionPolicy: executionPolicy,
            ownerAgentID: agentMask?.agent?.id,
            permissionGrants: permissionGrants.isEmpty ? nil : permissionGrants.sorted(),
            chatPanel: chatPanel,
            workspace: previous?.content ?? displayedWorkspace,
            selectedWorkspaceRunID: previous == nil ? selectedWorkspaceRunID : previous?.runID,
            workspaceStore: workspaceStore,
            recoveryState: recoveryState
        )
    }
}
