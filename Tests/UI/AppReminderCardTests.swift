#if canImport(UIKit)
import XCTest
import UIKit
@testable import AppAgent

@MainActor
final class AppReminderCardTests: XCTestCase {
    func testEditingTheDateUpdatesTheTimeSubmittedToTheTool() throws {
        let start = Date().addingTimeInterval(7200)
        var plan = AppReminderPlan(kind: "task", title: "test", due: start)
        plan.eventTime = .period("下午")
        let card = AppAgentDecisionCardView()
        card.configure(with: .reminder(plan))
        let form = try XCTUnwrap(card.subviews.compactMap { view in
            view as? UIScrollView
        }.first?.subviews.compactMap { view in
            view as? AppReminderForm
        }.first)
        let picker = try XCTUnwrap(form.arrangedSubviews.compactMap { view in
            view as? UIDatePicker
        }.first)
        picker.date = start.addingTimeInterval(1800)
        try dispatch(picker, event: .valueChanged, to: form)
        let summaryToggle = try XCTUnwrap(form.arrangedSubviews.compactMap { view in
            view as? UIStackView
        }.flatMap(\.arrangedSubviews).compactMap { view in
            view as? UISwitch
        }.first { toggle in
            toggle.accessibilityLabel == "通知显示事项摘要"
        })
        XCTAssertTrue(summaryToggle.isOn)
        summaryToggle.isOn = false
        try dispatch(summaryToggle, event: .valueChanged, to: form)
        XCTAssertTrue(form.arrangedSubviews.contains { view in
            (view as? UILabel)?.text == "通知预览\n事项提醒\n轻点查看你的安排"
        })
        let button = try XCTUnwrap(card.subviews.compactMap { view in
            view as? UIButton
        }.first { button in
            button.accessibilityIdentifier == "appagent.decision.confirm"
        })
        var submitted: DecisionOutcome?
        card.onSelect = { outcome in
            submitted = outcome
        }
        try dispatch(button, event: .touchUpInside, to: card)
        guard case .confirmedReminder(let edited) = submitted else {
            return XCTFail("Reminder card did not return the edited plan")
        }
        XCTAssertEqual(edited.hideNotificationSummary, true)
        XCTAssertEqual(edited.eventTime, .exact)
        XCTAssertEqual(edited.id, plan.id)
        XCTAssertEqual(edited.due, picker.date)
        XCTAssertEqual(edited.firstAlert, picker.date.addingTimeInterval(-300))
    }
    // SwiftPM's simulator logic-test runner has no UIApplication to dispatch control actions.
    private func dispatch(_ control: UIControl, event: UIControl.Event, to target: NSObject) throws {
        let name = try XCTUnwrap(control.actions(forTarget: target, forControlEvent: event)?.first)
        _ = target.perform(NSSelectorFromString(name))
    }
}
#endif
