#if canImport(UIKit)
import UIKit

/// Shared by the conversation card and the reminder list editor.
@MainActor
public final class AppReminderForm: UIStackView {
    public private(set) var plan: AppReminderPlan
    public var didChange: (() -> Void)?
    private let date = UIDatePicker()
    private let lead = UIButton(type: .system)
    private let minutes = UITextField()
    private let second = UISwitch()
    private let showSummary = UISwitch()
    private let notificationPreview = UILabel()
    private let preview = UILabel()

    public init(plan: AppReminderPlan) {
        self.plan = plan
        super.init(frame: .zero)
        axis = .vertical
        spacing = 8
        for index in plan.fields.indices {
            let field = plan.fields[index]
            let button = UIButton(type: .system)
            button.contentHorizontalAlignment = .leading
            button.titleLabel?.numberOfLines = 0
            button.setTitle(field.selected?.label ?? "请选择" + field.label, for: .normal)
            button.accessibilityLabel = field.label
            button.showsMenuAsPrimaryAction = true
            button.menu = UIMenu(children: field.options.map { option in
                UIAction(title: option.label) { [weak self, weak button] _ in
                    self?.plan.fields[index].selection = option.id
                    button?.setTitle(option.label, for: .normal)
                    self?.refresh()
                }
            })
            addArrangedSubview(button)
        }
        date.datePickerMode = .dateAndTime
        date.preferredDatePickerStyle = .compact
        date.date = plan.due
        date.accessibilityLabel = "计划时间"
        date.addTarget(self, action: #selector(dateChanged), for: .valueChanged)
        addArrangedSubview(date)
        lead.showsMenuAsPrimaryAction = true
        lead.contentHorizontalAlignment = .left
        var actions = [0, 5, 10, 15, 30, 60].map { value in
            UIAction(title: value == 0 ? "准点" : "提前 \(value) 分钟") { [weak self] _ in
                self?.plan.minutesBefore = value
                self?.minutes.isHidden = true
                self?.refresh()
            }
        }
        actions.append(UIAction(title: "自定义分钟数") { [weak self] _ in
            guard let self else {
                return
            }
            self.minutes.isHidden = false
            self.minutes.text = String(self.plan.minutesBefore)
            self.minutes.becomeFirstResponder()
            self.refresh()
        })
        lead.menu = UIMenu(children: actions)
        addArrangedSubview(lead)
        minutes.keyboardType = .numberPad
        minutes.borderStyle = .roundedRect
        minutes.accessibilityLabel = "提前分钟数"
        minutes.addTarget(self, action: #selector(minutesChanged), for: .editingChanged)
        minutes.isHidden = true
        addArrangedSubview(minutes)
        let label = UILabel()
        label.text = "到点再提醒一次"
        label.font = .preferredFont(forTextStyle: .subheadline)
        let row = UIStackView(arrangedSubviews: [label, second])
        second.isOn = plan.alsoAtDue
        second.accessibilityLabel = label.text
        second.addTarget(self, action: #selector(secondChanged), for: .valueChanged)
        addArrangedSubview(row)
        let summaryLabel = UILabel()
        summaryLabel.text = "通知显示事项摘要"
        summaryLabel.font = .preferredFont(forTextStyle: .subheadline)
        showSummary.isOn = plan.hideNotificationSummary != true
        showSummary.accessibilityLabel = summaryLabel.text
        showSummary.addTarget(self, action: #selector(summaryChanged), for: .valueChanged)
        addArrangedSubview(UIStackView(arrangedSubviews: [summaryLabel, showSummary]))
        preview.numberOfLines = 0
        preview.font = .preferredFont(forTextStyle: .footnote)
        preview.textColor = .secondaryLabel
        addArrangedSubview(preview)
        notificationPreview.numberOfLines = 0
        notificationPreview.font = .preferredFont(forTextStyle: .footnote)
        addArrangedSubview(notificationPreview)
        refresh()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func dateChanged() {
        let clock: Set<Calendar.Component> = [.hour, .minute]
        if Calendar.current.dateComponents(clock, from: date.date) != Calendar.current.dateComponents(clock, from: plan.due) {
            plan.eventTime = .exact
        }
        plan.due = date.date
        refresh()
    }

    @objc private func minutesChanged() {
        plan.minutesBefore = Int(minutes.text ?? "") ?? -1
        refresh()
    }

    @objc private func secondChanged() {
        plan.alsoAtDue = second.isOn
        refresh()
    }

    @objc private func summaryChanged() {
        plan.hideNotificationSummary = !showSummary.isOn
        refresh()
    }

    private func refresh() {
        lead.setTitle(plan.minutesBefore == 0 ? "准点提醒 ▾" : "提前 \(max(0, plan.minutesBefore)) 分钟提醒 ▾", for: .normal)
        second.isEnabled = plan.minutesBefore > 0
        preview.text = plan.validationError(at: Date()) ?? "提醒时间　" + plan.alerts.map { date in
            date.formatted(date: .abbreviated, time: .shortened)
        }.joined(separator: "、")
        let text = AppReminderStore.shared.notificationText(for: plan, at: plan.firstAlert)
        notificationPreview.text = (["通知预览", text.title, text.subtitle, text.body].filter { line in
            !line.isEmpty
        }).joined(separator: "\n")
        didChange?()
    }
}
#endif
