import EventKit
import XCTest
@testable import AppAgent
@testable import AppAgentLifeTools

/// 日历 / 提醒事项工具里不碰系统授权的部分：时间解析、重复规则、空档计算、安全级别、权限归属、注册门槛。
final class LifeToolsTests: XCTestCase {
    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    private func codec() -> LifeDateCodec {
        LifeDateCodec(timeZone: shanghai)
    }

    private func makeStore(_ description: String?) -> LifeEventStore {
        LifeEventStore(usageDescription: { _ in
            description
        })
    }

    private func date(_ text: String) -> Date {
        codec().parse(text)!.date
    }

    func testDateParsingAcceptsOffsetsLocalTimesAndBareDates() throws {
        let codec = codec()
        let withOffset = try XCTUnwrap(codec.parse("2026-12-02T09:00:00+08:00"))
        XCTAssertFalse(withOffset.isDateOnly)
        XCTAssertEqual(codec.format(withOffset.date), "2026-12-02T09:00:00+08:00")
        XCTAssertEqual(codec.parse("2026-12-02T01:00:00Z")?.date, withOffset.date, "不同时区写法是同一时刻")
        XCTAssertEqual(codec.parse("2026-12-02T09:00")?.date, withOffset.date, "不带时区按设备时区理解")
        XCTAssertEqual(codec.parse("2026-12-02 09:00")?.date, withOffset.date)

        let day = try XCTUnwrap(codec.parse("2026-12-02"))
        XCTAssertTrue(day.isDateOnly)
        XCTAssertEqual(codec.format(day.date), "2026-12-02T00:00:00+08:00")
        XCTAssertEqual(codec.weekday(day.date), "Wed")
        XCTAssertNil(codec.parse("明天下午"))
        XCTAssertThrowsError(try codec.required(["start": .string("tomorrow")], "start"))
    }

    func testRecurrenceParsingAndRoundTrip() throws {
        let codec = codec()
        let weekly = try XCTUnwrap(LifeRecurrence.parse(.object([
            "frequency": .string("weekly"),
            "interval": .number(2),
            "days_of_week": .array([.string("mon"), .string("Wednesday")]),
            "count": .number(10)
        ]), codec: codec))
        XCTAssertEqual(weekly.frequency, .weekly)
        XCTAssertEqual(weekly.interval, 2)
        XCTAssertEqual(weekly.weekdays, [2, 4])
        let described = LifeRecurrence.describe(weekly.rule, codec: codec).objectValue
        XCTAssertEqual(described?["frequency"]?.stringValue, "weekly")
        XCTAssertEqual(described?["days_of_week"]?.arrayValue?.compactMap(\.stringValue), ["mon", "wed"])
        XCTAssertEqual(described?["count"]?.numberValue, 10)

        XCTAssertEqual(try LifeRecurrence.parse(.string("daily"), codec: codec)?.frequency, .daily, "简写")
        XCTAssertThrowsError(try LifeRecurrence.parse(.object(["frequency": .string("hourly")]), codec: codec))
        XCTAssertThrowsError(try LifeRecurrence.parse(.object([
            "frequency": .string("daily"), "count": .number(3), "end_date": .string("2027-01-01")
        ]), codec: codec), "end_date 与 count 只能给一个")
    }

    func testFreeSlotsSubtractBusyTimeWithinDailyWindow() {
        let codec = codec()
        let busy = [
            DateInterval(start: date("2026-12-02T10:00"), end: date("2026-12-02T11:00")),
            DateInterval(start: date("2026-12-02T10:30"), end: date("2026-12-02T12:00")),
            DateInterval(start: date("2026-12-02T14:00"), end: date("2026-12-02T14:20"))
        ]
        let slots = LifeFreeSlots.compute(
            busy: busy,
            within: DateInterval(start: date("2026-12-02"), end: date("2026-12-03T12:00")),
            minimumDuration: 30 * 60,
            dailyWindow: (9 * 60)...(18 * 60),
            calendar: codec.calendar,
            limit: 10
        )
        let formatted = slots.map { slot in
            "\(codec.format(slot.start))~\(codec.format(slot.end))"
        }
        XCTAssertEqual(formatted, [
            "2026-12-02T09:00:00+08:00~2026-12-02T10:00:00+08:00",
            "2026-12-02T12:00:00+08:00~2026-12-02T14:00:00+08:00",
            "2026-12-02T14:20:00+08:00~2026-12-02T18:00:00+08:00",
            "2026-12-03T09:00:00+08:00~2026-12-03T12:00:00+08:00"
        ], "重叠的忙碌合并；不足 30 分钟的空档丢掉；每天只算 9–18 点")
    }

    func testRemindersLocationTriggerAndAlarms() throws {
        let trigger = try XCTUnwrap(LifeLocationTrigger.parse(.object([
            "title": .string("家"),
            "latitude": .number(39.9),
            "longitude": .number(116.4),
            "proximity": .string("leave"),
            "radius_m": .number(5)
        ])))
        XCTAssertTrue(trigger.leaving)
        XCTAssertEqual(trigger.radius, 50, "半径夹到 50m 以上")
        XCTAssertEqual(trigger.alarm.proximity, .leave)
        XCTAssertThrowsError(try LifeLocationTrigger.parse(.object(["title": .string("x"), "latitude": .number(200), "longitude": .number(0)])))

        let alarms = try LifeAlarms.relative(minutesBefore: [0, 15])
        XCTAssertEqual(alarms.map(\.relativeOffset), [0, -900])
        XCTAssertThrowsError(try LifeAlarms.relative(minutesBefore: [-5]))
    }

    /// 读 safe、改 moderate、删 sensitive；缺 op / 未知 op 不降级。
    func testSafetyLevelsAreOpLevelAndNeverDowngrade() {
        let store = makeStore("test")
        let calendar = CalendarTool(store: store)
        XCTAssertEqual(calendar.safetyLevel(for: ["op": .string("search")]), .safe)
        XCTAssertEqual(calendar.safetyLevel(for: ["op": .string("free_slots")]), .safe)
        XCTAssertEqual(calendar.safetyLevel(for: ["op": .string("create")]), .moderate)
        XCTAssertEqual(calendar.safetyLevel(for: ["op": .string("delete")]), .sensitive)
        XCTAssertEqual(calendar.safetyLevel(for: [:]), .sensitive)
        XCTAssertEqual(calendar.safetyLevel(for: ["op": .string("drop_all")]), .sensitive)

        let reminders = RemindersTool(store: store)
        XCTAssertEqual(reminders.safetyLevel(for: ["op": .string("list_lists")]), .safe)
        XCTAssertEqual(reminders.safetyLevel(for: ["op": .string("complete")]), .moderate)
        XCTAssertEqual(reminders.safetyLevel(for: ["op": .string("delete")]), .sensitive)
        XCTAssertEqual(calendar.deferredGroup, LifeTools.group, "平时不发给模型，load_tools 后才可用")
    }

    /// 读取需要「读取日历与提醒事项」权限，写不需要（由安全级别把关）。
    func testReadOpsRequireLifeReadPermission() {
        let read = LifeTools.requiredPermission(toolName: "calendar", arguments: ["op": .string("search")])
        XCTAssertEqual(read?.id, LifeTools.readPermission.id)
        XCTAssertEqual(LifeTools.requiredPermission(toolName: "reminders", arguments: ["op": .string("get")])?.id,
                       LifeTools.readPermission.id)
        XCTAssertNil(LifeTools.requiredPermission(toolName: "reminders", arguments: ["op": .string("create")]))
        XCTAssertNil(LifeTools.requiredPermission(toolName: "file", arguments: ["op": .string("search")]),
                     "别的工具不受影响")
    }

    /// Info.plist 缺说明的领域不注册（申请权限会直接崩溃）；注册了就登记按需加载组。
    func testRegistrationSkipsDomainsWithoutUsageDescription() async {
        let central = ToolCentral()
        let registered = await LifeTools.register(in: central, usageDescription: { key in
            key.hasPrefix("NSReminders") ? "用于管理你的提醒事项" : nil
        })
        XCTAssertEqual(registered, [.reminders])
        let tools = await central.resolveTools()
        XCTAssertNotNil(tools[RemindersTool.toolName])
        XCTAssertNil(tools[CalendarTool.toolName])
        let groups = await central.deferredGroupSummaries()
        XCTAssertNotNil(groups[LifeTools.group])

        let empty = ToolCentral()
        let none = await LifeTools.register(in: empty, usageDescription: { _ in
            "   "
        })
        XCTAssertTrue(none.isEmpty, "空白说明等同缺失")
        let emptyGroups = await empty.deferredGroupSummaries()
        XCTAssertNil(emptyGroups[LifeTools.group])
    }

    /// 预检：缺 op、未知 op、缺 Info.plist 说明在弹卡之前就拒绝。
    func testPreflightRejectsBeforeAskingTheUser() async {
        let session = AISession(id: "life-preflight", title: "Life")
        let missing = CalendarTool(store: makeStore(nil))
        let rejection = await missing.preflightRejection(for: ["op": .string("search")], session: session)
        XCTAssertTrue(rejection?.contains("Info.plist") == true)

        let tool = RemindersTool(store: makeStore("ok"))
        let noOp = await tool.preflightRejection(for: [:], session: session)
        XCTAssertEqual(noOp, "Missing 'op'.")
        let unknown = await tool.preflightRejection(for: ["op": .string("purge")], session: session)
        XCTAssertTrue(unknown?.hasPrefix("Unknown op") == true)
    }

    func testResultsAreStampedWithNow() {
        let stamped = LifeTools.stamped(.object(["events": .array([])]), codec: codec())
        let object = stamped.objectValue
        XCTAssertNotNil(object?["now"]?.stringValue)
        XCTAssertEqual(object?["time_zone"]?.stringValue, "Asia/Shanghai")
        XCTAssertNotNil(object?["events"])
    }

    // MARK: - 真实 EventKit 往返（只在已授权的模拟器上跑：xcrun simctl privacy <udid> grant calendar/reminders …）

    func testCalendarRoundTripAgainstRealEventStore() async throws {
        try XCTSkipUnless(LifeEventStore.hasFullAccess(.events), "未授予日历完全访问，跳过真实往返")
        let tool = CalendarTool(store: makeStore("test"))
        let session = AISession(id: "life-calendar", title: "Life")
        let title = "AppAgent 测试日程 \(UUID().uuidString.prefix(6))"
        let created = try await run(tool, session, [
            "op": .string("create"), "title": .string(title),
            "start": .string("2030-03-04T10:00:00+08:00"), "alarms_minutes_before": .array([.number(10)])
        ])
        let id = try XCTUnwrap(created["created"]?.objectValue?["id"]?.stringValue)
        XCTAssertEqual(created["created"]?.objectValue?["end"]?.stringValue, "2030-03-04T11:00:00+08:00", "默认 1 小时")

        let found = try await run(tool, session, [
            "op": .string("search"), "start": .string("2030-03-04"), "end": .string("2030-03-04"), "query": .string(title)
        ])
        XCTAssertEqual(found["events"]?.arrayValue?.count, 1)

        let updated = try await run(tool, session, ["op": .string("update"), "id": .string(id), "location": .string("会议室 A")])
        XCTAssertEqual(updated["after"]?.objectValue?["location"]?.stringValue, "会议室 A")

        let deleted = try await run(tool, session, ["op": .string("delete"), "id": .string(id)])
        XCTAssertEqual(deleted["deleted"]?.objectValue?["title"]?.stringValue, title)
        let gone = try await tool.execute(arguments: ["op": .string("get"), "id": .string(id)], session: session)
        guard case .error = gone else {
            return XCTFail("删除后不应再读到")
        }
    }

    func testRemindersRoundTripAgainstRealEventStore() async throws {
        try XCTSkipUnless(LifeEventStore.hasFullAccess(.reminders), "未授予提醒事项完全访问，跳过真实往返")
        let tool = RemindersTool(store: makeStore("test"))
        let session = AISession(id: "life-reminders", title: "Life")
        let title = "AppAgent 测试提醒 \(UUID().uuidString.prefix(6))"
        let created = try await run(tool, session, [
            "op": .string("create"), "title": .string(title),
            "due": .string("2030-03-04T18:00:00+08:00"), "priority": .string("high")
        ])
        let reminder = try XCTUnwrap(created["created"]?.objectValue)
        let id = try XCTUnwrap(reminder["id"]?.stringValue)
        XCTAssertEqual(reminder["priority"]?.stringValue, "high")
        XCTAssertNotNil(reminder["alarms"], "带时刻的到期时间默认在到期时提醒")

        let found = try await run(tool, session, ["op": .string("search"), "query": .string(title)])
        XCTAssertEqual(found["reminders"]?.arrayValue?.count, 1)

        let done = try await run(tool, session, ["op": .string("complete"), "id": .string(id)])
        XCTAssertEqual(done["reminder"]?.objectValue?["completed"]?.boolValue, true)

        _ = try await run(tool, session, ["op": .string("delete"), "id": .string(id)])
    }

    private func run(
        _ tool: any ToolProtocol,
        _ session: AISession,
        _ arguments: [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        let output = try await tool.execute(arguments: arguments, session: session)
        guard case .json(let value) = output, let object = value.objectValue else {
            XCTFail("\(arguments["op"]?.stringValue ?? "") failed: \(output.stringValue)")
            return [:]
        }
        return object
    }
}
