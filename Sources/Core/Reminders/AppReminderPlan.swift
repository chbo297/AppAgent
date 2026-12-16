import Foundation

/// A host may attach a destination, delivery method or another finite choice to a reminder.
public struct AppReminderField: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public let id: String
        public let label: String

        public init(_ id: String, _ label: String) {
            self.id = id
            self.label = label
        }
    }

    public let name: String
    public let label: String
    public let options: [Option]
    public var selection: String?

    public init(name: String, label: String, options: [Option], selection: String?) {
        self.name = name
        self.label = label
        self.options = options
        self.selection = selection
    }

    public var selected: Option? {
        options.first { option in
            option.id == selection
        }
    }
}

public struct AppReminderPlan: Codable, Equatable, Identifiable, Sendable {
    public enum EventTime: Codable, Equatable, Sendable {
        case exact
        case period(String)
        case dateOnly
    }

    public let id: UUID
    public let kind: String
    public var title: String
    /// Additional facts supplied by the user, such as materials to bring.
    public var note: String?
    /// Older plans omit this key and show their summary by default.
    public var hideNotificationSummary: Bool?
    /// How precisely the user specified the event. Legacy plans use their saved clock time.
    public var eventTime: EventTime?
    public var due: Date
    public var minutesBefore: Int
    public var alsoAtDue: Bool
    public var fields: [AppReminderField]
    public internal(set) var completedAt: Date?
    public internal(set) var revision = UUID()

    public init(kind: String, title: String, due: Date, minutesBefore: Int = 5,
                alsoAtDue: Bool = false, fields: [AppReminderField] = []) {
        id = UUID()
        self.kind = kind
        self.title = title
        self.due = due
        self.minutesBefore = minutesBefore
        self.alsoAtDue = alsoAtDue
        self.fields = fields
    }

    public var firstAlert: Date {
        due.addingTimeInterval(-60 * Double(minutesBefore))
    }

    public var alerts: [Date] {
        alsoAtDue && minutesBefore > 0 ? [firstAlert, due] : [firstAlert]
    }

    public func isUpcoming(at now: Date) -> Bool {
        completedAt == nil && firstAlert <= now && now <= due.addingTimeInterval(30 * 60)
    }

    public func validationError(at now: Date) -> String? {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "请填写提醒事项"
        }
        guard fields.allSatisfy({ field in
            field.selected != nil
        }) else {
            return "请先选择完整的提醒内容"
        }
        guard (0...10080).contains(minutesBefore) else {
            return "提前时间应在 0 至 10080 分钟之间"
        }
        guard firstAlert > now else {
            return "提醒时间已过，请调整时间或提前量"
        }
        return nil
    }
}

/// A host describes the confirmed selection. Scheduling and privacy remain with the reminder store.
public struct AppReminderSummary: Sendable {
    public let subject: String
    public let context: String
    public let detail: String
    public let timeLabel: String

    public init(subject: String, context: String = "", detail: String = "", timeLabel: String = "") {
        self.subject = subject
        self.context = context
        self.detail = detail
        self.timeLabel = timeLabel
    }
}

struct AppReminderNotificationText: Equatable {
    let title: String
    let subtitle: String
    let body: String

    init(plan: AppReminderPlan, alert: Date, summary: AppReminderSummary?, timeZone: TimeZone = .current) {
        let note = plan.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = plan.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholders = ["", "提醒", "待办", "事项提醒", "出发提醒", "待办事项", "提醒事项"]
        let task = placeholders.contains(name) ? note : name
        let subject = summary?.subject ?? task
        guard plan.hideNotificationSummary != true, !subject.isEmpty else {
            title = "事项提醒"
            subtitle = ""
            body = "轻点查看你的安排"
            return
        }

        title = Self.timeLabel(for: plan, at: alert, timeZone: timeZone) + " " + subject
        let timing = alert < plan.due ? "提前\(plan.minutesBefore)分钟提醒" : "准点提醒"
        subtitle = [timing, summary?.context ?? ""].filter { part in
            !part.isEmpty
        }.joined(separator: " · ")
        let activity = subject == task || note.contains(task) ? "" : task
        let details = [activity, note, summary?.detail ?? ""].filter { part in
            !part.isEmpty
        }
        body = details.isEmpty ? "待办：\(subject)" : details.joined(separator: "\n")
    }

    private static func timeLabel(for plan: AppReminderPlan, at alert: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: alert)
        let end = calendar.startOfDay(for: plan.due)
        let days = calendar.dateComponents([.day], from: start, to: end).day
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "M月d日"
        var label = days == 0 ? "今天" : formatter.string(from: plan.due)
        switch plan.eventTime ?? .exact {
        case .exact:
            formatter.dateFormat = "HH:mm"
            label += " " + formatter.string(from: plan.due)
        case .period(let period):
            label += period
        case .dateOnly:
            break
        }
        return days == 1 ? "明天（" + label + "）" : label
    }
}
