import XCTest
@testable import AppAgent

final class AppReminderTests: XCTestCase {
    private let due = Date(timeIntervalSince1970: 2_000_000_000)

    #if canImport(UIKit)
    @MainActor
    func testNotificationTapWaitsForHostAndRechecksRevision() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
        }
        let store = AppReminderStore(file: file, scheduler: RecordingScheduler())
        let handler = AppReminderNotificationHandler(store: store)
        let draft = AppReminderPlan(kind: "task", title: "归还图书", due: due, alsoAtDue: true)
        _ = try await store.save(draft, replacing: nil)
        let saved = try XCTUnwrap(store.plans().first)
        let prefix = "appagent.reminder.\(saved.id.uuidString).\(saved.revision.uuidString)."
        let visible: (AppReminderPlan) -> Bool = { plan in
            plan == saved
        }
        XCTAssertFalse(handler.receive("unrelated", opened: true, showReminder: visible))
        XCTAssertTrue(handler.receive(prefix + "0", opened: false, showReminder: visible))
        XCTAssertFalse(handler.deliverPendingOpen { _ in
            XCTFail("Foreground delivery must not open the host")
        })
        XCTAssertTrue(handler.receive(prefix + "0", opened: true, showReminder: visible))
        XCTAssertTrue(handler.deliverPendingOpen { plan in
            XCTAssertEqual(plan, saved)
        })
        XCTAssertTrue(handler.receive(prefix + "0", opened: true, showReminder: visible))
        XCTAssertFalse(handler.deliverPendingOpen { _ in
            XCTFail("Duplicate delegate callback")
        })
        XCTAssertTrue(handler.receive(prefix + "1", opened: true, showReminder: visible))
        try await store.complete(saved)
        XCTAssertTrue(handler.deliverPendingOpen { plan in
            XCTAssertNil(plan)
        })
    }
    #endif

    func testLeadTimeSecondAlertAndWindow() {
        var plan = AppReminderPlan(kind: "task", title: "出门", due: due)
        XCTAssertEqual(plan.alerts, [due.addingTimeInterval(-300)])
        plan.minutesBefore = 15
        plan.alsoAtDue = true
        plan.due = due.addingTimeInterval(1800)
        XCTAssertEqual(plan.alerts, [due.addingTimeInterval(900), plan.due])
        XCTAssertFalse(plan.isUpcoming(at: due))
        XCTAssertTrue(plan.isUpcoming(at: plan.firstAlert))
        XCTAssertFalse(plan.isUpcoming(at: plan.due.addingTimeInterval(1801)))
        plan.minutesBefore = 0
        XCTAssertEqual(plan.alerts, [plan.due])
        XCTAssertNotNil(plan.validationError(at: plan.due))
    }

    func testNoticeUsesConfirmedTimeAndDistinguishesBothAlerts() throws {
        let due = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T06:00:00+08:00"))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 28800))
        var plan = AppReminderPlan(kind: "departure", title: "出发提醒", due: due, alsoAtDue: true)
        plan.note = "带上预约单"
        let summary = AppReminderSummary(subject: "去海淀妇幼（北部院区）", context: "驾车",
                                         detail: "六里屯南路6号。轻点查看路线。")
        let early = AppReminderNotificationText(plan: plan, alert: plan.firstAlert, summary: summary, timeZone: zone)
        XCTAssertEqual(early.title, "今天 06:00 去海淀妇幼（北部院区）")
        XCTAssertEqual(early.subtitle, "提前5分钟提醒 · 驾车")
        XCTAssertEqual(early.body, "带上预约单\n六里屯南路6号。轻点查看路线。")
        let punctual = AppReminderNotificationText(plan: plan, alert: due, summary: summary, timeZone: zone)
        XCTAssertEqual(punctual.title, early.title)
        XCTAssertEqual(punctual.subtitle, "准点提醒 · 驾车")
        plan.title = "领取报告"
        let specific = AppReminderNotificationText(plan: plan, alert: due, summary: summary, timeZone: zone)
        XCTAssertEqual(specific.body, "领取报告\n" + early.body)
        plan.due = due.addingTimeInterval(3600)
        XCTAssertEqual(AppReminderNotificationText(plan: plan, alert: plan.firstAlert, summary: summary, timeZone: zone).title,
                       "今天 07:00 去海淀妇幼（北部院区）")
    }

    func testTomorrowKeepsTheEventDateAndOnlyTheUserSpecifiedPrecision() throws {
        let iso = ISO8601DateFormatter()
        let due = try XCTUnwrap(iso.date(from: "2026-12-10T16:12:00+08:00"))
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var plan = AppReminderPlan(kind: "task", title: "去海淀妇幼（北部院区）", due: due, minutesBefore: 1440, alsoAtDue: true)
        func titles() -> [String] {
            plan.alerts.map { alert in
                AppReminderNotificationText(plan: plan, alert: alert, summary: nil, timeZone: zone).title
            }
        }
        XCTAssertEqual(titles(), ["明天（12月10日 16:12） 去海淀妇幼（北部院区）", "今天 16:12 去海淀妇幼（北部院区）"])
        plan.eventTime = .period("下午")
        XCTAssertEqual(titles(), ["明天（12月10日下午） 去海淀妇幼（北部院区）", "今天下午 去海淀妇幼（北部院区）"])
        plan.eventTime = .dateOnly
        XCTAssertEqual(titles(), ["明天（12月10日） 去海淀妇幼（北部院区）", "今天 去海淀妇幼（北部院区）"])
        plan.minutesBefore = 2880
        XCTAssertEqual(titles().first, "12月10日 去海淀妇幼（北部院区）")
    }

    func testFiveMinutesAcrossNewYearUsesTomorrowInTheLocalTimeZone() throws {
        let due = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T00:02:00+08:00"))
        let plan = AppReminderPlan(kind: "task", title: "出门", due: due)
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        XCTAssertEqual(AppReminderNotificationText(plan: plan, alert: plan.firstAlert, summary: nil, timeZone: zone).title,
                       "明天（1月1日 00:02） 出门")
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        XCTAssertEqual(AppReminderNotificationText(plan: plan, alert: plan.firstAlert, summary: nil, timeZone: utc).title,
                       "今天 16:02 出门")
    }

    func testTaskSummaryAndLegacyPrivacyDefault() throws {
        var plan = AppReminderPlan(kind: "task", title: "提交报销单", due: due)
        let data = try JSONEncoder().encode(plan)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("hideNotificationSummary"))
        plan = try JSONDecoder().decode(AppReminderPlan.self, from: data)
        plan.note = "附上发票"
        let text = AppReminderNotificationText(plan: plan, alert: due, summary: nil)
        XCTAssertTrue(text.title.hasSuffix(" 提交报销单"))
        XCTAssertEqual(text.body, "附上发票")
        plan.hideNotificationSummary = true
        let hidden = AppReminderNotificationText(plan: plan, alert: due, summary: .init(subject: "私密事项", detail: "私密地址"))
        XCTAssertEqual(hidden.title, "事项提醒")
        XCTAssertEqual(hidden.subtitle, "")
        XCTAssertEqual(hidden.body, "轻点查看你的安排")
        XCTAssertEqual(try JSONDecoder().decode(AppReminderPlan.self, from: JSONEncoder().encode(plan)).hideNotificationSummary, true)
        let empty = AppReminderPlan(kind: "task", title: "事项提醒", due: due)
        XCTAssertEqual(AppReminderNotificationText(plan: empty, alert: due, summary: nil), hidden)
    }

    func testUnselectedDestinationCannotSchedule() {
        let field = AppReminderField(name: "place", label: "地点", options: [.init("A", "一院区"), .init("B", "二院区")],
                                     selection: nil)
        var plan = AppReminderPlan(kind: "trip", title: "出发", due: due, fields: [field])
        XCTAssertNotNil(plan.validationError(at: Date.distantPast))
        plan.fields[0].selection = "B"
        XCTAssertNil(plan.validationError(at: Date.distantPast))
        XCTAssertEqual(plan.fields[0].selected?.label, "二院区")
    }

    @MainActor
    func testDeniedRecoveryEditAndCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("plans.json")
        let driver = RecordingScheduler()
        let store = AppReminderStore(file: file, scheduler: driver)
        let draft = AppReminderPlan(kind: "task", title: "出门", due: Date().addingTimeInterval(3600))
        let accepted = try await store.save(draft, replacing: nil)
        XCTAssertFalse(accepted)
        let reopened = AppReminderStore(file: file, scheduler: driver)
        let original = try XCTUnwrap(reopened.plans().first)
        driver.allowed = true
        let scheduled = try await reopened.refresh()
        XCTAssertEqual(scheduled, [draft.id])
        var edited = original
        edited.minutesBefore = 15
        let changed = try await reopened.save(edited, replacing: original)
        XCTAssertTrue(changed)
        let latest = try XCTUnwrap(reopened.plans().first)
        XCTAssertNotEqual(original.revision, latest.revision)
        XCTAssertEqual(driver.active, [latest])
        do {
            try await store.remove(original)
            XCTFail("Stale editor removed an updated plan")
        } catch {
            XCTAssertEqual(try store.plans(), [latest])
        }
        try await store.complete(latest)
        XCTAssertTrue(driver.active.isEmpty)
        let finished = try XCTUnwrap(store.plans().first)
        XCTAssertFalse(finished.isUpcoming(at: finished.due))
        try await store.remove(finished)
        XCTAssertTrue(try reopened.plans().isEmpty)
        XCTAssertTrue(driver.active.isEmpty)
    }

    @MainActor
    func testCachedPlansStayOrderedAndFollowReplacementAndDeletion() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
        }
        let store = AppReminderStore(file: file, scheduler: RecordingScheduler())
        for offset in [3600.0, 0.0] {
            let plan = AppReminderPlan(kind: "task", title: "test", due: due.addingTimeInterval(offset))
            _ = try await store.save(plan, replacing: nil)
        }
        XCTAssertEqual(try store.plans().map(\.due), [due, due.addingTimeInterval(3600)])
        try Data("broken".utf8).write(to: file, options: .atomic)
        XCTAssertThrowsError(try store.plans())
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(try store.plans().isEmpty)
    }

    @MainActor
    func testCorruptStoreIsPreserved() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: file)
        }
        let bytes = Data("broken".utf8)
        try bytes.write(to: file)
        let store = AppReminderStore(file: file, scheduler: RecordingScheduler())
        let draft = AppReminderPlan(kind: "task", title: "test", due: Date().addingTimeInterval(3600))
        do {
            _ = try await store.save(draft, replacing: nil)
            XCTFail("Unexpected overwrite")
        } catch {
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }
}

@MainActor
private final class RecordingScheduler: AppReminderScheduler {
    var allowed = false
    var active: [AppReminderPlan] = []

    func reconcile(_ plans: [AppReminderPlan], askPermission: Bool) async throws -> Set<UUID> {
        active = allowed ? plans.filter { plan in
            plan.completedAt == nil
        } : []
        return Set(active.map(\.id))
    }
}
