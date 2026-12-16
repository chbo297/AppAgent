#if canImport(UIKit)
import XCTest
import UIKit
@testable import AppAgent

@MainActor
final class AppReminderCardTests: XCTestCase {
    func testAttachedReminderIsAvailableBeforeTheAssistantReply() async {
        let session = AISession(id: "saved-reminder", title: "行程")
        let turn = session.addUserMessage("安排一下")
        session.openTurnRecord(turnID: turn, modelRef: nil)
        let appeared = expectation(description: "Reminder appeared immediately")
        session.uiState.onChange = { key in
            if key == AISession.reminderAttachedKey {
                appeared.fulfill()
            }
        }
        let id = UUID()
        session.attachReminder(id)
        session.attachReminder(id)
        await fulfillment(of: [appeared], timeout: 2)
        let messages = ChatMessageAssembler.assemble(session.messages, turnRecords: session.turnRecords)
        XCTAssertEqual(messages.last?.reminderIDs, [id])
        XCTAssertEqual(messages.last?.status, .streaming)
        XCTAssertNil(session.uiState.pendingDecision)
        session.closeTurnRecord(turnID: turn, outcome: .answered, stage: .finished)
        let saved = ChatMessageAssembler.assemble(session.messages, turnRecords: session.turnRecords)
        XCTAssertEqual(saved.last?.reminderIDs, [id])
        XCTAssertEqual(saved.last?.text, "")
    }

    func testSavedCardShowsCurrentPlanAndOpensItsEditor() throws {
        var plan = AppReminderPlan(kind: "trip", title: "行程", due: Date().addingTimeInterval(7200))
        var message = ChatMessage(role: .assistant, text: "")
        message.reminderIDs = [plan.id]
        let cell = ChatMessageCell(style: .default, reuseIdentifier: nil)
        cell.configure(with: message)
        let button = try XCTUnwrap(cell.contentView.subviews.compactMap { view in
            view as? UIStackView
        }.flatMap(\.arrangedSubviews).compactMap { view in
            view as? UIStackView
        }.flatMap(\.arrangedSubviews).compactMap { view in
            view as? ChatReminderButton
        }.first)
        var opened: UUID?
        cell.onOpenReminder = { id in
            opened = id
        }
        let summary = AppReminderSummary(subject: "去会场", context: "步行", timeLabel: "出发")
        let width = CGSize(width: 306, height: 0)
        let measured = button.systemLayoutSizeFitting(width, withHorizontalFittingPriority: .required,
                                                      verticalFittingPriority: .fittingSizeLevel)
        button.display(plan, summary: summary)
        XCTAssertTrue(button.accessibilityLabel?.contains("行程") == true)
        XCTAssertTrue(button.accessibilityLabel?.contains("出发") == true)
        XCTAssertTrue(button.accessibilityLabel?.contains("去会场") == true)
        let subtitle = button.accessibilityLabel
        plan.minutesBefore = 30
        button.display(plan, summary: summary)
        let actual = button.systemLayoutSizeFitting(width, withHorizontalFittingPriority: .required,
                                                    verticalFittingPriority: .fittingSizeLevel)
        XCTAssertEqual(measured.height, actual.height, accuracy: 1)
        XCTAssertNotEqual(button.accessibilityLabel, subtitle)
        XCTAssertTrue(button.accessibilityLabel?.contains("编辑") == true)
        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(opened, plan.id)
        button.display(nil, summary: nil)
        XCTAssertFalse(button.isEnabled)
    }

    func testEditingActivityNoteAndAlertPreservesReminderIdentityAndPlace() throws {
        let place = AppReminderField(name: "place", label: "地点", options: [.init("A", "原地点")], selection: "A")
        let original = AppReminderPlan(kind: "trip", title: "开会", due: Date().addingTimeInterval(7200), fields: [place])
        let form = AppReminderForm(plan: original)
        let inputs = form.arrangedSubviews.compactMap { view in
            view as? UITextField
        }
        let title = try XCTUnwrap(inputs.first { input in
            input.accessibilityLabel == "提醒事项"
        })
        let note = try XCTUnwrap(inputs.first { input in
            input.accessibilityLabel == "备注"
        })
        title.text = "  "
        try invokeRegisteredAction(title, for: .editingChanged, to: form)
        XCTAssertNotNil(form.plan.validationError(at: Date()))
        title.text = "领取资料"
        try invokeRegisteredAction(title, for: .editingChanged, to: form)
        note.text = "带证件"
        try invokeRegisteredAction(note, for: .editingChanged, to: form)
        XCTAssertEqual(form.plan.title, "领取资料")
        XCTAssertEqual(form.plan.note, "带证件")
        note.text = ""
        try invokeRegisteredAction(note, for: .editingChanged, to: form)
        XCTAssertNil(form.plan.note)
        let alertButton = try XCTUnwrap(form.arrangedSubviews.compactMap { view in
            view as? UIStackView
        }.flatMap(\.arrangedSubviews).compactMap { view in
            view as? UIButton
        }.first { button in
            button.currentTitle?.contains("提醒") == true && button.currentTitle?.contains(":") == true
        })
        alertButton.sendActions(for: .touchUpInside)
        let alertPicker = try XCTUnwrap(form.arrangedSubviews.compactMap { view in
            view as? UIDatePicker
        }.first { picker in
            picker.accessibilityLabel == "提醒时刻"
        })
        XCTAssertFalse(alertPicker.isHidden)
        alertPicker.date = original.due.addingTimeInterval(-1800)
        try invokeRegisteredAction(alertPicker, for: .valueChanged, to: form)
        XCTAssertEqual(form.plan.minutesBefore, 30)
        XCTAssertEqual(form.plan.due, original.due)
        XCTAssertEqual(form.plan.id, original.id)
        XCTAssertEqual(form.plan.fields, original.fields)
        XCTAssertNil(form.plan.validationError(at: Date()))
    }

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
        let dueButton = try XCTUnwrap(form.arrangedSubviews.compactMap { view in
            view as? UIButton
        }.first)
        dueButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(picker.isHidden)
        picker.date = start.addingTimeInterval(1800)
        try invokeRegisteredAction(picker, for: .valueChanged, to: form)
        let settings = try XCTUnwrap(form.arrangedSubviews.compactMap { view in
            view as? UIButton
        }.first { button in
            button.currentTitle?.contains("通知设置") == true
        })
        settings.sendActions(for: .touchUpInside)
        let summaryToggle = try XCTUnwrap(form.arrangedSubviews.compactMap { view in
            view as? UIStackView
        }.flatMap(\.arrangedSubviews).compactMap { view in
            view as? UISwitch
        }.first { toggle in
            toggle.accessibilityLabel == "通知显示事项摘要"
        })
        XCTAssertTrue(summaryToggle.isOn)
        summaryToggle.isOn = false
        try invokeRegisteredAction(summaryToggle, for: .valueChanged, to: form)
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
        try invokeRegisteredAction(button, for: .touchUpInside, to: card)
        guard case .confirmedReminder(let edited) = submitted else {
            return XCTFail("Reminder card did not return the edited plan")
        }
        XCTAssertEqual(edited.hideNotificationSummary, true)
        XCTAssertEqual(edited.eventTime, .exact)
        XCTAssertEqual(edited.id, plan.id)
        XCTAssertEqual(edited.due, picker.date)
        XCTAssertEqual(edited.firstAlert, picker.date.addingTimeInterval(-300))
    }
}
#endif
