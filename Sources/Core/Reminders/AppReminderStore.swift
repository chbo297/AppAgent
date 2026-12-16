import Foundation

@MainActor
protocol AppReminderScheduler {
    func reconcile(_ plans: [AppReminderPlan], askPermission: Bool) async throws -> Set<UUID>
}

@MainActor
public final class AppReminderStore {
    public static let didChange = Notification.Name("AppAgent.reminders.changed")
    public var notificationSummary: ((AppReminderPlan) -> AppReminderSummary?)?

    func notificationText(for plan: AppReminderPlan, at alert: Date) -> AppReminderNotificationText {
        AppReminderNotificationText(plan: plan, alert: alert, summary: notificationSummary?(plan))
    }

    // Atomic replacements can come from another store. Check the file identity before reusing a snapshot.
    private struct FileStamp: Equatable {
        let number: UInt64
        let modified: Date
        let size: UInt64

        init?(_ file: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard let number = attributes[.systemFileNumber] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else {
                return nil
            }
            self.number = number.uint64Value
            self.modified = modified
            self.size = size.uint64Value
        }
    }

    private var snapshot: (stamp: FileStamp?, plans: [AppReminderPlan])?
    private let file: URL
    private let scheduler: any AppReminderScheduler
    private var lastUpdate: Task<Set<UUID>, Error>?

    init(file: URL, scheduler: any AppReminderScheduler) {
        self.file = file
        self.scheduler = scheduler
    }

    public func plans() throws -> [AppReminderPlan] {
        do {
            let stamp = try FileStamp(file)
            if let stamp, let snapshot, stamp == snapshot.stamp {
                return snapshot.plans
            }
            let decoded = try JSONDecoder().decode([AppReminderPlan].self, from: Data(contentsOf: file))
            return cache(decoded, stamp: stamp)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            snapshot = nil
            return []
        }
    }

    @discardableResult
    private func cache(_ plans: [AppReminderPlan], stamp: FileStamp?) -> [AppReminderPlan] {
        let sorted = plans.sorted { left, right in
            left.due < right.due
        }
        snapshot = (stamp, sorted)
        return sorted
    }

    /// The plan is durable even when the user declines notifications. A stale editor cannot undo a cancellation.
    public func save(_ draft: AppReminderPlan, replacing original: AppReminderPlan?) async throws -> Bool {
        guard draft.completedAt == nil else {
            throw Self.failure("这条提醒已完成")
        }
        if let message = draft.validationError(at: Date()) {
            throw Self.failure(message)
        }
        var all = try plans()
        guard all.first(where: { plan in
            plan.id == draft.id
        }) == original else {
            throw Self.failure("这条提醒已变更，请重新打开")
        }
        var updated = draft
        updated.revision = UUID()
        all.removeAll { plan in
            plan.id == updated.id
        }
        all.append(updated)
        try persist(all)
        let scheduled = try await refresh(askPermission: true)
        guard try plans().contains(updated) else {
            throw Self.failure("这条提醒在排程期间已变更，请查看最新计划")
        }
        return scheduled.contains(updated.id)
    }

    public func complete(_ original: AppReminderPlan) async throws {
        var all = try plans()
        guard let index = all.firstIndex(of: original) else {
            throw Self.failure("这条提醒已变更，请重新打开")
        }
        all[index].completedAt = Date()
        all[index].revision = UUID()
        try persist(all)
        _ = try await refresh()
    }

    public func remove(_ original: AppReminderPlan) async throws {
        var all = try plans()
        guard let index = all.firstIndex(of: original) else {
            throw Self.failure("这条提醒已变更，请重新打开")
        }
        all.remove(at: index)
        try persist(all)
        _ = try await refresh()
    }

    /// Serialize system updates, including recovery after an interrupted save. Read the latest file after waiting.
    @discardableResult
    public func refresh(askPermission: Bool = false) async throws -> Set<UUID> {
        let previous = lastUpdate
        let update = Task {
            _ = await previous?.result
            return try await scheduler.reconcile(plans(), askPermission: askPermission)
        }
        lastUpdate = update
        return try await update.value
    }

    private func persist(_ all: [AppReminderPlan]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(all).write(to: file, options: .atomic)
        cache(all, stamp: try? FileStamp(file))
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "AppAgent.Reminders", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
