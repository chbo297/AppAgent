//
//  LifeEventStore+Events.swift
//  AppAgentLifeTools
//
//  日历日程的读写。重复日程的某一次由「id + occurrence_start」定位，修改 / 删除要说明范围：
//  只这一次（this），还是这一次及以后（future）。
//

import AppAgent
import EventKit
import Foundation

extension LifeEventStore {
    /// 一次最多查这么长：EventKit 的谓词上限是 4 年，再长没意义，也会撑爆输出。
    static let maximumSearchSpan: TimeInterval = 366 * 24 * 3600
    static let defaultEventLimit = 50
    static let maximumEventLimit = 200

    // MARK: Read

    func listCalendars() throws -> JSONValue {
        let store = self.store
        let defaultID = store.defaultCalendarForNewEvents?.calendarIdentifier
        let calendars = store.calendars(for: .event).sorted { lhs, rhs in
            lhs.title.localizedCompare(rhs.title) == .orderedAscending
        }
        return .object([
            "calendars": .array(calendars.map { calendar in
                calendarSummary(calendar, isDefault: calendar.calendarIdentifier == defaultID)
            })
        ])
    }

    func searchEvents(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let range = try dateRange(arguments)
        let calendars = try self.calendars(ids: arguments.lifeStrings("calendar_ids"), entity: .events)
        let limit = min(Int(arguments.lifeNumber("limit") ?? Double(Self.defaultEventLimit)), Self.maximumEventLimit)
        let query = arguments.lifeString("query")?.lowercased()
        let store = self.store
        let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: calendars)
        var events = store.events(matching: predicate).sorted { lhs, rhs in
            lhs.startDate < rhs.startDate
        }
        if let query {
            events = events.filter { event in
                [event.title, event.location, event.notes].contains { text in
                    text?.lowercased().contains(query) == true
                }
            }
        }
        let total = events.count
        var result: [String: JSONValue] = [
            "range": .object([
                "start": .string(codec.format(range.start)),
                "end": .string(codec.format(range.end))
            ]),
            "total": .number(Double(total)),
            "events": .array(events.prefix(max(1, limit)).map { event in
                eventSummary(event, detailed: false)
            })
        ]
        if total > limit {
            result["truncated"] = .string("Only the first \(limit) of \(total) are listed. Narrow the range or add a query.")
        }
        return .object(result)
    }

    func getEvent(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let event = try locateEvent(arguments)
        return .object(["event": eventSummary(event, detailed: true)])
    }

    /// 范围内的空档。全天日程和标为「空闲」的日程不占时间。
    func freeSlots(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let range = try dateRange(arguments)
        let minutes = arguments.lifeNumber("duration_minutes") ?? 30
        guard minutes >= 5, minutes <= 24 * 60 else {
            throw LifeToolFailure("'duration_minutes' must be between 5 and 1440.")
        }
        var dailyWindow: ClosedRange<Int>?
        if arguments["day_start"] != nil || arguments["day_end"] != nil {
            let start = arguments.lifeString("day_start") ?? "09:00"
            let end = arguments.lifeString("day_end") ?? "18:00"
            guard let lower = LifeDateCodec.minutesOfDay(start), let upper = LifeDateCodec.minutesOfDay(end), lower < upper else {
                throw LifeToolFailure("'day_start' / 'day_end' must be HH:mm with day_start earlier than day_end.")
            }
            dailyWindow = lower...upper
        }
        let calendars = try self.calendars(ids: arguments.lifeStrings("calendar_ids"), entity: .events)
        let store = self.store
        let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: calendars)
        let busy = store.events(matching: predicate).filter { event in
            !event.isAllDay && event.availability != .free && event.status != .canceled
        }.map { event in
            DateInterval(start: event.startDate, end: max(event.startDate, event.endDate))
        }
        let slots = LifeFreeSlots.compute(
            busy: busy,
            within: range,
            minimumDuration: minutes * 60,
            dailyWindow: dailyWindow,
            calendar: codec.calendar,
            limit: 30
        )
        return .object([
            "duration_minutes": .number(minutes),
            "free_slots": .array(slots.map { slot in
                .object([
                    "start": .string(codec.format(slot.start)),
                    "end": .string(codec.format(slot.end)),
                    "weekday": .string(codec.weekday(slot.start)),
                    "minutes": .number((slot.duration / 60).rounded())
                ])
            })
        ])
    }

    // MARK: Write

    func createEvent(_ arguments: [String: JSONValue]) throws -> JSONValue {
        guard let title = arguments.lifeString("title") else {
            throw LifeToolFailure("Missing 'title'.")
        }
        let store = self.store
        let event = EKEvent(eventStore: store)
        event.title = title
        event.calendar = try writableCalendar(id: arguments.lifeString("calendar_id"), entity: .events)
        try applyTiming(arguments, to: event, isNew: true)
        event.location = arguments.lifeString("location")
        event.notes = arguments.lifeString("notes")
        if let url = arguments.lifeString("url") {
            event.url = URL(string: url)
        }
        if let minutes = arguments.lifeNumbers("alarms_minutes_before") {
            event.alarms = try LifeAlarms.relative(minutesBefore: minutes)
        }
        if let recurrence = try LifeRecurrence.parse(arguments["recurrence"], codec: codec) {
            event.recurrenceRules = [recurrence.rule]
        }
        do {
            try store.save(event, span: .thisEvent, commit: true)
        } catch {
            throw LifeToolFailure("保存日程失败：\(error.localizedDescription)")
        }
        return .object([
            "created": eventSummary(event, detailed: true),
            "undo": .string("To undo, call delete with this id.")
        ])
    }

    func updateEvent(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let event = try locateEvent(arguments)
        try ensureWritable(event.calendar)
        let span = try self.span(arguments, event: event)
        let before = eventSummary(event, detailed: true)
        if let title = arguments.lifeString("title") {
            event.title = title
        }
        if let calendarID = arguments.lifeString("calendar_id") {
            event.calendar = try writableCalendar(id: calendarID, entity: .events)
        }
        try applyTiming(arguments, to: event, isNew: false)
        if arguments["location"] != nil {
            event.location = arguments.lifeIsCleared("location") ? nil : arguments.lifeString("location")
        }
        if arguments["notes"] != nil {
            event.notes = arguments.lifeIsCleared("notes") ? nil : arguments.lifeString("notes")
        }
        if arguments["url"] != nil {
            event.url = arguments.lifeIsCleared("url") ? nil : arguments.lifeString("url").flatMap(URL.init(string:))
        }
        if arguments["alarms_minutes_before"] != nil {
            event.alarms = arguments.lifeIsCleared("alarms_minutes_before")
                ? nil
                : try LifeAlarms.relative(minutesBefore: arguments.lifeNumbers("alarms_minutes_before") ?? [])
        }
        if arguments["recurrence"] != nil {
            if arguments.lifeIsCleared("recurrence") {
                event.recurrenceRules = nil
            } else if let recurrence = try LifeRecurrence.parse(arguments["recurrence"], codec: codec) {
                event.recurrenceRules = [recurrence.rule]
            }
        }
        do {
            try store.save(event, span: span, commit: true)
        } catch {
            throw LifeToolFailure("保存日程失败：\(error.localizedDescription)")
        }
        return .object([
            "before": before,
            "after": eventSummary(event, detailed: true),
            "span": .string(span == .futureEvents ? "future" : "this")
        ])
    }

    func deleteEvent(_ arguments: [String: JSONValue]) throws -> JSONValue {
        let event = try locateEvent(arguments)
        try ensureWritable(event.calendar)
        let span = try self.span(arguments, event: event)
        let snapshot = eventSummary(event, detailed: true)
        do {
            try store.remove(event, span: span, commit: true)
        } catch {
            throw LifeToolFailure("删除日程失败：\(error.localizedDescription)")
        }
        return .object([
            "deleted": snapshot,
            "span": .string(span == .futureEvents ? "future" : "this"),
            "undo": .string("To restore, call create with the fields in 'deleted'.")
        ])
    }

    // MARK: Helpers

    func eventSummary(_ event: EKEvent, detailed: Bool) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(event.eventIdentifier ?? ""),
            "title": .string(event.title ?? ""),
            "all_day": .bool(event.isAllDay),
            "calendar": .string(event.calendar?.title ?? ""),
            "calendar_id": .string(event.calendar?.calendarIdentifier ?? "")
        ]
        if event.isAllDay {
            object["start"] = .string(codec.formatDay(event.startDate))
            // EventKit 的全天日程结束于最后一天的 23:59:59，按日期给出即可。
            object["end"] = .string(codec.formatDay(event.endDate))
        } else {
            object["start"] = .string(codec.format(event.startDate))
            object["end"] = .string(codec.format(event.endDate))
        }
        object["weekday"] = .string(codec.weekday(event.startDate))
        if let location = event.location, !location.isEmpty {
            object["location"] = .string(location)
        }
        if event.hasRecurrenceRules {
            // 定位重复日程中的这一次要带上它。
            object["occurrence_start"] = .string(codec.format(event.occurrenceDate ?? event.startDate))
            if let rule = event.recurrenceRules?.first {
                object["recurrence"] = LifeRecurrence.describe(rule, codec: codec)
            }
        }
        if !(event.calendar?.allowsContentModifications ?? true) {
            object["read_only"] = .bool(true)
        }
        if detailed {
            if let notes = event.notes, !notes.isEmpty {
                object["notes"] = .string(notes)
            }
            if let url = event.url {
                object["url"] = .string(url.absoluteString)
            }
            if let alarms = alarmsSummary(event.alarms) {
                object["alarms"] = alarms
            }
            if let attendees = event.attendees, !attendees.isEmpty {
                object["attendees"] = .array(attendees.prefix(20).map { attendee in
                    .string(attendee.name ?? attendee.url.absoluteString)
                })
            }
            if let organizer = event.organizer?.name {
                object["organizer"] = .string(organizer)
            }
        } else if let notes = LifeText.truncated(event.notes) {
            object["notes"] = .string(notes)
        }
        return .object(object)
    }

    /// 起止时间：全天日程给日期；不给 end 时默认 1 小时（全天为当天）。
    private func applyTiming(_ arguments: [String: JSONValue], to event: EKEvent, isNew: Bool) throws {
        let start = isNew ? try codec.required(arguments, "start") : try codec.optional(arguments, "start")
        let end = try codec.optional(arguments, "end")
        let allDay = arguments.lifeBool("all_day") ?? (isNew ? (start?.isDateOnly ?? false) : event.isAllDay)
        guard start != nil || end != nil || arguments["all_day"] != nil else {
            return
        }
        let newStart = start?.date ?? event.startDate ?? Date()
        let duration = isNew ? 3600 : max(0, (event.endDate ?? newStart).timeIntervalSince(event.startDate ?? newStart))
        var newEnd = end?.date ?? newStart.addingTimeInterval(allDay ? 0 : duration)
        if allDay {
            newEnd = codec.calendar.startOfDay(for: newEnd)
        }
        guard newEnd >= newStart else {
            throw LifeToolFailure("'end' must not be earlier than 'start'.")
        }
        event.isAllDay = allDay
        event.startDate = allDay ? codec.calendar.startOfDay(for: newStart) : newStart
        event.endDate = newEnd
    }

    /// id 找到日程；重复日程再按 occurrence_start 找到那一次。
    private func locateEvent(_ arguments: [String: JSONValue]) throws -> EKEvent {
        guard let id = arguments.lifeString("id") else {
            throw LifeToolFailure("Missing 'id'. Use search to find the event first.")
        }
        let store = self.store
        guard let event = store.event(withIdentifier: id) else {
            throw LifeToolFailure("找不到 id 为 '\(id)' 的日程，可能已被删除。用 search 重新查一下。")
        }
        guard let occurrence = try codec.optional(arguments, "occurrence_start")?.date else {
            return event
        }
        guard event.hasRecurrenceRules else {
            return event
        }
        let window = DateInterval(start: occurrence.addingTimeInterval(-60), end: occurrence.addingTimeInterval(24 * 3600))
        let predicate = store.predicateForEvents(withStart: window.start, end: window.end, calendars: [event.calendar])
        let match = store.events(matching: predicate).first { candidate in
            candidate.eventIdentifier == event.eventIdentifier
                && abs((candidate.occurrenceDate ?? candidate.startDate).timeIntervalSince(occurrence)) < 60
        }
        guard let match else {
            throw LifeToolFailure("这个重复日程在 \(codec.format(occurrence)) 没有对应的一次，检查 occurrence_start。")
        }
        return match
    }

    /// 重复日程必须说清改哪一部分，免得只想改一次却改掉整个系列。
    private func span(_ arguments: [String: JSONValue], event: EKEvent) throws -> EKSpan {
        guard event.hasRecurrenceRules else {
            return .thisEvent
        }
        switch arguments.lifeString("span")?.lowercased() {
        case "this":
            return .thisEvent
        case "future":
            return .futureEvents
        default:
            throw LifeToolFailure(
                "This is a recurring event. Pass span='this' (only this occurrence, with occurrence_start) "
                    + "or span='future' (this and all later occurrences). Ask the user if unclear."
            )
        }
    }

    private func ensureWritable(_ calendar: EKCalendar?) throws {
        guard calendar?.allowsContentModifications ?? false else {
            throw LifeToolFailure("这个日程所在的「\(calendar?.title ?? "日历")」是只读的，不能修改或删除。")
        }
    }

    private func dateRange(_ arguments: [String: JSONValue]) throws -> DateInterval {
        let start = try codec.required(arguments, "start").date
        let endValue = try codec.required(arguments, "end")
        // 只给日期的 end 包含当天。
        let end = endValue.isDateOnly
            ? (codec.calendar.date(byAdding: .day, value: 1, to: endValue.date) ?? endValue.date)
            : endValue.date
        guard end > start else {
            throw LifeToolFailure("'end' must be later than 'start'.")
        }
        guard end.timeIntervalSince(start) <= Self.maximumSearchSpan else {
            throw LifeToolFailure("The range is longer than one year. Split it into smaller ranges.")
        }
        return DateInterval(start: start, end: end)
    }
}
