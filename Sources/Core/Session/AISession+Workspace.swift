//
//  AISession+Workspace.swift
//  AppAgent
//
//  改本会话的对话面板档位和工作区数据。只改数据并落盘；界面由 UI 层观察
//  `uiState` 的对应 key，在这个会话是当前会话时应用。
//

import Foundation

public struct SessionWorkspaceError: LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// While a user browses an older answer, the running tools continue editing their own value.
struct WorkspaceTurnDraft {
    let runID: UUID
    var mode: WorkspaceMode?
    var previous: (content: SessionWorkspace, runID: UUID?)?
    var pending: SessionWorkspace?
    var detached: SessionWorkspace?
    var hasWorkspaceContent = false
    let openingPageRunID: UUID?
    var keepHidden = false
}

/// A native slot can synchronously save state while unbinding. Identify its original window
/// so a late write cannot land in the answer that just replaced it.
private struct WorkspaceBinding: Sendable {
    let session: ObjectIdentifier
    let runID: UUID?
    @TaskLocal static var current: WorkspaceBinding?
}

extension AISession {

    func workspaceWindowContents() -> (SessionWorkspace, UUID?) {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        return (displayedWorkspace, selectedWorkspaceRunID)
    }

    func withWorkspaceBinding<T>(_ runID: UUID?, perform: () throws -> T) rethrows -> T {
        let binding = WorkspaceBinding(session: ObjectIdentifier(self), runID: runID)
        return try WorkspaceBinding.$current.withValue(binding) {
            try AIAgentTurnRecord.$executingRunID.withValue(nil, operation: perform)
        }
    }

    @MainActor
    func withWorkspacePageAction(_ runID: UUID?, perform: @MainActor () async -> Tool.Output) async -> Tool.Output {
        let binding = WorkspaceBinding(session: ObjectIdentifier(self), runID: runID)
        return await WorkspaceBinding.$current.withValue(binding) {
            await AIAgentTurnRecord.$executingRunID.withValue(nil, operation: perform)
        }
    }

    /// `uiState.onChange` 在对话面板档位变化时带的 key。
    public static let chatPanelChangedKey = "chatPanel"

    /// 工作区数据变了（不论是不是当前会话）。object 为该 AISession。界面和宿主状态都听它。
    public static let workspaceDidChangeNotification = Notification.Name("AISessionWorkspaceDidChange")

    /// Transient native slot event on the main thread. Filter by the owning session (object).
    /// userInfo contains slot (String), name (String), and payload (JSONValue).
    public static let workspaceSlotEventNotification = Notification.Name("AISessionWorkspaceSlotEvent")

    public func setChatPanel(_ panel: SessionChatPanel) {
        guard panel != chatPanel else {
            return
        }
        chatPanel = panel
        uiState.set(Self.chatPanelChangedKey, value: panel.rawValue)
        persistSoon()
    }

    /// 业务内容与交互配置独立合并；nil 删除键，不改变插槽显隐。
    public func updateSlotContent(_ changes: [String: String?], slot name: String) throws {
        try updateWorkspace { workspace in
            var slot = workspace.slots[name] ?? SessionWorkspace.Slot()
            for (key, value) in changes {
                slot.content[key] = value
            }
            workspace.slots[name] = slot
        }
    }

    public func updateSlotState(_ changes: [String: String?], slot name: String) throws {
        try updateWorkspace { workspace in
            var slot = workspace.slots[name] ?? SessionWorkspace.Slot()
            for (key, value) in changes {
                slot.state[key] = value
            }
            workspace.slots[name] = slot
        }
    }

    public func slotContent(slot name: String) -> [String: String] {
        workspace.slots[name]?.content ?? [:]
    }

    public func slotState(slot name: String) -> [String: String] {
        workspace.slots[name]?.state ?? [:]
    }

    public func updateH5State(_ changes: [String: String?]) throws {
        try updateWorkspace { workspace in
            for (key, value) in changes {
                workspace.h5.state[key] = value
            }
        }
    }

    /// 改本会话的工作区：改完整体校验，超限或 `change` 抛错就整笔不改。返回改后的数据。
    @discardableResult
    public func updateWorkspace(_ change: (inout SessionWorkspace) throws -> Void) throws -> SessionWorkspace {
        workspaceLock.lock()
        do {
            if let binding = WorkspaceBinding.current, binding.session == ObjectIdentifier(self),
               (binding.runID != selectedWorkspaceRunID || Task.isCancelled) {
                throw SessionWorkspaceError("workspace display has changed")
            }
            let runID = AIAgentTurnRecord.executingRunID
            if let runID, workspaceDraft?.runID != runID || Task.isCancelled {
                throw SessionWorkspaceError("workspace run is no longer active")
            }
            let original = workspace
            var next = original
            try change(&next)
            if let violation = SessionWorkspaceLimits.violation(in: next) {
                throw SessionWorkspaceError(violation)
            }
            let changed = next != original
            let detached = runID != nil && workspaceDraft?.detached != nil

            // Stage incomplete data without unmounting the last usable result.
            let pending = runID != nil && !detached && selectedWorkspaceRunID != runID && !next.hasContent
                && (workspaceDraft?.mode ?? WorkspaceMode.current) == .new
            if changed {
                if let runID, next.h5 != original.h5 || next.slots != original.slots || next.title != original.title {
                    if workspaceDraft?.mode == nil {
                        workspaceDraft?.mode = WorkspaceMode.current
                    }
                    workspaceDraft?.hasWorkspaceContent = true

                    if !detached && !pending {
                        if workspaceDraft?.previous == nil {
                            workspaceDraft?.previous = (displayedWorkspace, selectedWorkspaceRunID)
                        }
                        workspaceDraft?.pending = nil
                        selectedWorkspaceRunID = runID
                    }
                }
                if next.isShown != original.isShown, runID != nil || selectedWorkspaceRunID == workspaceDraft?.runID {
                    workspaceDraft?.keepHidden = !next.isShown
                }
                if detached {
                    workspaceDraft?.detached = next
                } else if pending {
                    workspaceDraft?.pending = next
                } else {
                    displayedWorkspace = next
                }
            }
            workspaceLock.unlock()
            if changed && !detached && !pending {
                workspaceDidChange()
            }
            return next
        } catch {
            workspaceLock.unlock()
            throw error
        }
    }

    /// True only when this tool's own result is still selected. A host may yield its preview after opening a page.
    public var isCurrentWorkspaceResultSelected: Bool {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        guard let runID = AIAgentTurnRecord.executingRunID, let draft = workspaceDraft else {
            return false
        }
        return draft.runID == runID && selectedWorkspaceRunID == runID && draft.detached == nil
            && draft.hasWorkspaceContent && !draft.keepHidden
    }

    var isEditingDisplayedWorkspace: Bool {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        guard let runID = AIAgentTurnRecord.executingRunID else {
            return true
        }
        return workspaceDraft?.runID == runID && workspaceDraft?.detached == nil && workspaceDraft?.pending == nil
    }

    func setWorkspaceVisibilityPreference(_ shown: Bool) {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        if let runID = AIAgentTurnRecord.executingRunID, workspaceDraft?.runID == runID {
            workspaceDraft?.keepHidden = !shown
        }
    }

    /// The opening page may carry this run's status until the first visible write.
    /// This exception never grants write access. A history selection detaches the draft for good.
    func workspaceProgressRecord(runID: UUID, pageID: UUID) -> AIAgentTurnRecord? {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        guard let draft = workspaceDraft, draft.runID == runID, draft.detached == nil,
              let record = turnRecord(turnID: currentTurnID), record.runID == runID,
              !record.isFinished, record.stage != .finished else {
            return nil
        }
        if pageID == runID, selectedWorkspaceRunID == runID {
            return record
        }
        guard pageID == draft.openingPageRunID else {
            return nil
        }
        if selectedWorkspaceRunID == pageID, draft.previous == nil {
            return record
        }
        // The main-thread page rebind can trail the first write by one notification.
        return selectedWorkspaceRunID == runID && draft.previous?.runID == pageID ? record : nil
    }

    func offerWorkspaceForCurrentTurn(preserveHidden: Bool = false) -> Bool {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        guard let runID = AIAgentTurnRecord.executingRunID, workspaceDraft?.runID == runID,
              !Task.isCancelled, workspace.hasContent else {
            return false
        }
        // Answer publication otherwise reveals attached content at the end of the turn.
        if preserveHidden && !workspace.isShown {
            workspaceDraft?.keepHidden = true
        }
        workspaceDraft?.hasWorkspaceContent = true
        return true
    }

    /// Fill the session window with this answer while preserving the user's visibility and dock position.
    @discardableResult
    func selectWorkspaceSnapshot(turnID: Int, runID: UUID) -> Bool {
        workspaceLock.lock()
        guard let record = turnRecord(turnID: turnID), record.runID == runID, record.outcome == .answered,
              var content = record.workspaceSnapshot, content.hasContent,
              SessionWorkspaceLimits.violation(in: content) == nil else {
            workspaceLock.unlock()
            return false
        }
        if selectedWorkspaceRunID == runID && displayedWorkspace.hasContent {
            workspaceLock.unlock()
            return true
        }
        if workspaceDraft != nil && workspaceDraft?.detached == nil {
            let current = workspaceDraft?.pending ?? displayedWorkspace
            workspaceDraft?.detached = current
            workspaceDraft?.pending = nil
        }
        content.togglePosition = displayedWorkspace.togglePosition
        content.isShown = displayedWorkspace.isShown
        displayedWorkspace = content
        selectedWorkspaceRunID = runID
        workspaceLock.unlock()
        workspaceDidChange()
        return true
    }

    func workspaceDidChange() {
        persistSoon()
        NotificationCenter.default.post(name: Self.workspaceDidChangeNotification, object: self)
    }

    /// 界面数据（面板、工作区）不走一轮结束时的自动保存，改完就存。页面 setState、插槽回写可能很密，
    /// 一个窗口内的多次改动合并成一次整份保存；清掉排队标记后再取快照，之后的改动会再排一次，不会漏存。
    private func persistSoon() {
        guard !isHistoryReadOnly, let manager = agentMask?.agent?.sessionManager else {
            return
        }
        let shouldSchedule = $interfaceSavePending.mutate { pending -> Bool in
            guard !pending else {
                return false
            }
            pending = true
            return true
        }
        guard shouldSchedule else {
            return
        }
        let session = self
        Task {
            try? await Task.sleep(nanoseconds: Self.interfaceSaveDelay)
            session.interfaceSavePending = false
            // 清标记在 save 之前：saving 期间的新写入必须还能另排一次保存。
            // 每次重试都让 manager 在串行队列里取最新快照，不捕获旧快照。
            for attempt in 0...3 {
                do {
                    try await manager.saveSession(session)
                    return
                } catch SessionLifecycleError.inactive {
                    // 归档/替换后的旧对象不再有保存资格，这是正常生命周期，不重试。
                    return
                } catch {
                    if attempt == 3 {
                        Logger.error("AISession", "interface save failed after 3 retries: session=\(session.id), error=\(error)")
                        return
                    }
                    Logger.warning("AISession", "interface save failed; retry \(attempt + 1)/3: session=\(session.id), error=\(error)")
                    try? await Task.sleep(nanoseconds: Self.interfaceSaveDelay << attempt)
                }
            }
        }
    }

    private static let interfaceSaveDelay: UInt64 = 300_000_000
}
