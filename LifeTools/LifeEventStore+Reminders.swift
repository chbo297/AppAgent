//
//  LifeEventStore+Reminders.swift
//  AppAgentLifeTools
//
//  提醒事项的读写。EventKit 的提醒查询是回调式的，回调在任意线程：取到的对象就地转成 JSON 再返回。
//

import AppAgent
import EventKit
import Foundation

extension LifeEventStore {
    static let defaultReminderLimit = 50
    static let maximumReminderLimit = 200

    // MARK: Read

    func listReminderLists() throws -> JSONValue {
        let store = self.store
        let defaultID = store.defaultCalendarForNewReminders()?.calendarIdentifier
        let lists = store.calendars(for: .reminder).sorted { lhs, rhs in
            lhs.title.localizedCompare(rhs.title) == .orderedAscending
        }
        return .object([
            "lists": .array(lists.map { list in
                calendarSummary(list, isDefault: list.calendarIdentifier == defaultID)
            })
        ])
    }

    /// status: incomplete（默认）/ completed / all。due_before / due_after 只对未完成的生效，
    /// 已完成的按完成时间筛选。
    func searchReminders(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let status = arguments.lifeString("status")?.lowercased() ?? "incomplete"
        guard ["incomplete", "completed", "all"].contains(status) else {
            throw LifeToolFailure("'status' must be incomplete, completed or all.")
        }
        let lists = try calendars(ids: arguments.lifeStrings("list_ids"), entity: .reminders)
        let after = try codec.optional(arguments, "due_after")?.date
        let before = try codec.optional(arguments, "due_before").map { value in
            value.isDateOnly ? (codec.calendar.date(byAdding: .day, value: 1, to: value.date) ?? value.date) : value.date
        }
        let limit = min(Int(arguments.lifeNumber("limit") ?? Double(Self.defaultReminderLimit)), Self.maximumReminderLimit)
        let query = arguments.lifeString("query")?.lowercased()
        let store = self.store
        let predicate: NSPredicate
        switch status {
        case "completed":
            predicate = store.predicateForCompletedReminders(withCompletionDateStarting: after, ending: before, calendars: lists)
        case "all":
            predicate = store.predicateForReminders(in: lists)
        default:
            predicate = store.predicateForIncompleteReminders(withDueDateStarting: after, ending: before, calendars: lists)
        }
        let summaries: [ReminderRow] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                let rows = (reminders ?? []).filter { reminder in
                    guard let query else {
                        return true
                    }
                    return [reminder.title, reminder.notes].contains { text in
                        text?.lowercased().contains(query) == true
                    }
                }.map { reminder in
                    ReminderRow(
                        sortDate: reminder.dueDateComponents.flatMap { components in
                            self.codec.calendar.date(from: components)
                        },
                        summary: self.reminderSummary(reminder, detailed: false)
                    )
                }
                continuation.resume(returning: rows)
            }
        }
        // 有到期时间的按时间先后，没有的排最后。
        let sorted = summaries.sorted { lhs, rhs in
            switch (lhs.sortDate, rhs.sortDate) {
            case let (left?, right?):
                return left < right
            case (.some, .none):
                return true
            default:
                return false
            }
        }
        var result: [String: JSONValue] = [
            "status": .string(status),
            "total": .number(Double(sorted.count)),
            "reminders": .array(sorted.prefix(max(1, limit)).map(\.summary))
        ]
        if sorted.count > limit {
            result["truncated"] = .string("Only the first \(limit) of \(sorted.count) are listed. Narrow with list_ids, a due range or a query.")
        }
        return .object(result)
    }

    func getReminder(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let reminder = try locateReminder(arguments)
        return .object(["reminder": reminderSummary(reminder, detailed: true)])
    }

    // MARK: Write

    func createReminder(_ arguments: [String: JSONValue]) throws -> JSONValue {
        guard let title = arguments.lifeString("title") else {
            throw LifeToolFailure("Missing 'title'.")
        }
        let store = self.store
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = try writableCalendar(id: arguments.lifeString("list_id"), entity: .reminders)
        reminder.notes = arguments.lifeString("notes")
        if let url = arguments.lifeString("url") {
            reminder.url = URL(string: url)
        }
        reminder.priority = try priority(arguments) ?? 0
        try applyDue(arguments, to: reminder)
        try applyAlarms(arguments, to: reminder, isNew: true)
        if let recurrence = try LifeRecurrence.parse(arguments["recurrence"], codec: codec) {
            guard reminder.dueDateComponents != nil else {
                throw LifeToolFailure("A repeating reminder needs a 'due' date.")
            }
            reminder.recurrenceRules = [recurrence.rule]
        }
        try save(reminder)
        return .object([
            "created": reminderSummary(reminder, detailed: true),
            "undo": .string("To undo, call delete with this id.")
        ])
    }

    func updateReminder(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let reminder = try locateReminder(arguments)
        try ensureReminderWritable(reminder)
        let before = reminderSummary(reminder, detailed: true)
        if let title = arguments.lifeString("title") {
            reminder.title = title
        }
        if let listID = arguments.lifeString("list_id") {
            reminder.calendar = try writableCalendar(id: listID, entity: .reminders)
        }
        if arguments["notes"] != nil {
            reminder.notes = arguments.lifeIsCleared("notes") ? nil : arguments.lifeString("notes")
        }
        if arguments["url"] != nil {
            reminder.url = arguments.lifeIsCleared("url") ? nil : arguments.lifeString("url").flatMap(URL.init(string:))
        }
        if let priority = try priority(arguments) {
            reminder.priority = priority
        }
        try applyDue(arguments, to: reminder)
        try applyAlarms(arguments, to: reminder, isNew: false)
        if arguments["recurrence"] != nil {
            if arguments.lifeIsCleared("recurrence") {
                reminder.recurrenceRules = nil
            } else if let recurrence = try LifeRecurrence.parse(arguments["recurrence"], codec: codec) {
                reminder.recurrenceRules = [recurrence.rule]
            }
        }
        if let completed = arguments.lifeBool("completed") {
            reminder.isCompleted = completed
        }
        try save(reminder)
        return .object([
            "before": before,
            "after": reminderSummary(reminder, detailed: true)
        ])
    }

    /// 勾选完成 / 取消完成。重复提醒勾选后 EventKit 会自动生成下一次。
    func completeReminder(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let reminder = try locateReminder(arguments)
        try ensureReminderWritable(reminder)
        reminder.isCompleted = arguments.lifeBool("completed") ?? true
        try save(reminder)
        return .object(["reminder": reminderSummary(reminder, detailed: false)])
    }

    func deleteReminder(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let reminder = try locateReminder(arguments)
        try ensureReminderWritable(reminder)
        let snapshot = reminderSummary(reminder, detailed: true)
        do {
            try store.remove(reminder, commit: true)
        } catch {
            throw LifeToolFailure("删除提醒失败：\(error.localizedDescription)")
        }
        return .object([
            "deleted": snapshot,
            "undo": .string("To restore, call create with the fields in 'deleted'.")
        ])
    }

    // MARK: Helpers

    func reminderSummary(_ reminder: EKReminder, detailed: Bool) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(reminder.calendarItemIdentifier),
            "title": .string(reminder.title ?? ""),
            "completed": .bool(reminder.isCompleted),
            "list": .string(reminder.calendar?.title ?? ""),
            "list_id": .string(reminder.calendar?.calendarIdentifier ?? "")
        ]
        if let components = reminder.dueDateComponents, let date = codec.calendar.date(from: components) {
            let dateOnly = components.hour == nil
            object["due"] = .string(dateOnly ? codec.formatDay(date) : codec.format(date))
            object["weekday"] = .string(codec.weekday(date))
            if !reminder.isCompleted, date < Date(), !(dateOnly && codec.calendar.isDateInToday(date)) {
                object["overdue"] = .bool(true)
            }
        }
        if reminder.priority > 0 {
            object["priority"] = .string(Self.priorityName(reminder.priority))
        }
        if let completedAt = reminder.completionDate {
            object["completed_at"] = .string(codec.format(completedAt))
        }
        if let rule = reminder.recurrenceRules?.first {
            object["recurrence"] = LifeRecurrence.describe(rule, codec: codec)
        }
        if detailed {
            if let notes = reminder.notes, !notes.isEmpty {
                object["notes"] = .string(notes)
            }
            if let url = reminder.url {
                object["url"] = .string(url.absoluteString)
            }
            if let alarms = alarmsSummary(reminder.alarms) {
                object["alarms"] = alarms
            }
        } else if let notes = LifeText.truncated(reminder.notes) {
            object["notes"] = .string(notes)
        }
        return .object(object)
    }

    /// due 只给日期 = 当天任意时间到期（提醒事项里的「日期」不带时刻）。
    private func applyDue(_ arguments: [String: JSONValue], to reminder: EKReminder) throws {
        guard arguments["due"] != nil else {
            return
        }
        if arguments.lifeIsCleared("due") {
            reminder.dueDateComponents = nil
            return
        }
        let due = try codec.required(arguments, "due")
        let units: Set<Calendar.Component> = due.isDateOnly
            ? [.year, .month, .day]
            : [.year, .month, .day, .hour, .minute]
        var components = codec.calendar.dateComponents(units, from: due.date)
        components.timeZone = due.isDateOnly ? nil : codec.timeZone
        components.calendar = codec.calendar
        reminder.dueDateComponents = components
    }

    /// 提醒时间：remind_at（某个时刻）与 location_trigger（到达 / 离开某地）可同时给。
    /// 给了 due 带时刻但两者都没给时，新建的提醒默认在到期时刻响一次。
    private func applyAlarms(_ arguments: [String: JSONValue], to reminder: EKReminder, isNew: Bool) throws {
        let touchesTime = arguments["remind_at"] != nil
        let touchesLocation = arguments["location_trigger"] != nil
        guard touchesTime || touchesLocation || isNew else {
            return
        }
        var alarms = reminder.alarms ?? []
        if touchesTime {
            alarms.removeAll { alarm in
                alarm.structuredLocation == nil
            }
            if !arguments.lifeIsCleared("remind_at"), let at = try codec.optional(arguments, "remind_at") {
                alarms.append(EKAlarm(absoluteDate: at.date))
            }
        }
        if touchesLocation {
            alarms.removeAll { alarm in
                alarm.structuredLocation != nil
            }
            if !arguments.lifeIsCleared("location_trigger"), let trigger = try LifeLocationTrigger.parse(arguments["location_trigger"]) {
                alarms.append(trigger.alarm)
            }
        }
        if isNew, !touchesTime, !touchesLocation,
           let components = reminder.dueDateComponents, components.hour != nil,
           let date = codec.calendar.date(from: components) {
            alarms.append(EKAlarm(absoluteDate: date))
        }
        reminder.alarms = alarms.isEmpty ? nil : alarms
    }

    private func priority(_ arguments: [String: JSONValue]) throws -> Int? {
        guard let raw = arguments.lifeString("priority")?.lowercased() else {
            return nil
        }
        switch raw {
        case "none":
            return 0
        case "high":
            return 1
        case "medium":
            return 5
        case "low":
            return 9
        default:
            throw LifeToolFailure("'priority' must be none, low, medium or high.")
        }
    }

    private static func priorityName(_ value: Int) -> String {
        switch value {
        case 1...4:
            return "high"
        case 5:
            return "medium"
        default:
            return "low"
        }
    }

    private func locateReminder(_ arguments: [String: JSONValue]) throws -> EKReminder {
        guard let id = arguments.lifeString("id") else {
            throw LifeToolFailure("Missing 'id'. Use search to find the reminder first.")
        }
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
            throw LifeToolFailure("找不到 id 为 '\(id)' 的提醒，可能已被删除。用 search 重新查一下。")
        }
        return reminder
    }

    private func ensureReminderWritable(_ reminder: EKReminder) throws {
        guard reminder.calendar?.allowsContentModifications ?? false else {
            throw LifeToolFailure("这条提醒所在的「\(reminder.calendar?.title ?? "列表")」是只读的，不能修改。")
        }
    }

    private func save(_ reminder: EKReminder) throws {
        do {
            try store.save(reminder, commit: true)
        } catch {
            throw LifeToolFailure("保存提醒失败：\(error.localizedDescription)")
        }
    }
}

/// 查询回调里就地转好的一行，带上排序用的到期时间。
private struct ReminderRow: Sendable {
    let sortDate: Date?
    let summary: JSONValue
}
