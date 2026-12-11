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

    private let file: URL
    private let scheduler: any AppReminderScheduler
    private var lastUpdate: Task<Set<UUID>, Error>?

    init(file: URL, scheduler: any AppReminderScheduler) {
        self.file = file
        self.scheduler = scheduler
    }

    public func plans() throws -> [AppReminderPlan] {
        do {
            return try JSONDecoder().decode([AppReminderPlan].self, from: Data(contentsOf: file))
                .sorted { left, right in
                    left.due < right.due
                }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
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
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "AppAgent.Reminders", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
