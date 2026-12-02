//
//  CalendarTool.swift
//  AppAgentLifeTools
//
//  系统日历的读写工具。读需要「完全访问」；只写权限读不回自己建的日程，没法再改 / 删，不用。
//

import AppAgent
import Foundation

public struct CalendarTool: ToolProtocol {
    public static let toolName = "calendar"

    public let name = CalendarTool.toolName
    public let description = """
        Read and edit the user's system Calendar (iOS Calendar app): list calendars, search events in a \
        time range, read one event, find free time, create / update / delete events. Use it for schedules, \
        meetings, appointments and "when am I free".
        """
    public let usageGuide: String? = """
        Ops:
        - list_calendars → calendars with id, title, writable, default.
        - search(start, end, query?, calendar_ids?, limit?) → events in [start, end), at most 1 year, \
        default 50 (max 200). Expand recurring events into occurrences.
        - get(id, occurrence_start?) → full detail incl. notes, alarms, attendees.
        - free_slots(start, end, duration_minutes=30, day_start?, day_end?) → gaps not covered by busy \
        timed events. day_start/day_end (HH:mm) limit each day, e.g. 09:00–18:00.
        - create(title, start, end?, all_day?, calendar_id?, location?, notes?, url?, \
        alarms_minutes_before?, recurrence?) → default length 1 hour; a date-only start means all-day.
        - update(id, occurrence_start?, span?, any create field) → only given fields change; pass "none" \
        to clear location / notes / url / alarms_minutes_before / recurrence.
        - delete(id, occurrence_start?, span?).
        Times: ISO 8601 with offset (2026-12-02T09:00:00+08:00); without offset means the device time zone; \
        a bare date (2026-12-02) means the whole day. Each result starts with the current time — use it to \
        resolve "tomorrow", "next Wednesday", etc. End dates in search are inclusive when date-only.
        Recurring events: search returns each occurrence with the same id and its occurrence_start. To \
        change or delete one, pass occurrence_start and span: 'this' (only that one) or 'future' (that one \
        and later). Ask the user which they mean when unclear.
        recurrence: {frequency: daily|weekly|monthly|yearly, interval?, days_of_week?: [mon..sun], \
        end_date? | count?}, or just "weekly".
        Before deleting, or changing more than one occurrence, confirm with the user. Read-only calendars \
        (subscriptions, holidays) cannot be changed. Delete results contain the old fields so you can recreate.
        """
    public let parameters = Tool.Schema(
        properties: [
            "op": .string(
                description: "Operation.",
                enumValues: ["list_calendars", "search", "get", "free_slots", "create", "update", "delete"]
            ),
            "id": .string(description: "Event id (get / update / delete)."),
            "occurrence_start": .string(description: "Start of the occurrence of a recurring event, as returned by search."),
            "span": .string(description: "For recurring events: this or future.", enumValues: ["this", "future"]),
            "start": .string(description: "ISO 8601 date-time or date."),
            "end": .string(description: "ISO 8601 date-time or date."),
            "query": .string(description: "Text to match in title, location or notes (search)."),
            "calendar_ids": .array(description: "Limit search / free_slots to these calendars.", items: .string()),
            "limit": .integer(description: "Max events returned by search.", minimum: 1, maximum: 200),
            "duration_minutes": .integer(description: "Minimum free slot length (free_slots).", minimum: 5, maximum: 1440),
            "day_start": .string(description: "HH:mm, earliest time each day (free_slots)."),
            "day_end": .string(description: "HH:mm, latest time each day (free_slots)."),
            "title": .string(description: "Event title."),
            "all_day": .boolean(description: "All-day event."),
            "calendar_id": .string(description: "Calendar to put the event in; default calendar if omitted."),
            "location": .string(description: "Location text."),
            "notes": .string(description: "Notes."),
            "url": .string(description: "Link."),
            "alarms_minutes_before": .array(description: "Alerts, minutes before start (0 = at start).", items: .number()),
            "recurrence": .object(
                description: "Repeat rule.",
                properties: [
                    "frequency": .string(enumValues: ["daily", "weekly", "monthly", "yearly"]),
                    "interval": .integer(minimum: 1),
                    "days_of_week": .array(items: .string(enumValues: ["mon", "tue", "wed", "thu", "fri", "sat", "sun"])),
                    "end_date": .string(description: "ISO 8601 date."),
                    "count": .integer(minimum: 1)
                ],
                required: ["frequency"]
            )
        ],
        required: ["op"]
    )
    public let group = LifeTools.group
    public let deferredGroup: String? = LifeTools.group
    public let safetyLevel: Tool.SafetyLevel = .sensitive

    let store: LifeEventStore

    init(store: LifeEventStore) {
        self.store = store
    }

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments.lifeString("op") {
        case "list_calendars", "search", "get", "free_slots":
            return .safe
        case "create", "update":
            return .moderate
        default:
            // delete 与缺 op / 未知 op：不降级。
            return .sensitive
        }
    }

    public func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String? {
        guard let op = arguments.lifeString("op") else {
            return "Missing 'op'."
        }
        let known = ["list_calendars", "search", "get", "free_slots", "create", "update", "delete"]
        guard known.contains(op) else {
            return "Unknown op '\(op)'. Use one of: \(known.joined(separator: ", "))."
        }
        guard store.hasUsageDescription(for: .events) else {
            return "Calendar is unavailable: the host app's Info.plist lacks \(LifeEntity.events.usageDescriptionKey). "
                + "Tell the user this feature is not available; do not retry."
        }
        if LifeEventStore.isAccessDenied(.events) {
            return "No full access to Calendar. Ask the user to allow Full Access in Settings › Privacy & Security › "
                + "Calendars, then try again. Do not retry now."
        }
        return nil
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        do {
            try await store.ensureAccess(.events)
            let op = arguments.lifeString("op") ?? ""
            let result: JSONValue
            switch op {
            case "list_calendars":
                result = try store.listCalendars()
            case "search":
                result = try store.searchEvents(arguments)
            case "get":
                result = try store.getEvent(arguments)
            case "free_slots":
                result = try store.freeSlots(arguments)
            case "create":
                result = try store.createEvent(arguments)
            case "update":
                result = try store.updateEvent(arguments)
            case "delete":
                result = try store.deleteEvent(arguments)
            default:
                return .error("Unknown op '\(op)'.")
            }
            return .json(LifeTools.stamped(result, codec: store.codec))
        } catch let failure as LifeToolFailure {
            return .error(failure.message)
        }
    }
}
