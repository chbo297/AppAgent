#if canImport(UIKit)
import Foundation
import UserNotifications

extension AppReminderStore {
    public static let shared = AppReminderStore(
        file: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppAgent/Reminders/plans.json"),
        scheduler: AppReminderNotifications()
    )

    /// Match against current records as a delivered notification can outlive an edit or cancellation.
    public func plan(forNotification identifier: String) throws -> AppReminderPlan? {
        try plans().first { plan in
            plan.completedAt == nil && plan.alerts.indices.contains { index in
                AppReminderNotifications.identifier(plan, index) == identifier
            }
        }
    }

    /// Current delivery status for list rows; this query never asks for permission.
    public func scheduledPlanIDs() async throws -> Set<UUID> {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard AppReminderNotifications.canNotify(settings) else {
            return []
        }
        let ids = Set(await center.pendingNotificationRequests().map(\.identifier))
        let now = Date()
        return Set(try plans().compactMap { plan in
            let future = plan.alerts.indices.filter { index in
                plan.alerts[index] > now
            }
            guard plan.completedAt == nil, !future.isEmpty, future.allSatisfy({ index in
                ids.contains(AppReminderNotifications.identifier(plan, index))
            }) else {
                return nil
            }
            return plan.id
        })
    }

    public static func ownsNotification(_ identifier: String) -> Bool {
        identifier.hasPrefix(AppReminderNotifications.prefix)
    }
}

@MainActor
private struct AppReminderNotifications: AppReminderScheduler {
    static let prefix = "appagent.reminder."
    static func identifier(_ plan: AppReminderPlan, _ index: Int) -> String {
        "\(prefix)\(plan.id.uuidString).\(plan.revision.uuidString).\(index)"
    }

    static func canNotify(_ settings: UNNotificationSettings) -> Bool {
        [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
    }

    func reconcile(_ plans: [AppReminderPlan], askPermission: Bool) async throws -> Set<UUID> {
        let center = UNUserNotificationCenter.current()
        var settings = await center.notificationSettings()
        if askPermission && settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            settings = await center.notificationSettings()
        }
        let allowed = Self.canNotify(settings)
        let now = Date()
        let pending = await center.pendingNotificationRequests()
        let pendingByID = Dictionary(uniqueKeysWithValues: pending.map { request in
            (request.identifier, request.content)
        })
        var wanted = Set<String>()
        var live = Set<String>()
        var requests: [(plan: AppReminderPlan, id: String, date: Date)] = []
        for plan in plans where plan.completedAt == nil {
            for (index, date) in plan.alerts.enumerated() {
                let id = Self.identifier(plan, index)
                live.insert(id)
                if date > now && allowed {
                    wanted.insert(id)
                    requests.append((plan, id, date))
                }
            }
        }
        center.removePendingNotificationRequests(withIdentifiers: pendingByID.keys.filter { id in
            id.hasPrefix(Self.prefix) && !wanted.contains(id)
        })
        let delivered = await center.deliveredNotifications()
        center.removeDeliveredNotifications(withIdentifiers: delivered.map(\.request.identifier).filter { id in
            id.hasPrefix(Self.prefix) && !live.contains(id)
        })
        for (plan, id, date) in requests {
            let text = AppReminderStore.shared.notificationText(for: plan, at: date)
            if let prior = pendingByID[id], prior.title == text.title,
               prior.subtitle == text.subtitle, prior.body == text.body {
                continue
            }
            // Re-adding this identifier replaces old copy without creating a second alert.
            let content = UNMutableNotificationContent()
            content.title = text.title
            content.subtitle = text.subtitle
            content.body = text.body
            content.sound = .default
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let time = calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: date)
            let trigger = UNCalendarNotificationTrigger(dateMatching: time, repeats: false)
            do {
                try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            } catch {
                // Other plans still get a chance. Confirm each plan against the system queue below.
                continue
            }
        }
        let installed = Set(await center.pendingNotificationRequests().map(\.identifier))
        let grouped = Dictionary(grouping: requests, by: { request in
            request.plan.id
        })
        return Set(grouped.compactMap { planID, alerts in
            alerts.allSatisfy { alert in
                installed.contains(alert.1)
            } ? planID : nil
        })
    }
}
#endif
