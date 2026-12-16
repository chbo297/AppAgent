#if canImport(UIKit)
import UIKit

/// Shared by the conversation card and the reminder list editor.
@MainActor
public final class AppReminderForm: UIStackView {
    public private(set) var plan: AppReminderPlan
    public var didChange: (() -> Void)?
    private let activity = UITextField()
    private let note = UITextField()
    private var fieldButtons: [UIButton] = []
    private let date = UIDatePicker()
    private let dueButton = UIButton(type: .system)
    private let lead = UIButton(type: .system)
    private let minutes = UITextField()
    private let second = UISwitch()
    private let showSummary = UISwitch()
    private let notificationPreview = UILabel()
    private let preview = UIButton(type: .system)
    private let alertPicker = UIDatePicker()

    public init(plan: AppReminderPlan) {
        self.plan = plan
        super.init(frame: .zero)
        axis = .vertical
        spacing = 10
        activity.text = plan.title
        activity.placeholder = "填写提醒事项"
        activity.accessibilityLabel = "提醒事项"
        activity.font = UIFontMetrics(forTextStyle: .title3).scaledFont(for: .boldSystemFont(ofSize: 20))
        activity.rightView = UIImageView(image: UIImage(systemName: "pencil"))
        activity.rightView?.tintColor = ReminderStyle.accent
        activity.rightViewMode = .unlessEditing
        note.text = plan.note
        note.placeholder = "添加备注"
        note.accessibilityLabel = "备注"
        note.font = .preferredFont(forTextStyle: .subheadline)
        note.textColor = .secondaryLabel
        for input in [activity, note] {
            input.adjustsFontForContentSizeCategory = true
            input.clearButtonMode = .whileEditing
            input.returnKeyType = .done
            input.addTarget(self, action: #selector(textChanged), for: .editingChanged)
            input.addTarget(self, action: #selector(finishTextInput), for: .editingDidEndOnExit)
            input.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        addArrangedSubview(activity)

        dueButton.contentHorizontalAlignment = .leading
        dueButton.tintColor = ReminderStyle.accent
        dueButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        dueButton.titleLabel?.adjustsFontForContentSizeCategory = true
        dueButton.titleLabel?.numberOfLines = 0
        dueButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        dueButton.addAction(UIAction { [weak self] _ in
            guard let self else {
                return
            }
            self.alertPicker.isHidden = true
            self.date.isHidden.toggle()
            self.refresh()
        }, for: .touchUpInside)
        addArrangedSubview(dueButton)
        date.datePickerMode = .dateAndTime
        #if targetEnvironment(macCatalyst)
        date.preferredDatePickerStyle = .compact
        #else
        date.preferredDatePickerStyle = .wheels
        #endif
        date.isHidden = true
        date.date = plan.due
        date.tintColor = ReminderStyle.accent
        date.accessibilityLabel = "计划时间"
        date.addTarget(self, action: #selector(dateChanged), for: .valueChanged)
        addArrangedSubview(date)
        for index in plan.fields.indices {
            let button = UIButton(type: .system)
            button.contentHorizontalAlignment = .fill
            button.showsMenuAsPrimaryAction = true
            fieldButtons.append(button)
            configureField(at: index)
            addArrangedSubview(button)
        }
        addArrangedSubview(note)
        lead.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
        lead.titleLabel?.numberOfLines = 0
        lead.titleLabel?.adjustsFontForContentSizeCategory = true
        lead.tintColor = UIColor.label.withAlphaComponent(0.7)
        lead.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        lead.showsMenuAsPrimaryAction = true
        lead.contentHorizontalAlignment = .trailing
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
            self.alertPicker.isHidden = true
            self.minutes.isHidden = false
            self.minutes.text = String(self.plan.minutesBefore)
            self.minutes.becomeFirstResponder()
            self.refresh()
        })
        lead.menu = UIMenu(children: actions)
        minutes.keyboardType = .numberPad
        minutes.borderStyle = .roundedRect
        minutes.accessibilityLabel = "提前分钟数"
        minutes.addTarget(self, action: #selector(minutesChanged), for: .editingChanged)
        minutes.isHidden = true
        preview.contentHorizontalAlignment = .leading
        preview.titleLabel?.numberOfLines = 0
        preview.titleLabel?.font = .preferredFont(forTextStyle: .body)
        preview.titleLabel?.adjustsFontForContentSizeCategory = true
        preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        preview.addAction(UIAction { [weak self] _ in
            guard let self else {
                return
            }
            self.date.isHidden = true
            self.minutes.isHidden = true
            self.endEditing(true)
            self.alertPicker.isHidden.toggle()
            self.refresh()
        }, for: .touchUpInside)
        let timing = UIStackView(arrangedSubviews: [preview, lead])
        timing.spacing = 8
        timing.distribution = .fillEqually
        addArrangedSubview(timing)
        addArrangedSubview(minutes)
        alertPicker.datePickerMode = .dateAndTime
        alertPicker.preferredDatePickerStyle = date.preferredDatePickerStyle
        alertPicker.accessibilityLabel = "提醒时刻"
        alertPicker.addTarget(self, action: #selector(alertChanged), for: .valueChanged)
        alertPicker.isHidden = true
        addArrangedSubview(alertPicker)
        let label = UILabel()
        label.numberOfLines = 0
        label.text = "到点再提醒一次"
        label.font = .preferredFont(forTextStyle: .subheadline)
        let row = UIStackView(arrangedSubviews: [label, second])
        second.isOn = plan.alsoAtDue
        second.accessibilityLabel = label.text
        second.addTarget(self, action: #selector(secondChanged), for: .valueChanged)
        let summaryLabel = UILabel()
        summaryLabel.numberOfLines = 0
        summaryLabel.text = "通知显示事项摘要"
        summaryLabel.font = .preferredFont(forTextStyle: .subheadline)
        showSummary.isOn = plan.hideNotificationSummary != true
        showSummary.accessibilityLabel = summaryLabel.text
        showSummary.addTarget(self, action: #selector(summaryChanged), for: .valueChanged)
        let summaryRow = UIStackView(arrangedSubviews: [summaryLabel, showSummary])
        let disclosure = UIButton(type: .system)
        disclosure.contentHorizontalAlignment = .leading
        disclosure.setTitle("通知设置与预览 ▾", for: .normal)
        disclosure.tintColor = ReminderStyle.accent
        disclosure.addAction(UIAction { [weak self, weak disclosure] _ in
            guard let self else {
                return
            }
            self.notificationPreview.isHidden.toggle()
            row.isHidden = self.notificationPreview.isHidden
            summaryRow.isHidden = self.notificationPreview.isHidden
            disclosure?.setTitle(self.notificationPreview.isHidden ? "通知设置与预览 ▾" : "收起通知设置 ▴", for: .normal)
            self.didChange?()
        }, for: .touchUpInside)
        addArrangedSubview(disclosure)
        row.isHidden = true
        summaryRow.isHidden = true
        addArrangedSubview(row)
        addArrangedSubview(summaryRow)
        notificationPreview.isHidden = true
        notificationPreview.textColor = .secondaryLabel
        notificationPreview.numberOfLines = 0
        notificationPreview.font = .preferredFont(forTextStyle: .footnote)
        addArrangedSubview(notificationPreview)
        refresh()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// A host may offer a lookup in addition to the saved choices for one field.
    public typealias OptionSearch = (@MainActor @escaping (AppReminderField.Option) -> Void) -> Void

    public func enableSearch(for name: String, using search: @escaping OptionSearch) {
        guard let index = plan.fields.firstIndex(where: { field in
            field.name == name
        }) else {
            return
        }
        configureField(at: index, search: search)
    }

    private func configureField(at index: Int, search: OptionSearch? = nil) {
        let field = plan.fields[index]
        let button = fieldButtons[index]
        let parts = field.selected?.label.components(separatedBy: " · ")
        var style = UIButton.Configuration.plain()
        style.title = parts?.first ?? "请选择" + field.label
        style.subtitle = parts.map { values in
            values.dropFirst().joined(separator: " · ")
        }
        style.titleAlignment = .leading
        style.titleLineBreakMode = .byWordWrapping
        style.subtitleLineBreakMode = .byWordWrapping
        style.titlePadding = 4
        style.image = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        style.imagePadding = 8
        style.imagePlacement = .trailing
        style.baseForegroundColor = field.selected == nil ? ReminderStyle.accent : .label
        style.background.backgroundColor = ReminderStyle.accent.withAlphaComponent(0.07)
        style.background.cornerRadius = 12
        style.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.foregroundColor = UIColor.label.withAlphaComponent(0.68)
            return outgoing
        }
        style.contentInsets = .init(top: 12, leading: 12, bottom: 12, trailing: 12)
        button.configuration = style
        button.accessibilityLabel = field.label
        button.accessibilityValue = field.selected?.label ?? "未选择"
        let select: @MainActor (AppReminderField.Option) -> Void = { [weak self] option in
            guard let self else {
                return
            }
            var options = field.options
            if !options.contains(where: { item in
                item.id == option.id
            }) {
                options.insert(option, at: 0)
            }
            self.plan.fields[index] = AppReminderField(name: field.name, label: field.label, options: options, selection: option.id)
            self.configureField(at: index, search: search)
            self.refresh()
        }
        var items = field.options.map { option in
            UIAction(title: option.label, state: option.id == field.selection ? .on : .off) { _ in
                select(option)
            }
        }
        if let search {
            items.append(UIAction(title: "搜索其他" + field.label, image: UIImage(systemName: "magnifyingglass")) { _ in
                search(select)
            })
        }
        button.menu = UIMenu(children: items)
    }

    @objc private func textChanged(_ input: UITextField) {
        let text = input.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if input === activity {
            plan.title = text
        } else {
            plan.note = text.isEmpty ? nil : text
        }
        refresh()
    }

    @objc private func finishTextInput(_ input: UITextField) {
        input.resignFirstResponder()
    }

    @objc private func dateChanged() {
        let clock: Set<Calendar.Component> = [.hour, .minute]
        if Calendar.current.dateComponents(clock, from: date.date) != Calendar.current.dateComponents(clock, from: plan.due) {
            plan.eventTime = .exact
        }
        plan.due = date.date
        refresh()
    }

    @objc private func alertChanged() {
        let seconds = plan.due.timeIntervalSince(alertPicker.date)
        plan.minutesBefore = max(0, Int((seconds / 60).rounded()))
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
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy年M月d日  HH:mm"
        let label = AppReminderStore.shared.notificationSummary?(plan)?.timeLabel ?? ""
        let time = formatter.string(from: plan.due) + (label.isEmpty ? "" : " " + label)
        dueButton.setTitle(time + (date.isHidden ? " ▾" : " ▴"), for: .normal)
        dueButton.accessibilityLabel = "修改时间，" + time
        let validLead = (0...10080).contains(plan.minutesBefore)
        let leadText = plan.minutesBefore == 0 ? "准点" : "提前 \(plan.minutesBefore) 分钟"
        lead.setTitle(validLead ? leadText + " ▾" : "设置提前时间 ▾", for: .normal)
        second.isEnabled = plan.minutesBefore > 0
        let error = plan.completedAt == nil ? plan.validationError(at: Date()) : nil
        preview.tintColor = error == nil ? ReminderStyle.accent : .systemRed
        let alert = error ?? plan.alertText
        preview.setTitle(plan.completedAt == nil ? alert + (alertPicker.isHidden ? " ▾" : " ▴") : "已完成", for: .normal)
        if !alertPicker.isHidden {
            alertPicker.minimumDate = plan.due.addingTimeInterval(-7 * 86400)
            alertPicker.maximumDate = plan.due
            if validLead, abs(alertPicker.date.timeIntervalSince(plan.firstAlert)) >= 1 {
                alertPicker.date = plan.firstAlert
            }
        }
        guard validLead else {
            notificationPreview.text = nil
            didChange?()
            return
        }
        let text = AppReminderStore.shared.notificationText(for: plan, at: plan.firstAlert)
        notificationPreview.text = (["通知预览", text.title, text.subtitle, text.body].filter { line in
            !line.isEmpty
        }).joined(separator: "\n")
        didChange?()
    }
}

enum ReminderStyle {
    static let accent = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.65, green: 0.79, blue: 1, alpha: 1)
            : UIColor(red: 0.07, green: 0.31, blue: 0.69, alpha: 1)
    }
}

private extension AppReminderPlan {
    var cardTitle: String {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["", "事项提醒", "出发提醒"].contains(text),
           let detail = note?.split(whereSeparator: { character in
               "，。；\n".contains(character)
           }).first {
            return String(detail)
        }
        return text.isEmpty ? "提醒" : text
    }

    var alertText: String {
        let formatter = DateFormatter()
        return alerts.map { alert in
            formatter.dateFormat = Calendar.current.isDate(alert, inSameDayAs: due) ? "HH:mm" : "M月d日 HH:mm"
            return formatter.string(from: alert)
        }.joined(separator: "、") + " 提醒"
    }
}

/// Only visible cards read saved plans. Each row stays one line when the plan changes.
final class ChatReminderButton: UIControl {
    var animatesAppearance = false
    private let planID: UUID
    private let title = UILabel()
    private let detail = UILabel()
    private let timing = UILabel()
    private let action = UILabel()
    private let alert = UILabel()
    private let icon = UIImageView()

    init(id: UUID) {
        planID = id
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = .button
        backgroundColor = ReminderStyle.accent.withAlphaComponent(0.08)
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        title.font = .preferredFont(forTextStyle: .headline)
        detail.font = .preferredFont(forTextStyle: .subheadline)
        timing.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .monospacedDigitSystemFont(ofSize: 17, weight: .semibold))
        timing.textColor = ReminderStyle.accent
        action.font = .preferredFont(forTextStyle: .subheadline)
        action.textColor = ReminderStyle.accent
        alert.font = .preferredFont(forTextStyle: .footnote)
        alert.textColor = UIColor.label.withAlphaComponent(0.68)
        for label in [title, detail, timing, action, alert] {
            label.adjustsFontForContentSizeCategory = true
            label.text = "提醒"
        }
        icon.image = UIImage(systemName: "bell")
        action.setContentCompressionResistancePriority(.required, for: .horizontal)
        action.setContentHuggingPriority(.required, for: .horizontal)
        let heading = UIStackView(arrangedSubviews: [title, action])
        heading.spacing = 12
        icon.tintColor = ReminderStyle.accent
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let subject = UIStackView(arrangedSubviews: [icon, detail])
        subject.alignment = .center
        subject.spacing = 6
        let content = UIStackView(arrangedSubviews: [heading, subject, timing, alert])
        content.axis = .vertical
        content.spacing = 6
        content.setCustomSpacing(10, after: subject)
        content.isUserInteractionEnabled = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isHighlighted: Bool {
        didSet {
            alpha = isHighlighted ? 0.65 : 1
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: AppReminderStore.didChange, object: nil)
        if window != nil {
            center.addObserver(self, selector: #selector(refresh), name: AppReminderStore.didChange, object: nil)
            refresh()
            if animatesAppearance, !UIAccessibility.isReduceMotionEnabled {
                animatesAppearance = false
                let rise = CABasicAnimation(keyPath: "transform.translation.y")
                rise.fromValue = 14
                rise.toValue = 0
                rise.duration = 0.24
                rise.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(rise, forKey: "reminder.appear")
            }
        }
    }

    @objc private func refresh() {
        let store = AppReminderStore.shared
        do {
            let plan = try store.plans().first { item in
                item.id == planID
            }
            display(plan, summary: plan.flatMap { item in
                store.notificationSummary?(item)
            })
        } catch {
            display(nil, summary: nil, unavailable: true)
        }
    }

    func display(_ plan: AppReminderPlan?, summary: AppReminderSummary?, unavailable: Bool = false) {
        isEnabled = plan != nil || unavailable
        icon.image = UIImage(systemName: summary == nil ? "bell" : "mappin.and.ellipse")
        if let plan {
            let date = DateFormatter()
            date.dateFormat = "M月d日  HH:mm"
            title.text = plan.cardTitle
            detail.text = summary?.subject ?? (plan.note == title.text ? nil : plan.note) ?? "本机提醒"
            action.text = plan.completedAt == nil ? "编辑" : "查看"
            timing.text = [date.string(from: plan.due), summary?.timeLabel, summary?.context].compactMap { value in
                value?.isEmpty == false ? value : nil
            }.joined(separator: "  ")
            alert.text = plan.completedAt == nil ? "已保存  ·  " + plan.alertText : "已完成"
        } else {
            title.text = unavailable ? "提醒" : "提醒已移除"
            detail.text = unavailable ? "暂时无法读取，轻点查看" : "不再提醒"
            action.text = unavailable ? "查看" : " "
            timing.text = " "
            alert.text = " "
        }
        accessibilityLabel = [title, detail, timing, alert, action].compactMap(\.text).joined(separator: "，")
    }
}
#endif
