//
//  AISession+Workspace.swift
//  AppAgent
//
//  改本会话的对话面板档位和工作区数据。只改数据并落盘；界面由 UI 层观察
//  `uiState` 的对应 key，在这个会话是当前会话时应用。
//

import Foundation

/// While a user browses an older answer, the running tools continue editing their own value.
struct WorkspaceTransaction {
    let runID: UUID
    let openingPageRunID: UUID?
    var base: WorkspaceReference?
    var target: UUID
    var head: Int
    var previous: (content: SessionWorkspace, runID: UUID?)?
    // Nil while attached: the displayed value then includes live user interaction.
    var staged: SessionWorkspace?
    // Values created while previewing several selections are invisible outside this run.
    var cache: [String: String?] = [:]
    var pending: Set<String> = []
    var invalidated = false
    var detached = false
    var explicitTarget = false
    var changed = false
    var hasWorkspaceContent = false
    var keepHidden = false
}

/// A native slot can synchronously save state while unbinding. Identify its original window
/// so a late write cannot land in the answer that just replaced it.
private struct WorkspaceBinding: Sendable {
    let session: ObjectIdentifier
    let generation: UUID
    let runID: UUID?
    var document: (@MainActor @Sendable () -> NSObject?)?
    @TaskLocal static var current: WorkspaceBinding?
}

extension AISession {

    private var bindingGeneration: UUID {
        workspaceLock.lock()
        defer { workspaceLock.unlock() }
        return workspaceBindingGeneration
    }

    public func workspaceVersion(_ ref: WorkspaceReference) -> SessionWorkspace? {
        workspaceLock.lock()
        defer { workspaceLock.unlock() }
        return workspaceStore.content(ref)
    }

    func workspaceWindowContents() -> (SessionWorkspace, UUID?, UUID?, UUID) {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        let preview = workspaceDraft.flatMap { $0.runID == selectedWorkspaceRunID ? $0.target : nil }
        return (displayedWorkspace, selectedWorkspaceRunID, preview ?? workspaceStore.selection?.workspaceID, workspaceBindingGeneration)
    }

    func withWorkspaceBinding<T>(_ runID: UUID?, perform: () throws -> T) rethrows -> T {
        let binding = WorkspaceBinding(session: ObjectIdentifier(self), generation: bindingGeneration, runID: runID)
        return try WorkspaceBinding.$current.withValue(binding) {
            try AIAgentTurnRecord.$executingRunID.withValue(nil, operation: perform)
        }
    }

    /// Opaque identity for document-scoped host state. Never supplied by page arguments.
    /// Read again after suspension. A cancelled or superseded action has no document.
    @MainActor public var workspaceActionDocument: NSObject? {
        guard let binding = WorkspaceBinding.current, binding.session == ObjectIdentifier(self),
              binding.generation == bindingGeneration, !Task.isCancelled else { return nil }
        return binding.document?()
    }

    @MainActor
    func withWorkspacePageAction(_ runID: UUID?, document: (@MainActor @Sendable () -> NSObject?)? = nil,
                                 perform: @MainActor () async -> Tool.Output) async -> Tool.Output {
        let binding = WorkspaceBinding(session: ObjectIdentifier(self), generation: bindingGeneration, runID: runID,
                                       document: document)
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

    /// Set a target once, before building any content. Selection is not changed by a failed create.
    func prepareWorkspace(_ operation: String, turn: Int? = nil, version: String? = nil, title: String? = nil) throws {
        workspaceLock.lock()
        defer { workspaceLock.unlock() }
        guard var draft = workspaceDraft, draft.runID == AIAgentTurnRecord.executingRunID,
              !Task.isCancelled, !draft.changed, !draft.hasWorkspaceContent, !draft.explicitTarget else {
            throw SessionWorkspaceError("Choose the workspace before writing")
        }
        var value = workspace
        draft.explicitTarget = true
        if turn != nil || version != nil {
            let ref = turn.flatMap { turnRecord(turnID: $0)?.workspaceReference }
                ?? workspaceStore.references.first { $0.key == version }
            guard let ref, let source = ref == workspaceStore.selection && !draft.detached
                    ? displayedWorkspace : workspaceStore.content(ref) else {
                throw SessionWorkspaceError("Unknown workspace version")
            }
            value = source
            draft.base = ref
        }
        if operation == "open" {
            guard let base = draft.base, turn != nil || version != nil else { throw SessionWorkspaceError("open requires a version or turn") }
            draft.target = base.workspaceID
            draft.head = workspaceStore.latest(draft.target)
            draft.hasWorkspaceContent = true
        } else {
            if operation == "create" {
                guard (title?.utf8.count ?? 0) <= SessionWorkspaceLimits.maximumTitleBytes else {
                    throw SessionWorkspaceError("Title too long")
                }
                value = SessionWorkspace(title: title ?? "")
            } else if operation != "duplicate" || !value.hasContent {
                throw SessionWorkspaceError("No workspace to duplicate")
            }
            draft.base = nil
            draft.target = UUID()
            draft.head = -1
            draft.hasWorkspaceContent = value.hasContent
        }
        value.togglePosition = displayedWorkspace.togglePosition
        value.isShown = displayedWorkspace.isShown
        draft.staged = value
        workspaceDraft = draft
    }

    // Only a validated foreground show request may attach an explicitly opened draft.
    // Background reads and writes keep their original target, even after a manual selection.
    func previewPreparedWorkspace() {
        workspaceLock.lock()
        guard var draft = workspaceDraft, draft.explicitTarget, !draft.detached, !draft.invalidated,
              draft.runID == AIAgentTurnRecord.executingRunID, draft.previous == nil,
              !Task.isCancelled, let next = draft.staged, next.hasContent else {
            workspaceLock.unlock()
            return
        }
        workspaceStore.remember(displayedWorkspace)
        draft.previous = (displayedWorkspace, selectedWorkspaceRunID)
        draft.staged = nil
        workspaceDraft = draft
        workspaceBindingGeneration = UUID()
        selectedWorkspaceRunID = draft.runID
        displayedWorkspace = next
        workspaceLock.unlock()
        workspaceDidChange()
    }

    func workspaceCatalog() -> JSONValue {
        workspaceLock.lock()
        defer { workspaceLock.unlock() }
        var turns: [WorkspaceReference: Int] = [:]
        for record in turnRecords.values {
            if let ref = record.workspaceReference { turns[ref] = max(turns[ref] ?? 0, record.turnID) }
        }
        let entries = workspaceStore.references.sorted {
            if $0.workspaceID == $1.workspaceID { return $0.revision > $1.revision }
            return $0.key < $1.key
        }.map { ref -> JSONValue in
            var row: [String: JSONValue] = [
                "title": .string(String((workspaceStore.items[ref.workspaceID]?.state.title ?? "").prefix(80))),
                "version": .string(ref.key), "selected": .bool(ref == workspaceStore.selection)
            ]
            if let turn = turns[ref] { row["turn"] = .number(Double(turn)) }
            return .object(row)
        }
        return .array(entries)
    }

    /// Required producers mark their output pending before work and ready only after validation.
    /// A retry of the same producer can resolve its own failure.
    public func setWorkspaceRequirement(_ name: String, fulfilled: Bool) {
        workspaceLock.lock()
        defer { workspaceLock.unlock() }
        guard let run = AIAgentTurnRecord.executingRunID, workspaceDraft?.runID == run else { return }
        if fulfilled { workspaceDraft?.pending.remove(name) }
        else { workspaceDraft?.pending.insert(name) }
    }

    /// 改本会话的工作区：改完整体校验，超限或 `change` 抛错就整笔不改。返回改后的数据。
    @discardableResult
    public func updateWorkspace(replacesResult: Bool = false, writing dataKeys: Set<String> = [],
                                _ change: (inout SessionWorkspace) throws -> Void) throws -> SessionWorkspace {
        workspaceLock.lock()
        do {
            if let binding = WorkspaceBinding.current, binding.session == ObjectIdentifier(self),
               (binding.runID != selectedWorkspaceRunID || binding.generation != workspaceBindingGeneration || Task.isCancelled) {
                throw SessionWorkspaceError("workspace display has changed")
            }
            let runID = AIAgentTurnRecord.executingRunID
            if let runID, workspaceDraft?.runID != runID || Task.isCancelled {
                throw SessionWorkspaceError("workspace run is no longer active")
            }
            if let draft = workspaceDraft, runID != nil, draft.invalidated || workspaceStore.latest(draft.target) != draft.head {
                throw SessionWorkspaceError("workspace revision changed")
            }
            let original = workspace
            var next = original
            try change(&next)
            let editingDraft = runID != nil || (workspaceDraft != nil && selectedWorkspaceRunID == workspaceDraft?.runID)
            let target = editingDraft ? workspaceDraft?.target : workspaceStore.selection?.workspaceID
            let item = target.flatMap { workspaceStore.items[$0] }
            if next.stateSchema != original.stateSchema || next.shared != original.shared {
                if next.stateSchema != original.stateSchema, let item {
                    next.shared = item.state.shared.merging(next.shared) { _, new in new }
                }
                next.resolveFields()
            }
            if next.cacheKeys != original.cacheKeys || next.shared != original.shared {
                next.resolveData(from: item?.data, previous: original, written: dataKeys,
                                 staged: editingDraft ? workspaceDraft?.cache ?? [:] : [:])
            }
            if original.h5.files != next.h5.files && original.documentKind == next.documentKind {
                next.documentKind = nil
            }
            if let violation = SessionWorkspaceLimits.violation(in: next) {
                throw SessionWorkspaceError(violation)
            }
            let changed = next != original
            let detached = runID != nil && workspaceDraft?.detached == true
            let editsContent = next.h5 != original.h5 || next.data != original.data
                || next.slots != original.slots || next.title != original.title
                || next.shared != original.shared || next.local != original.local
                || WorkspaceTemplate(next) != WorkspaceTemplate(original)
            let pending = runID != nil && selectedWorkspaceRunID != runID &&
                (!next.hasContent || (workspaceDraft?.staged != nil && !editsContent))
            if changed {
                if editingDraft && next.data != original.data && !next.cacheKeys.isEmpty {
                    var cache = workspaceDraft?.cache ?? [:]
                    for name in next.cacheKeys.keys where next.data[name] != original.data[name] {
                        guard let address = next.cacheAddress(name) else { continue }
                        cache.updateValue(next.data[name], forKey: address)
                    }
                    let bytes = cache.reduce(0) { $0 + $1.key.utf8.count + ($1.value?.utf8.count ?? 0) + 64 }
                    guard bytes <= WorkspaceDataStore.capacity else { throw SessionWorkspaceError("Workspace preview cache full") }
                    workspaceDraft?.cache = cache
                }
                if runID == nil, let current = workspaceStore.selection, editsContent {
                    if selectedWorkspaceRunID == workspaceDraft?.runID, var previous = workspaceDraft?.previous,
                       workspaceDraft?.base == current {
                        // Merge only independent input changes into the rollback window.
                        let old = previous.content
                        previous.content.mergeInteractions(from: original, to: next)
                        previous.content.resolveData(from: item?.data, previous: old)
                        workspaceDraft?.previous = previous
                    } else if workspaceDraft == nil || workspaceDraft?.runID != selectedWorkspaceRunID {
                        if workspaceDraft?.target == current.workspaceID,
                           replacesResult || workspaceDraft?.detached == true {
                            workspaceDraft?.invalidated = true
                        }
                        if next.hasContent && WorkspaceTemplate(original) != WorkspaceTemplate(next) {
                            workspaceStore.selection = workspaceStore.publish(next, target: current.workspaceID, base: current)
                            selectedWorkspaceRunID = nil
                            workspaceBindingGeneration = UUID()
                        } else {
                            workspaceStore.remember(next)
                        }
                    }
                }
                if let runID, editsContent {
                    workspaceDraft?.changed = true
                    workspaceDraft?.hasWorkspaceContent = true
                    if !detached && !pending {
                        if workspaceDraft?.previous == nil {
                            workspaceStore.remember(displayedWorkspace)
                            workspaceDraft?.previous = (displayedWorkspace, selectedWorkspaceRunID)
                            workspaceBindingGeneration = UUID()
                        }
                        workspaceDraft?.staged = nil
                        selectedWorkspaceRunID = runID
                    }
                }
                if next.isShown != original.isShown, runID != nil || selectedWorkspaceRunID == workspaceDraft?.runID {
                    workspaceDraft?.keepHidden = !next.isShown
                }
                if detached || pending {
                    workspaceDraft?.staged = next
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
        return draft.runID == runID && selectedWorkspaceRunID == runID && !draft.detached
            && draft.hasWorkspaceContent && !draft.keepHidden
    }

    /// Whether the current operation targets the selected workspace, even before its first write.
    /// Check inside updateWorkspace for edits that must stop if the user selects another answer.
    public var isEditingDisplayedWorkspace: Bool {
        workspaceLock.lock()
        defer {
            workspaceLock.unlock()
        }
        guard let runID = AIAgentTurnRecord.executingRunID else {
            return true
        }
        return workspaceDraft?.runID == runID && workspaceDraft?.detached == false && workspaceDraft?.staged == nil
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
        guard let draft = workspaceDraft, draft.runID == runID, !draft.detached,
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
    func selectWorkspaceVersion(turnID: Int, runID: UUID) -> Bool {
        workspaceLock.lock()
        guard let record = turnRecord(turnID: turnID), record.runID == runID, record.outcome == .answered,
              let ref = record.workspaceReference, var content = workspaceStore.content(ref), content.hasContent,
              SessionWorkspaceLimits.violation(in: content) == nil else {
            workspaceLock.unlock()
            return false
        }
        if selectedWorkspaceRunID == runID && displayedWorkspace.hasContent {
            workspaceLock.unlock()
            return true
        }
        if let draft = workspaceDraft, draft.runID == selectedWorkspaceRunID, let previous = draft.previous {
            workspaceStore.remember(previous.content)
        } else {
            workspaceStore.remember(displayedWorkspace)
        }
        if let draft = workspaceDraft, !draft.detached {
            workspaceDraft?.staged = draft.staged ?? displayedWorkspace
            workspaceDraft?.detached = true
        }
        content = workspaceStore.content(ref) ?? content
        workspaceStore.selection = ref
        workspaceBindingGeneration = UUID()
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

private extension SessionWorkspace {
    mutating func mergeInteractions(from old: Self, to next: Self) {
        func merge<T: Equatable>(_ old: [String: T], _ next: [String: T], into target: inout [String: T]) {
            for key in Set(old.keys).union(next.keys) where old[key] != next[key] {
                target[key] = next[key]
            }
        }
        merge(old.shared, next.shared, into: &shared)
        resolveFields()
        merge(old.local, next.local, into: &local)
        if h5.files == old.h5.files { merge(old.h5.state, next.h5.state, into: &h5.state) }
        for (name, slot) in next.slots {
            guard var saved = slots[name], let before = old.slots[name] else { continue }
            merge(before.state, slot.state, into: &saved.state)
            slots[name] = saved
        }
    }
}
