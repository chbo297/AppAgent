//
//  SessionStorage.swift
//  AppAgent
//

import Foundation

// MARK: - AISession Storage Protocol

/// Abstraction for session persistence.
public protocol SessionStorage: Sendable {
    func save(session: SessionSnapshot) async throws
    func load(id: String) async throws -> SessionSnapshot?
    func loadAll() async throws -> [SessionSnapshot]
    func delete(id: String) async throws
    /// Must commit a recoverable archive, never fall back to permanent deletion.
    func archive(session: SessionSnapshot) async throws
    func loadArchived() async throws -> [SessionSnapshot]
    func restoreArchived(id: String) async throws -> SessionSnapshot
    /// Trusted manual UI only.
    func purgeArchived(id: String) async throws
}

public extension SessionStorage {
    func archive(session: SessionSnapshot) async throws { throw SessionLifecycleError.unsupported }
    func loadArchived() async throws -> [SessionSnapshot] { throw SessionLifecycleError.unsupported }
    func restoreArchived(id: String) async throws -> SessionSnapshot { throw SessionLifecycleError.unsupported }
    func purgeArchived(id: String) async throws { throw SessionLifecycleError.unsupported }
}

/// A repository that resumes cleanup of independent chat files after a committed purge.
protocol DurableChatFilePurgeStorage: SessionStorage {
}

/// Storage that can validate the target's owner and commit a Trash operation in one transaction.
protocol OwnedSessionArchiveStorage: SessionStorage {
    func restoreArchived(id: String, ownerID: String?) async throws -> SessionSnapshot
    func purgeArchived(id: String, ownerID: String?) async throws
}

/// A serializable snapshot of a session for persistence.
/// Uses AIAgentMessage directly (which is Codable) for full-fidelity round-trip persistence
/// including tool calls and tool results.
public struct SessionSnapshot: Sendable, Codable {
    /// 兼容扩展沿用原版本。只有新旧读写无法安全往返时才递增。
    public static let currentFormatVersion = 4

    /// 缺失或无效的版本为 nil。
    public let formatVersion: Int?

    /// 读取时确定，不写入会话文件。
    public enum RecoveryState: Sendable, Equatable {
        case complete
        case partialWorkspace
        case chatOnly

        var isReadOnly: Bool {
            self != .complete
        }
    }

    public let recoveryState: RecoveryState

    public var isHistoryReadOnly: Bool {
        recoveryState.isReadOnly
    }

    public let id: String
    public let title: String
    public let createdAt: Date
    public let updatedAt: Date
    public let messages: [AIAgentMessage]
    public let metadata: [String: String]?
    /// 每一轮的阶段与终局。
    public let turnRecords: [AIAgentTurnRecord]?
    /// Execution policy captured when the session was persisted.
    public let executionPolicy: AIAgentExecutionPolicy?
    public private(set) var archivedAt: Date?
    public let ownerAgentID: String?
    /// 「在本会话中允许」的权限 id。
    public let permissionGrants: [String]?

    /// 对话面板档位。
    public let chatPanel: SessionChatPanel?

    /// 工作区数据。
    public let workspaceStore: WorkspaceStore
    private let unversionedWindow: SessionWorkspace?
    public var workspace: SessionWorkspace? {
        workspaceStore.selection.flatMap(workspaceStore.content) ?? unversionedWindow
    }
    public let selectedWorkspaceRunID: UUID?

    private enum CodingKeys: String, CodingKey {
        case formatVersion, id, title, createdAt, updatedAt, messages, metadata, turnRecords, executionPolicy
        case archivedAt, ownerAgentID, permissionGrants, chatPanel, unversionedWindow = "workspace", selectedWorkspaceRunID, workspaceStore
    }

    public init(id: String, title: String, createdAt: Date, updatedAt: Date,
                messages: [AIAgentMessage], metadata: [String: String]? = nil,
                turnRecords: [AIAgentTurnRecord]? = nil,
                executionPolicy: AIAgentExecutionPolicy? = nil,
                archivedAt: Date? = nil, ownerAgentID: String? = nil,
                permissionGrants: [String]? = nil,
                chatPanel: SessionChatPanel? = nil,
                workspace: SessionWorkspace? = nil, selectedWorkspaceRunID: UUID? = nil,
                workspaceStore: WorkspaceStore = .init(), recoveryState: RecoveryState = .complete) {
        self.formatVersion = Self.currentFormatVersion
        self.recoveryState = recoveryState
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messages = messages
        self.metadata = metadata
        self.turnRecords = turnRecords
        self.executionPolicy = executionPolicy
        self.archivedAt = archivedAt
        self.ownerAgentID = ownerAgentID
        self.permissionGrants = permissionGrants
        self.chatPanel = chatPanel
        var store = workspaceStore
        if let workspace { store.remember(workspace) }
        self.workspaceStore = store
        self.unversionedWindow = store.selection == nil ? workspace : nil
        self.selectedWorkspaceRunID = selectedWorkspaceRunID
    }

    /// 可选的补充数据解码失败时保留聊天。无法读取已写入的执行策略时按只读恢复。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let version = try? container.decode(Int.self, forKey: .formatVersion), version >= 0 {
            self.formatVersion = version
        } else {
            self.formatVersion = nil
        }
        self.id = try container.decode(String.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let decodedMessages = try? container.decode([SnapshotMessage].self, forKey: .messages)
        self.messages = decodedMessages?.compactMap(\.value) ?? []
        self.metadata = try? container.decodeIfPresent([String: String].self, forKey: .metadata)
        let decodedRecords = try? container.decodeIfPresent([SnapshotEntry<AIAgentTurnRecord>].self, forKey: .turnRecords)
        self.turnRecords = decodedRecords?.compactMap(\.value)
        let unreadableRecords = container.contains(.turnRecords) && (try? container.decodeNil(forKey: .turnRecords)) == false
            && (decodedRecords == nil || decodedRecords?.contains(where: {
                $0.value == nil
            }) == true)
        let unreadableHistory = formatVersion != Self.currentFormatVersion || decodedMessages == nil
            || decodedMessages?.contains(where: \.recovered) == true || unreadableRecords
        if container.contains(.executionPolicy) {
            self.executionPolicy = (try? container.decode(AIAgentExecutionPolicy.self, forKey: .executionPolicy))
                ?? AIAgentExecutionPolicy(toolMutationPolicy: .readOnly)
        } else {
            self.executionPolicy = nil
        }
        self.archivedAt = try container.decodeIfPresent(Date.self, forKey: .archivedAt)
        self.ownerAgentID = try container.decodeIfPresent(String.self, forKey: .ownerAgentID)
        self.permissionGrants = try? container.decodeIfPresent([String].self, forKey: .permissionGrants)
        self.chatPanel = try? container.decodeIfPresent(SessionChatPanel.self, forKey: .chatPanel)
        self.selectedWorkspaceRunID = try? container.decodeIfPresent(UUID.self, forKey: .selectedWorkspaceRunID)
        let decodedWorkspace = try? container.decodeIfPresent(SessionWorkspace.self, forKey: .unversionedWindow)
        self.unversionedWindow = decodedWorkspace
        let store = try? container.decodeIfPresent(WorkspaceStore.self, forKey: .workspaceStore)
        workspaceStore = store ?? WorkspaceStore()

        if unreadableHistory {
            recoveryState = .chatOnly
            return
        }

        func lostWorkspaceData(_ workspace: SessionWorkspace) -> Bool {
            workspace.recoveredSlots || SessionWorkspaceLimits.violation(in: workspace) != nil
        }
        let unreadableWorkspace = container.contains(.unversionedWindow) && (try? container.decodeNil(forKey: .unversionedWindow)) == false
            && (decodedWorkspace.map(lostWorkspaceData) ?? true)
        let unreadableSnapshot = (container.contains(.workspaceStore) && store == nil)
            || workspaceStore.references.lazy.compactMap(workspaceStore.content).contains(where: lostWorkspaceData)
            || turnRecords?.lazy.compactMap(\.workspaceReference).contains { ref in
                store?.items[ref.workspaceID]?.versions.indices.contains(ref.revision) != true
            } == true
        recoveryState = unreadableWorkspace || unreadableSnapshot ? .partialWorkspace : .complete
    }

    func withArchivedAt(_ date: Date?) -> SessionSnapshot {
        var snapshot = self
        snapshot.archivedAt = date
        return snapshot
    }

    func belongs(to agentID: String?) -> Bool {
        ownerAgentID == agentID
    }
}

// MARK: - In-Memory Storage (for testing)

/// Simple in-memory storage implementation.
public actor InMemorySessionStorage: SessionStorage {
    private var sessions: [String: SessionSnapshot] = [:]
    private var archived: [String: SessionSnapshot] = [:]
    private var purged: Set<String> = []

    public init() {}

    public func save(session: SessionSnapshot) throws {
        guard !session.isHistoryReadOnly else {
            throw SessionLifecycleError.historyReadOnly
        }
        guard archived[session.id] == nil, !purged.contains(session.id) else {
            throw SessionLifecycleError.inactive(session.id)
        }
        sessions[session.id] = session.withArchivedAt(nil)
    }

    public func load(id: String) throws -> SessionSnapshot? {
        sessions[id]
    }

    public func loadAll() throws -> [SessionSnapshot] {
        Array(sessions.values)
    }

    public func delete(id: String) throws {
        guard let snapshot = sessions[id] else { throw SessionLifecycleError.notFound(id) }
        try archiveSnapshot(snapshot)
    }

    private func archiveSnapshot(_ session: SessionSnapshot) throws {
        guard !session.isHistoryReadOnly else {
            throw SessionLifecycleError.historyReadOnly
        }
        guard archived[session.id] == nil, !purged.contains(session.id) else {
            throw SessionLifecycleError.inactive(session.id)
        }
        archived[session.id] = session.withArchivedAt(Date())
        sessions.removeValue(forKey: session.id)
    }

    public func archive(session: SessionSnapshot) async throws {
        try archiveSnapshot(session)
    }

    public func loadArchived() async throws -> [SessionSnapshot] { Array(archived.values) }

    public func restoreArchived(id: String) async throws -> SessionSnapshot {
        guard sessions[id] == nil else { throw SessionLifecycleError.conflict(id) }
        guard let snapshot = archived[id] else { throw SessionLifecycleError.notFound(id) }
        let restored = snapshot.withArchivedAt(nil)
        sessions[id] = restored
        archived.removeValue(forKey: id)
        return restored
    }

    public func purgeArchived(id: String) async throws {
        guard sessions[id] == nil else { throw SessionLifecycleError.conflict(id) }
        guard archived[id] != nil else { throw SessionLifecycleError.notFound(id) }
        purged.insert(id)
        archived.removeValue(forKey: id)
    }
}

// MARK: - File-Based Storage

/// File-based session storage using JSON files. Recoverable snapshots can be
/// browsed read-only, and unreadable files are skipped when listing a directory.
public actor FileSessionStorage: SessionStorage, DurableChatFilePurgeStorage, OwnedSessionArchiveStorage {
    private let directory: URL
    private let removeChatFiles: @Sendable (String) throws -> Void
    // A nonempty marker means cleanup is pending. This replaces any session payload
    // before clearing attachments, so an attachment error cannot retain chat text.
    private static let pendingPurge = Data([1])
    // File operations are synchronous and short. Share a lock across instances, because two
    // storage actors may point at the same repository (including symlink aliases).
    // Recursive only for delete -> load/archive; no suspension occurs while this is held.
    private static let repositoryLock = NSRecursiveLock()

    private func transaction<T>(_ body: () throws -> T) rethrows -> T {
        Self.repositoryLock.lock()
        defer { Self.repositoryLock.unlock() }
        return try body()
    }

    public init(directory: URL? = nil) {
        self.init(directory: directory, removeChatFiles: ChatFile.removeFiles(for:))
    }

    init(directory: URL?, removeChatFiles: @escaping @Sendable (String) throws -> Void) {
        self.removeChatFiles = removeChatFiles
        if let directory {
            self.directory = directory
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.directory = docs.appendingPathComponent("AppAgent/sessions", isDirectory: true)
        }
        SessionRepositoryProtection.register(directory: self.directory)
        // Creation errors are reported by the first operation, not hidden by a throwing-free init.
    }

    public func save(session: SessionSnapshot) throws {
        try transaction {
            let url = try fileURL(session.id, in: directory)
            guard !exists(try fileURL(session.id, in: trash)),
                  !exists(try tombstone(session.id)) else {
                throw SessionLifecycleError.inactive(session.id)
            }
            try write(session.withArchivedAt(nil), to: url)
        }
    }

    private var trash: URL { directory.appendingPathComponent("trash", isDirectory: true) }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func fileURL(_ id: String, in root: URL) throws -> URL {
        guard !id.isEmpty, id != ".", id != "..",
              !id.contains("/"), !id.contains("\\"), !id.contains("\0") else {
            throw SessionLifecycleError.invalid("Invalid session ID.")
        }
        return root.appendingPathComponent("\(id).json")
    }

    private func tombstone(_ id: String) throws -> URL {
        try fileURL(id, in: trash).appendingPathExtension("purged")
    }

    private func write(_ session: SessionSnapshot, to url: URL) throws {
        guard !session.isHistoryReadOnly else {
            throw SessionLifecycleError.historyReadOnly
        }
        if exists(url) {
            guard (try? read(url))?.isHistoryReadOnly == false else {
                throw SessionLifecycleError.historyReadOnly
            }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(session)
        try data.write(to: url, options: .atomic)
    }

    public func load(id: String) throws -> SessionSnapshot? {
        try transaction {
            let url = try fileURL(id, in: directory)
            guard exists(url) else { return nil }
            return try read(url).withArchivedAt(nil)
        }
    }

    private func read(_ url: URL) throws -> SessionSnapshot {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionSnapshot.self, from: data)
    }

    public func loadAll() throws -> [SessionSnapshot] {
        try transaction {
            do {
                finishInterruptedPurges(in: try files(in: trash))
            }
            catch {
                Logger.warning("FileSessionStorage", "Cannot check for interrupted purges: \(error)")
            }
            return try loadSnapshots(from: files(in: directory)).map {
                $0.withArchivedAt(nil)
            }
        }
    }

    private func files(in root: URL) throws -> [URL] {
        guard exists(root) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    }

    private func loadSnapshots(from files: [URL]) -> [SessionSnapshot] {
        var incompatible = 0
        var incomplete = 0
        defer {
            if incompatible + incomplete > 0 {
                Logger.warning("FileSessionStorage", "Read-only histories: incompatible format=\(incompatible), incomplete=\(incomplete)")
            }
        }
        return files.compactMap { url in
            guard url.pathExtension == "json" else { return nil }
            do {
                let snapshot = try read(url)
                if snapshot.isHistoryReadOnly {
                    if snapshot.formatVersion == SessionSnapshot.currentFormatVersion {
                        incomplete += 1
                    } else {
                        incompatible += 1
                    }
                }
                return snapshot
            }
            catch {
                Logger.warning("FileSessionStorage", "Cannot read \(url.lastPathComponent): \(error)")
                return nil
            }
        }
    }

    public func delete(id: String) throws {
        try transaction {
            guard let snapshot = try load(id: id) else { throw SessionLifecycleError.notFound(id) }
            try archiveSnapshot(snapshot)
        }
    }

    private func archiveSnapshot(_ session: SessionSnapshot) throws {
        try transaction {
            let active = try fileURL(session.id, in: directory)
            let destination = try fileURL(session.id, in: trash)
            guard !exists(destination), !exists(try tombstone(session.id)) else {
                throw SessionLifecycleError.inactive(session.id)
            }
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            // Persist the latest complete snapshot first. The rename is the commit point.
            // If it fails the active file remains readable; directory location determines lifecycle.
            try write(session.withArchivedAt(Date()), to: active)
            try FileManager.default.moveItem(at: active, to: destination)
        }
    }

    public func archive(session: SessionSnapshot) async throws {
        try archiveSnapshot(session)
    }

    public func loadArchived() async throws -> [SessionSnapshot] {
        try transaction {
            let archivedFiles = try files(in: trash)
            finishInterruptedPurges(in: archivedFiles)
            return loadSnapshots(from: archivedFiles)
        }
    }

    private func finishInterruptedPurges(in files: [URL]) {
        for marker in files where marker.pathExtension == "purged" && marker.deletingPathExtension().pathExtension == "json" {
            do {
                let values = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false,
                      let size = values.fileSize, size > 0 else {
                          continue
                      }
                try finishPurge(at: marker, size: size)
            } catch {
                Logger.warning("FileSessionStorage", "Cannot finish interrupted purge \(marker.lastPathComponent): \(error)")
            }
        }
    }

    private func finishPurge(at marker: URL, size: Int) throws {
        let id = marker.deletingPathExtension().deletingPathExtension().lastPathComponent
        if size != Self.pendingPurge.count {
            try Self.pendingPurge.write(to: marker, options: .atomic)
        }
        try removeChatFiles(id)
        try Data().write(to: marker, options: .atomic)
    }

    public func restoreArchived(id: String) async throws -> SessionSnapshot {
        try restoreArchive(id: id, access: .direct)
    }

    func restoreArchived(id: String, ownerID: String?) async throws -> SessionSnapshot {
        try restoreArchive(id: id, access: .owner(ownerID))
    }

    private func restoreArchive(id: String, access: ArchiveAccess) throws -> SessionSnapshot {
        try transaction {
            let active = try fileURL(id, in: directory)
            let source = try fileURL(id, in: trash)
            let hasActive = exists(active)
            if case .direct = access, hasActive {
                throw SessionLifecycleError.conflict(id)
            }
            let snapshot = try readArchive(id: id, source: source, access: access).withArchivedAt(nil)
            guard !hasActive else {
                throw SessionLifecycleError.conflict(id)
            }
            try FileManager.default.moveItem(at: source, to: active)
            return snapshot
        }
    }

    public func purgeArchived(id: String) async throws {
        try purgeArchive(id: id, access: .direct)
    }

    func purgeArchived(id: String, ownerID: String?) async throws {
        try purgeArchive(id: id, access: .owner(ownerID))
    }

    private func purgeArchive(id: String, access: ArchiveAccess) throws {
        try transaction {
            let hasActive = exists(try fileURL(id, in: directory))
            if case .direct = access, hasActive {
                throw SessionLifecycleError.conflict(id)
            }
            let source = try fileURL(id, in: trash)
            let marker = try tombstone(id)
            if case .owner = access {
                _ = try readArchive(id: id, source: source, access: access)
            } else {
                guard exists(source), !exists(marker) else {
                    throw SessionLifecycleError.notFound(id)
                }
            }
            guard !hasActive else {
                throw SessionLifecycleError.conflict(id)
            }
            // Rename to a non-session path commits the purge without a window in which save can revive it.
            try FileManager.default.moveItem(at: source, to: marker)
            do {
                try Self.pendingPurge.write(to: marker, options: .atomic)
            }
            catch {
                // Restore the archive when erasing the payload fails.
                try FileManager.default.moveItem(at: marker, to: source)
                throw error
            }
            do {
                try finishPurge(at: marker, size: Self.pendingPurge.count)
            }
            catch {
                // The payload was discarded. Keep the pending marker so the next
                // listing retries removal of independent files and can finish the purge.
                Logger.warning("FileSessionStorage", "Cannot finish purge \(marker.lastPathComponent): \(error)")
            }
        }
    }

    private enum ArchiveAccess {
        case direct
        case owner(String?)
    }

    /// Called while holding the repository lock through the subsequent move.
    private func readArchive(id: String, source: URL, access: ArchiveAccess) throws -> SessionSnapshot {
        guard exists(source), !exists(try tombstone(id)) else {
            throw SessionLifecycleError.notFound(id)
        }
        switch access {
        case .direct:
            let snapshot = try read(source)
            guard snapshot.id == id else {
                throw SessionLifecycleError.notFound(id)
            }
            return snapshot
        case .owner(let ownerID):
            guard let snapshot = try? read(source), snapshot.id == id, snapshot.belongs(to: ownerID) else {
                throw SessionLifecycleError.notFound(id)
            }
            return snapshot
        }
    }
}
