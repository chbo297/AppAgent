//
//  RemindersTool.swift
//  AppAgentLifeTools
//
//  系统提醒事项的读写工具。
//

import AppAgent
import Foundation

public struct RemindersTool: ToolProtocol {
    public static let toolName = "reminders"

    public let name = RemindersTool.toolName
    public let description = """
        Read and edit the user's system Reminders (iOS Reminders app): list reminder lists, search \
        reminders, read one, create / update / complete / delete. Use it for to-dos, "remind me to…", \
        due dates and location-based reminders.
        """
    public let usageGuide: String? = """
        Ops:
        - list_lists → reminder lists with id, title, writable, default.
        - search(status=incomplete|completed|all, due_after?, due_before?, list_ids?, query?, limit?) → \
        default 50 (max 200), sorted by due date. due_after/due_before filter by due date for incomplete \
        reminders and by completion date for completed ones.
        - get(id) → full detail incl. notes and alarms.
        - create(title, due?, remind_at?, location_trigger?, priority?, notes?, url?, list_id?, recurrence?).
        - update(id, any create field, completed?) → only given fields change; pass "none" to clear due / \
        remind_at / location_trigger / notes / url / recurrence.
        - complete(id, completed=true) → mark done (false to reopen). Completing a repeating reminder \
        creates its next occurrence.
        - delete(id).
        due: ISO 8601 date-time (2026-12-02T18:00:00+08:00) or a bare date (2026-12-02, no time of day). \
        A new reminder with a timed due date alerts at that time unless remind_at / location_trigger is given. \
        remind_at: when to alert, can differ from due. Each result starts with the current time — use it to \
        resolve "tonight", "next Monday", etc.
        location_trigger: {title, latitude, longitude, radius_m=100, proximity: arrive|leave}; coordinates \
        are WGS84 (GPS). Convert from other coordinate systems first.
        priority: none | low | medium | high.
        recurrence: {frequency: daily|weekly|monthly|yearly, interval?, days_of_week?: [mon..sun], \
        end_date? | count?} or just "daily"; needs a due date.
        Confirm with the user before deleting. Delete results contain the old fields so you can recreate.
        """
    public let parameters = Tool.Schema(
        properties: [
            "op": .string(
                description: "Operation.",
                enumValues: ["list_lists", "search", "get", "create", "update", "complete", "delete"]
            ),
            "id": .string(description: "Reminder id (get / update / complete / delete)."),
            "status": .string(description: "search filter.", enumValues: ["incomplete", "completed", "all"]),
            "due_after": .string(description: "ISO 8601 date-time or date (search)."),
            "due_before": .string(description: "ISO 8601 date-time or date (search)."),
            "list_ids": .array(description: "Limit search to these lists.", items: .string()),
            "query": .string(description: "Text to match in title or notes (search)."),
            "limit": .integer(description: "Max reminders returned by search.", minimum: 1, maximum: 200),
            "title": .string(description: "Reminder title."),
            "due": .string(description: "Due date: ISO 8601 date-time or date; \"none\" clears it."),
            "remind_at": .string(description: "Alert time, ISO 8601; \"none\" clears it."),
            "location_trigger": .object(
                description: "Alert when arriving at / leaving a place (WGS84).",
                properties: [
                    "title": .string(),
                    "latitude": .number(minimum: -90, maximum: 90),
                    "longitude": .number(minimum: -180, maximum: 180),
                    "radius_m": .number(minimum: 50, maximum: 10_000),
                    "proximity": .string(enumValues: ["arrive", "leave"])
                ],
                required: ["title", "latitude", "longitude"]
            ),
            "priority": .string(enumValues: ["none", "low", "medium", "high"]),
            "notes": .string(description: "Notes."),
            "url": .string(description: "Link."),
            "list_id": .string(description: "List to put the reminder in; default list if omitted."),
            "completed": .boolean(description: "complete / update: done or not."),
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
        case "list_lists", "search", "get":
            return .safe
        case "create", "update", "complete":
            return .moderate
        default:
            return .sensitive
        }
    }

    public func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String? {
        guard let op = arguments.lifeString("op") else {
            return "Missing 'op'."
        }
        let known = ["list_lists", "search", "get", "create", "update", "complete", "delete"]
        guard known.contains(op) else {
            return "Unknown op '\(op)'. Use one of: \(known.joined(separator: ", "))."
        }
        guard store.hasUsageDescription(for: .reminders) else {
            return "Reminders is unavailable: the host app's Info.plist lacks \(LifeEntity.reminders.usageDescriptionKey). "
                + "Tell the user this feature is not available; do not retry."
        }
        if LifeEventStore.isAccessDenied(.reminders) {
            return "No full access to Reminders. Ask the user to allow Full Access in Settings › Privacy & Security › "
                + "Reminders, then try again. Do not retry now."
        }
        return nil
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        do {
            try await store.ensureAccess(.reminders)
            let op = arguments.lifeString("op") ?? ""
            let result: JSONValue
            switch op {
            case "list_lists":
                result = try store.listReminderLists()
            case "search":
                result = try await store.searchReminders(arguments)
            case "get":
                result = try store.getReminder(arguments)
            case "create":
                result = try store.createReminder(arguments)
            case "update":
                result = try store.updateReminder(arguments)
            case "complete":
                result = try store.completeReminder(arguments)
            case "delete":
                result = try store.deleteReminder(arguments)
            default:
                return .error("Unknown op '\(op)'.")
            }
            return .json(LifeTools.stamped(result, codec: store.codec))
        } catch let failure as LifeToolFailure {
            return .error(failure.message)
        }
    }
}
