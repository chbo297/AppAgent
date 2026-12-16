//
//  AISessionManager.swift
//  AppAgent
//

import Foundation

/// Pure session lifecycle manager.
/// Shared resources (providerCentral, toolCentral, systemPrompt) live on AIAgent.
/// AISessionManager handles creation, deletion, persistence, and lookup.
/// Thread-safe via property wrappers.
public final class AISessionManager: @unchecked Sendable {

    /// Posted synchronously after a committed lifecycle change, on the operation's executor.
    /// Object is this manager; userInfo contains `change` (LifecycleChange) and `sessionIDs` ([String]).
    /// Observers must schedule async work, never block the posting thread awaiting preparation.
    public static let sessionsDidChangeNotification = Notification.Name("AISessionManagerSessionsDidChange")

    public enum LifecycleChange: String, Sendable {
        case created, archived, restored, purged, merged, restoredAll
    }

    /// Active sessions keyed by ID.
    @Locked
    public private(set) var sessions: [String: AISession] = [:]

    /// Persistent storage backend.
    public let storage: any SessionStorage
    private let lifecycleQueue = SessionLifecycleQueue()
    private let runAdmissionLock = ReadersWriterLock()

    // Accessed only inside lifecycleQueue operations, including across storage awaits.
    private var didRestoreAll = false

    /// Tracks the one startup sweep so internal callers can await background maintenance.
    @Locked
    private(set) var initialAttachmentSweepTask: Task<Int, Never>? = nil

    /// Internal async observation point for controlled materialization tests.
    @Locked
    var materializationObserver: (@Sendable (String) async -> Void)? = nil

    /// Back-reference to the owning AIAgent.
    @WeakLocked
    public internal(set) var agent: AIAgent?

    /// Concurrency admission policy for top-level runs. MVP: fixed hard limit of 9.
    /// Sub-sessions (delegation) do not count against this limit.
    public let governor = RunGovernor(limit: 9)

    /// Number of top-level sessions (`delegationDepth == 0`) currently running an agent loop.
    /// Derived live from each executor's `isRunning` — no separate counter.
    public var runningSessionCount: Int {
        sessions.values.filter { $0.delegationDepth == 0 && $0.isRunning }.count
    }

    /// Whether a new run can be admitted for `session` under the concurrency limit.
    ///
    /// - A sub-session (delegation depth > 0) is always admitted (exempt from the limit).
    /// - A session that is already running re-runs in its own slot (always admitted).
    /// - Otherwise a new top-level run is admitted only if the running count is below the limit.
    public func canAdmitRun(for session: AISession) -> Bool {
        guard session.delegationDepth == 0 else { return true }
        return governor.canAdmit(runningCount: runningSessionCount,
                                 isAlreadyRunning: session.isRunning)
    }

    /// The limit check and synchronous executor publication must share one lock
    /// across sessions. An advisory `canAdmitRun` check alone cannot reserve a slot.
    func startRunIfAdmitted(
        for session: AISession,
        _ start: () -> AsyncStream<AIAgentEvent>
    ) -> AsyncStream<AIAgentEvent>? {
        runAdmissionLock.writeSync {
            guard canAdmitRun(for: session) else { return nil }
            return start()
        }
    }

    public init(storage: any SessionStorage) {
        self.storage = storage
        self._agent = WeakLocked(wrappedValue: nil)
    }

    func setLifecycleEnqueueObserver(_ observer: (@Sendable () -> Void)?) async {
        await lifecycleQueue.setEnqueueObserver(observer)
    }

    // MARK: - Session ID Generation

    /// Generate a unique session ID, checking against existing sessions.
    ///
    /// Format: `<agentId>_YYYYMMDD_HHMMSS_<cs>_<uuid>`
    /// - `agentId`: the agent's registered name
    /// - `YYYYMMDD_HHMMSS`: creation timestamp (local timezone)
    /// - `cs`: centiseconds (00-99)
    /// - `uuid`: never reuse an archived/purged session identity
    private func generateSessionID(agentId: String, now: Date = Date()) -> String {
        let comps = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond], from: now)
        let cs = (comps.nanosecond ?? 0) / 10_000_000

        let prefix = String(
            format: "%@_%04d%02d%02d_%02d%02d%02d_%02d",
            agentId,
            comps.year!, comps.month!, comps.day!,
            comps.hour!, comps.minute!, comps.second!,
            cs
        )

        // Uniqueness must include archived/purged IDs and concurrent creation, not only active memory.
        return "\(prefix)_\(UUID().uuidString.lowercased())"
    }

    // MARK: - AISession Lifecycle

    /// Create a new session.
    @discardableResult
    public func createSession(
        title: String = "New Chat",
        toolPolicy: ToolCentral.ToolPolicy? = nil,
        model: ResolvedModel? = nil
    ) async -> AISession {
        await agent?.ensureReady()
        let session = await makeSession(title: title, toolPolicy: toolPolicy, model: model)
        $sessions.mutate {
            $0[session.id] = session
        }
        notifyLifecycle(.created, sessionIDs: [session.id])
        return session
    }

    public func createSession(title: String = "New Chat", toolPolicy: ToolCentral.ToolPolicy? = nil,
                              provider: any ModelProvider, modelId: String) async -> AISession {
        await createSession(title: title, toolPolicy: toolPolicy,
                            model: ResolvedModel(modelId: modelId, provider: provider))
    }

    /// Build without publishing, so preparation can recheck for a concurrent background creation.
    private func makeSession(
        title: String = "New Chat",
        toolPolicy: ToolCentral.ToolPolicy? = nil,
        model: ResolvedModel? = nil
    ) async -> AISession {
        let mask = agent?.buildMask()

        // Build policy chain: agent policy (from mask) + session policy
        var policies: [ToolCentral.ToolPolicy] = []
        if let agentPolicy = mask?.toolPolicy {
            policies.append(agentPolicy)
        }
        if let mask {
            policies.append(.init(excludedNames: mask.profile.disabledBuiltInTools))
        }
        if let sessionPolicy = toolPolicy {
            policies.append(sessionPolicy)
        }

        var installedTools: [String: any ToolProtocol] = [:]
        if let registry = mask?.toolCentral ?? agent?.toolCentral {
            installedTools = await registry.resolveTools(policies: policies)
        }
        #if canImport(UIKit)
        installedTools = AppAgentWorkspaceTool.configuredTools(
            installedTools, for: mask?.agent, policies: policies
        )
        #endif

        let agentId = agent?.id ?? "unknown"
        let sessionId = generateSessionID(agentId: agentId)

        let session = AISession(
            id: sessionId,
            title: title,
            agentMask: mask,
            installedTools: installedTools,
            model: model
        )
        session.toolPolicy = toolPolicy

        Logger.info("AISessionManager", "createSession: id=\(session.id), title=\"\(title)\", modelId=\(model?.modelId ?? "nil"), installedTools=\(installedTools.count)")
        return session
    }

    /// Compatibility alias: deletion is always recoverable archival.
    public func deleteSession(_ id: String) async throws {
        try await archiveSession(id)
    }

    public func archiveSession(_ id: String) async throws {
        try await lifecycleQueue.run { [self] in
            guard let session = session(id: id) else { throw SessionLifecycleError.notFound(id) }
            guard !session.isHistoryReadOnly else {
                throw SessionLifecycleError.historyReadOnly
            }
            try session.lifecycle.suspend(session)
            do {
                try await storage.archive(session: session.toSnapshot())
            } catch {
                session.lifecycle.resume()
                throw error
            }
            _ = $sessions.mutate { $0.removeValue(forKey: id) }
            notifyLifecycle(.archived, sessionIDs: [id])
        }
    }

    public func archivedSessions() async throws -> [SessionSnapshot] {
        try await lifecycleQueue.run { [self] in
            try await storage.loadArchived().filter { owns($0) }
                .sorted { ($0.archivedAt ?? $0.updatedAt) > ($1.archivedAt ?? $1.updatedAt) }
        }
    }

    public func restoreArchivedSession(_ id: String) async throws -> AISession {
        await agent?.ensureReady()
        return try await lifecycleQueue.run { [self] in
            guard sessions[id] == nil else { throw SessionLifecycleError.conflict(id) }
            let session: AISession
            if let ownedStorage = storage as? any OwnedSessionArchiveStorage {
                let archived = try await ownedStorage.restoreArchived(id: id, ownerID: agent?.id)
                session = await materialize(archived)
            } else {
                guard let archived = try await storage.loadArchived().first(where: {
                    $0.id == id && owns($0)
                }) else {
                    throw SessionLifecycleError.notFound(id)
                }
                session = await materialize(archived)
                _ = try await storage.restoreArchived(id: id)
            }
            $sessions.mutate { $0[id] = session }
            notifyLifecycle(.restored, sessionIDs: [id])
            return session
        }
    }

    /// Trusted manual UI entry point only. Never exposed by a model tool.
    public func purgeArchivedSession(_ id: String) async throws {
        try await lifecycleQueue.run { [self] in
            guard sessions[id] == nil else { throw SessionLifecycleError.conflict(id) }
            if let ownedStorage = storage as? any OwnedSessionArchiveStorage {
                try await ownedStorage.purgeArchived(id: id, ownerID: agent?.id)
            } else {
                guard try await storage.loadArchived().contains(where: {
                    $0.id == id && owns($0)
                }) else {
                    throw SessionLifecycleError.notFound(id)
                }
                try await storage.purgeArchived(id: id)
            }
            defer {
                notifyLifecycle(.purged, sessionIDs: [id])
            }
            if !(storage is any DurableChatFilePurgeStorage) {
                try ChatFile.removeFiles(for: id)
            }
        }
    }

    private func owns(_ snapshot: SessionSnapshot) -> Bool {
        snapshot.belongs(to: agent?.id)
    }

    /// Cancel all running agent loops across all sessions.
    public func cancelAllRuns() {
        for session in sessions.values {
            session.cancel()
        }
    }

    /// Restore once after a successful load. Failures can be retried without creating a session.
    public func restoreAll() async throws {
        _ = try await restoreAllIfNeeded()
    }

    @discardableResult
    func restoreAllIfNeeded() async throws -> Bool {
        // 内置工具的注册是 AIAgent.init 丢出去的异步 Task，没就绪就解析工具表会拿到
        // 「注册到一半」的残缺集合（靠后注册的 web_fetch / screenshot 会缺），而模型
        // 看到的清单是实时全集，于是出现「清单里有、执行时 Tool not found」。
        // `AIAgent.restoreAll` 已经等过一次，但这个方法是 public、也可能被直接调用，
        // 所以闸门放在这里才真的守得住（`ensureReady` 幂等）。
        await agent?.ensureReady()

        return try await lifecycleQueue.run { [self] in
            try await restoreAllWithinLifecycle()
        }
    }

    /// Called only from lifecycleQueue; never enqueue a restore recursively.
    private func restoreAllWithinLifecycle() async throws -> Bool {
        guard !didRestoreAll else {
            return false
        }
        let snapshots = try await storage.loadAll().filter {
            owns($0) && $0.archivedAt == nil
        }
        try Task.checkCancellation()
        var restoredIDs: [String] = []
        defer {
            // Cancellation does not roll back published sessions. Notify their committed IDs
            // before releasing the queue; a retry skips them and must not notify them again.
            if didRestoreAll || !restoredIDs.isEmpty {
                notifyLifecycle(.restoredAll, sessionIDs: restoredIDs)
            }
        }
        for snapshot in snapshots where sessions[snapshot.id] == nil {
            let session = await materialize(snapshot)
            try Task.checkCancellation()
            let inserted = $sessions.mutate { active in
                guard active[session.id] == nil else {
                    return false
                }
                active[session.id] = session
                return true
            }
            if inserted {
                restoredIDs.append(session.id)
            }
        }
        didRestoreAll = true
        scheduleInitialAttachmentSweep()
        Logger.info("AISessionManager", "restoreAll: loaded \(snapshots.count) owned sessions")
        return true
    }

    /// The successful restore transition is shared by preparation and every restore entry point.
    /// Never await a sweep here: it queues its own reference read behind this lifecycle operation.
    private func scheduleInitialAttachmentSweep() {
        guard let workspaceRoot = agent?.profile.fileResources.descriptor(for: "agent://workspace")?.rootURL else {
            return
        }
        initialAttachmentSweepTask = Task.detached(priority: .utility) { [self] in
            await sweepStagedAttachments(workspaceRoot: workspaceRoot)
        }
    }

    /// Restore and select share one lifecycle operation; no queued restore/create callback.
    func prepareInitialSession(
        selectionStore: any SessionSelectionStore
    ) async throws -> (session: AISession, created: Bool) {
        try await lifecycleQueue.run(cancellable: true) { [self] in
            _ = try await restoreAllWithinLifecycle()
            try Task.checkCancellation()
            if let selected = selectInitialSession(selectionStore: selectionStore) {
                return (selected, false)
            }
            try Task.checkCancellation()
            let resolved = await agent?.resolveProvider()
            try Task.checkCancellation()
            let candidate = await makeSession(model: resolved)

            // Background createSession can publish while tools/providers are resolving. Validate
            // and choose under the same lock as publication and recordSelectedSession.
            let result = $sessions.mutate { active -> (session: AISession, created: Bool)? in
                guard !Task.isCancelled else {
                    return nil
                }
                let selected = preferredSession(in: active, selectionStore: selectionStore)
                let session = selected ?? candidate
                if selected == nil {
                    active[session.id] = session
                }
                selectionStore.record(sessionID: session.id, agentID: agent?.id ?? "unknown")
                return (session, selected == nil)
            }
            guard let result else {
                throw CancellationError()
            }
            if result.created {
                notifyLifecycle(.created, sessionIDs: [result.session.id])
            }
            return result
        }
    }

    private func preferredSession(
        in active: [String: AISession], selectionStore: any SessionSelectionStore
    ) -> AISession? {
        if let id = selectionStore.selectedSessionID(agentID: agent?.id ?? "unknown"),
           let selected = active[id], selected.delegationDepth == 0 {
            return selected
        }
        return active.values.filter {
            $0.delegationDepth == 0
        }.sorted {
            if $0.updatedAt != $1.updatedAt {
                return $0.updatedAt > $1.updatedAt
            }
            return $0.id < $1.id
        }.first
    }

    private func selectInitialSession(selectionStore: any SessionSelectionStore) -> AISession? {
        $sessions.mutate { active in
            guard !Task.isCancelled else {
                return nil
            }
            guard let selected = preferredSession(in: active, selectionStore: selectionStore) else {
                return nil
            }
            selectionStore.record(sessionID: selected.id, agentID: agent?.id ?? "unknown")
            return selected
        }
    }

    func recordSelectedSession(_ session: AISession, selectionStore: any SessionSelectionStore) -> Bool {
        $sessions.mutate { active in
            guard active[session.id] === session, session.delegationDepth == 0 else {
                return false
            }
            selectionStore.record(sessionID: session.id, agentID: agent?.id ?? "unknown")
            return true
        }
    }

    func lastSelectedSession(selectionStore: any SessionSelectionStore) -> AISession? {
        $sessions.mutate { active in
            guard let id = selectionStore.selectedSessionID(agentID: agent?.id ?? "unknown"),
                  let session = active[id], session.delegationDepth == 0 else {
                return nil
            }
            return session
        }
    }

    /// ID equality alone is insufficient after archive/restore replaces an instance.
    public func isActive(_ session: AISession) -> Bool {
        sessions[session.id] === session
    }

    private func notifyLifecycle(_ change: LifecycleChange, sessionIDs: [String]) {
        NotificationCenter.default.post(
            name: Self.sessionsDidChangeNotification,
            object: self,
            userInfo: ["change": change, "sessionIDs": sessionIDs]
        )
    }

    /// 清掉没有任何会话引用的暂存附件（见 `AttachmentFileStaging.sweep`）。
    ///
    /// 引用表覆盖内存里的会话 + 存储里全部活跃与废纸篓会话（不只本 agent 的，共用工作区时
    /// 别删别人的附件）。存储读失败就整次放弃，宁可多留文件也不拿半份引用表去删。
    @discardableResult
    public func sweepStagedAttachments(workspaceRoot: URL) async -> Int {
        let referenced: Set<String>
        do {
            referenced = try await lifecycleQueue.run { [self] in
                var snapshots = try await storage.loadAll()
                do {
                    snapshots += try await storage.loadArchived()
                } catch SessionLifecycleError.unsupported {
                    // 不支持废纸篓的存储没有归档会话，不用算。
                }
                guard !snapshots.contains(where: \.isHistoryReadOnly) else {
                    throw SessionLifecycleError.historyReadOnly
                }
                return AttachmentFileStaging.referencedDirectoryIDs(
                    in: sessions.values.flatMap(\.messages) + snapshots.flatMap(\.messages)
                )
            }
        } catch {
            Logger.warning("AISessionManager", "sweepStagedAttachments skipped: \(error)")
            return 0
        }
        let removed = AttachmentFileStaging.sweep(workspaceRoot: workspaceRoot, referencedIDs: referenced)
        if removed > 0 {
            Logger.info("AISessionManager", "sweepStagedAttachments: removed \(removed) unreferenced attachment folders")
        }
        return removed
    }

    private func materialize(_ snapshot: SessionSnapshot) async -> AISession {
        await materializationObserver?(snapshot.id)
        var mask = agent?.buildMask()
        if let persistedPolicy = snapshot.executionPolicy, let currentMask = mask {
            var profile = currentMask.profile
            profile.executionPolicy = persistedPolicy
            mask = AIAgentMask(
                profile: profile,
                hostProfile: currentMask.hostProfile,
                toolPolicy: currentMask.toolPolicy,
                toolCentral: currentMask.toolCentral,
                agent: currentMask.agent
            )
        }

        // Resolve provider + model from agent for restored sessions
        let resolved = snapshot.isHistoryReadOnly ? nil : await agent?.resolveProvider()

        // 和 createSession 走同一条策略链：恢复出来的会话不该比新建的多拿工具。
        var policies: [ToolCentral.ToolPolicy] = []
        if let agentPolicy = mask?.toolPolicy { policies.append(agentPolicy) }
        if let mask {
            policies.append(.init(excludedNames: mask.profile.disabledBuiltInTools))
        }
        var installedTools: [String: any ToolProtocol] = [:]
        if !snapshot.isHistoryReadOnly, let registry = mask?.toolCentral ?? agent?.toolCentral {
            installedTools = await registry.resolveTools(policies: policies)
        }
        #if canImport(UIKit)
        if !snapshot.isHistoryReadOnly {
            installedTools = AppAgentWorkspaceTool.configuredTools(
                installedTools, for: mask?.agent, policies: policies
            )
        }
        #endif
        let showWorkspace = !snapshot.isHistoryReadOnly || snapshot.allowsWorkspacePreview
        var workspace = showWorkspace ? (snapshot.workspace ?? SessionWorkspace()) : SessionWorkspace()
        if let violation = SessionWorkspaceLimits.violation(in: workspace) {
            Logger.warning("AISessionManager", "Rejected restored workspace: session=\(snapshot.id), reason=\(violation); chat retained")
            workspace = SessionWorkspace()
        }
        var records = snapshot.turnRecords ?? []
        if !showWorkspace {
            for index in records.indices {
                records[index].workspacePresentation = nil
            }
        }
        let session = AISession(
            id: snapshot.id, title: snapshot.title, agentMask: mask, installedTools: installedTools,
            messages: snapshot.messages, model: resolved,
            createdAt: snapshot.createdAt, updatedAt: snapshot.updatedAt,
            turnRecords: records, metadata: snapshot.metadata,
            permissionGrants: Set(snapshot.permissionGrants ?? []),
            chatPanel: snapshot.chatPanel ?? .half,
            workspace: workspace, selectedWorkspaceRunID: showWorkspace ? snapshot.selectedWorkspaceRunID : nil,
            isHistoryReadOnly: snapshot.isHistoryReadOnly
        )
        // 进程死过一次：标「上次中断」，不自动重放有副作用的工具。
        session.markUnfinishedTurnsAsInterrupted()
        return session
    }

    /// Find a session by ID.
    public func session(id: String) -> AISession? {
        sessions[id]
    }

    /// All sessions sorted by updatedAt descending.
    public var allSessions: [AISession] {
        sessions.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - Persistence

    /// Save a single session to storage.
    public func saveSession(_ session: AISession) async throws {
        try await lifecycleQueue.run { [self] in
            // Reject old executor tasks even after an archive was restored with the same ID.
            guard sessions[session.id] === session else { throw SessionLifecycleError.inactive(session.id) }
            guard !session.isHistoryReadOnly else {
                throw SessionLifecycleError.historyReadOnly
            }
            try await storage.save(session: session.toSnapshot())
        }
    }

    /// Save all sessions to storage (call on app backgrounding/termination).
    public func saveAll() async throws {
        try await lifecycleQueue.run { [self] in
            for session in sessions.values where !session.isHistoryReadOnly {
                try await storage.save(session: session.toSnapshot())
            }
        }
    }

    /// Transactional rename: errors are visible and the in-memory title is published after saving.
    func renameSession(_ id: String, title: String) async throws {
        try await lifecycleQueue.run { [self] in
            guard let session = session(id: id) else { throw SessionLifecycleError.notFound(id) }
            guard !session.isHistoryReadOnly else {
                throw SessionLifecycleError.historyReadOnly
            }
            let old = session.toSnapshot()
            let next = SessionSnapshot(id: old.id, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                       createdAt: old.createdAt, updatedAt: old.updatedAt,
                                       messages: old.messages, metadata: old.metadata,
                                       turnRecords: old.turnRecords,
                                       executionPolicy: old.executionPolicy,
                                       ownerAgentID: old.ownerAgentID,
                                       permissionGrants: old.permissionGrants,
                                       chatPanel: old.chatPanel, workspace: old.workspace,
                                       selectedWorkspaceRunID: old.selectedWorkspaceRunID)
            try await storage.save(session: next)
            session.rename(title)
        }
    }

    /// Creates a persisted session without publishing a half-created result on storage failure.
    func createPersistedSession(title: String, modelReference: String? = nil) async throws -> AISession {
        await agent?.ensureReady()
        return try await lifecycleQueue.run { [self] in
            let snapshot = SessionSnapshot(id: generateSessionID(agentId: agent?.id ?? "unknown"),
                                           title: title, createdAt: Date(), updatedAt: Date(),
                                           messages: [], executionPolicy: agent?.buildMask().executionPolicy,
                                           ownerAgentID: agent?.id)
            let result = await materialize(snapshot)
            if let modelReference, !(await result.switchModel(reference: modelReference)) {
                throw SessionLifecycleError.invalid("Could not resolve model '\(modelReference)'.")
            }
            try await storage.save(session: result.toSnapshot())
            $sessions.mutate { $0[result.id] = result }
            notifyLifecycle(.created, sessionIDs: [result.id])
            return result
        }
    }

    /// Local full-fidelity concatenation in caller-specified source order; never invokes a model.
    public func mergeSessions(_ sourceIDs: [String], title: String = "Merged Chat") async throws -> AISession {
        await agent?.ensureReady()
        return try await lifecycleQueue.run { [self] in
            guard sourceIDs.count >= 2, Set(sourceIDs).count == sourceIDs.count else {
                throw SessionLifecycleError.invalid("source_session_ids must contain at least two distinct session IDs.")
            }
            var sources: [AISession] = []
            defer { sources.forEach { $0.lifecycle.resume() } }
            for id in sourceIDs {
                guard let source = session(id: id) else { throw SessionLifecycleError.notFound(id) }
                guard !source.isHistoryReadOnly else {
                    throw SessionLifecycleError.historyReadOnly
                }
                try source.lifecycle.suspend(source)
                sources.append(source)
            }
            let mergedID = generateSessionID(agentId: agent?.id ?? "unknown")
            var committed = false
            defer {
                if !committed {
                    try? ChatFile.removeFiles(for: mergedID)
                }
            }
            let snapshots = sources.map {
                $0.toSnapshot()
            }
            let merged = try SessionHistoryMerge.merge(snapshots, into: mergedID)
            let snapshot = SessionSnapshot(
                id: mergedID, title: title,
                createdAt: Date(), updatedAt: Date(), messages: merged.messages,
                metadata: ["mergedSourceSessionIDs": sourceIDs.joined(separator: ",")],
                turnRecords: merged.records,
                executionPolicy: agent?.buildMask().executionPolicy,
                ownerAgentID: agent?.id
            )
            let result = await materialize(snapshot)
            try await storage.save(session: result.toSnapshot())
            committed = true
            $sessions.mutate {
                $0[result.id] = result
            }
            notifyLifecycle(.merged, sessionIDs: [result.id] + sourceIDs)
            return result
        }
    }
}
