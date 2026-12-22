#if canImport(UIKit)
import Darwin
import UIKit

/// One numeric reading. The host normalizes sampledAt to the device clock before publishing.
public struct AppAgentWorkspaceMetricSample: Equatable, Sendable {
    public let value: Double
    public let sampledAt: Date

    public init(value: Double, sampledAt: Date) {
        self.value = value
        self.sampledAt = sampledAt
    }
}

/// The host owns read authorization, the measurement, and any upstream resource.
@MainActor
public protocol AppAgentWorkspaceMetricSource: AnyObject {
    /// Use the supplied session for access checks. Replay its latest available sample on subscribe.
    /// The returned closure releases this listener and any upstream work it owns.
    func subscribe(
        for session: AISession,
        receive: @escaping @MainActor (AppAgentWorkspaceMetricSample) -> Void
    ) -> @MainActor () -> Void
}

/// An opt-in native workspace slot for one host metric. Multiple fixed copies share its subscription.
@MainActor
public final class AppAgentWorkspaceMetricSlot: NSObject, AppAgentWorkspaceSlotView, UIScrollViewDelegate {
    private struct Origin: Equatable {
        static let messageKey = "metricMessageID"
        static let callKey = "metricToolCallID"

        let messageID: String
        let toolCallID: String

        var content: [String: String] {
            [Self.messageKey: messageID, Self.callKey: toolCallID]
        }

        func resolve(in session: AISession) -> (AIAgentMessage, AIAgentMessage.ToolCallResult)? {
            guard let message = session.messages.first(where: {
                $0.id == messageID
            }),
                  message.messageType == .toolResult else {
                return nil
            }
            for part in message.content {
                if case .toolResult(let result) = part, result.toolCallId == toolCallID, !result.isError {
                    return (message, result)
                }
            }
            return nil
        }
    }

    private struct Binding {
        let session: AISession
        let runID: UUID?
        let origin: Origin?
    }

    private struct Reading {
        let value: String
        let detail: String
        let expired: Bool
    }

    private static let pinsKey = "metricPins"
    private static let pinLimit = 30

    public let view: UIView
    private let slotName: String
    private let source: any AppAgentWorkspaceMetricSource
    private let unit: String
    private let freshFor: TimeInterval
    private let scroll = MetricScrollView()
    private let cards = UIStackView()
    private let trace = UILabel()
    private let notice = UILabel()
    private let pinButton = WorkspaceActionButton(type: .system)
    private let undoButton = WorkspaceActionButton(type: .system)
    private let timeFormatter = DateFormatter()
    private let numberFormatter = NumberFormatter()

    private var binding: Binding?
    private var isActive = false
    private var pins: [UUID] = []
    private var previousPins: [UUID]?
    private var rows: [UUID: MetricRow] = [:]
    private var subscriptionID: UUID?
    private var cancelSubscription: (@MainActor () -> Void)?
    private var latest: AppAgentWorkspaceMetricSample?
    private var reading: Reading?
    private var refreshTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?

    struct RefreshTiming {
        let start: CFTimeInterval
        let end: CFTimeInterval
        let formatDuration: TimeInterval
        let cpuNanoseconds: UInt64
    }

    // The opt-in benchmark records app work separately from layout and frame timing.
    var onMetricRefresh: ((AppAgentWorkspaceMetricSample, RefreshTiming) -> Void)?

    public init(slotName: String, title: String, unit: String, freshFor: TimeInterval = 60,
                source: any AppAgentWorkspaceMetricSource) {
        self.view = UIView()
        self.slotName = slotName
        self.source = source
        self.unit = unit
        self.freshFor = freshFor.isFinite && freshFor > 0 ? freshFor : 60
        super.init()
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .medium
        numberFormatter.maximumFractionDigits = 2
        setUpView(title: title)
    }

    /// Call after the tool result has been committed to this session. The host maps this slot to its
    /// metric. This selects the slot and hides the current H5 layer without deleting its contents.
    public static func prepare(in session: AISession, slot name: String, sourceMessageID: String, toolCallID: String) throws {
        let origin = Origin(messageID: sourceMessageID, toolCallID: toolCallID)
        guard SessionWorkspaceLimits.isValidSlotName(name), origin.resolve(in: session) != nil else {
            throw SessionWorkspaceError("无法在此会话中找到可固定的工具原消息。")
        }
        try session.updateWorkspace { workspace in
            for key in workspace.slots.keys where key != name {
                workspace.slots[key]?.isShown = false
            }
            var slot = workspace.slots[name] ?? SessionWorkspace.Slot()
            if slot.content != origin.content {
                slot.content = origin.content
                slot.state.removeValue(forKey: pinsKey)
            }
            slot.isShown = true
            workspace.slots[name] = slot
            workspace.h5.isShown = false
            workspace.isShown = true
        }
    }

    public func bind(session: AISession, content: [String: String], state: [String: String]) throws {
        let origin: Origin?
        if let messageID = content[Origin.messageKey], let callID = content[Origin.callKey] {
            origin = Origin(messageID: messageID, toolCallID: callID)
        } else {
            origin = nil
        }
        let restored = try Self.decodePins(state[Self.pinsKey])
        let runID = session.workspaceWindowContents().1
        if binding?.session !== session || binding?.origin != origin || binding?.runID != runID {
            stopSubscription()
            latest = nil
            reading = nil
            previousPins = nil
            trace.isHidden = true
        } else if restored != pins {
            previousPins = nil
        }
        binding = Binding(session: session, runID: runID, origin: origin)
        applyPins(restored)
    }

    public func workspaceActivityDidChange(isActive: Bool) {
        guard self.isActive != isActive else {
            return
        }
        self.isActive = isActive
        updateSubscription()
        renderReading()
    }

    public func unbind() {
        isActive = false
        stopSubscription()
        binding = nil
        latest = nil
        reading = nil
        previousPins = nil
        trace.text = nil
        trace.isHidden = true
        applyPins([])
    }

    public func dispose() {
        unbind()
    }

    public func safeAreaDidChange(_ insets: UIEdgeInsets) {
        scroll.contentInset = UIEdgeInsets(top: insets.top + 56, left: insets.left,
                                           bottom: insets.bottom + 68, right: insets.right)
        scroll.verticalScrollIndicatorInsets = scroll.contentInset
    }

    private static func decodePins(_ encoded: String?) throws -> [UUID] {
        guard let encoded, !encoded.isEmpty else {
            return []
        }
        let parts = encoded.split(separator: ",", omittingEmptySubsequences: false)
        let decoded = parts.compactMap {
            UUID(uuidString: String($0))
        }
        guard parts.count <= pinLimit, decoded.count == parts.count, Set(decoded).count == decoded.count else {
            throw SessionWorkspaceError("固定组件配置不完整。")
        }
        return decoded
    }

    private func changePins(_ next: [UUID], undo: Bool = false) {
        guard isActive, let binding, let origin = binding.origin else {
            return
        }
        let old = pins
        do {
            try binding.session.withWorkspaceBinding(binding.runID) {
                _ = try binding.session.updateWorkspace { workspace in
                    guard workspace.isShown, workspace.shownSlot == slotName,
                          var slot = workspace.slots[slotName], slot.content == origin.content,
                          try Self.decodePins(slot.state[Self.pinsKey]) == old else {
                        throw SessionWorkspaceError("工作区已切换，请在当前页面重试。")
                    }
                    slot.state[Self.pinsKey] = next.isEmpty ? nil : next.map(\.uuidString).joined(separator: ",")
                    workspace.slots[slotName] = slot
                }
            }
        } catch {
            notice.text = error.localizedDescription
            return
        }
        previousPins = undo ? nil : old
        applyPins(next)
    }

    private func applyPins(_ next: [UUID]) {
        let keep = Set(next)
        for id in pins where !keep.contains(id) {
            rows.removeValue(forKey: id)?.removeFromSuperview()
        }
        pins = next
        for (index, id) in next.enumerated() where rows[id] == nil {
            let row = MetricRow()
            row.removeButton.addAction(UIAction { [weak self] _ in
                guard let self else {
                    return
                }
                self.changePins(self.pins.filter {
                    $0 != id
                })
            }, for: .touchUpInside)
            rows[id] = row
            cards.insertArrangedSubview(row, at: index)
        }
        if isActive {
            view.layoutIfNeeded()
        }
        let hasOrigin = binding.flatMap {
            $0.origin?.resolve(in: $0.session)
        } != nil
        pinButton.isEnabled = hasOrigin && next.count < Self.pinLimit
        undoButton.isEnabled = previousPins != nil
        if !hasOrigin {
            notice.text = "原消息不可用"
        } else if next.isEmpty {
            notice.text = "固定原消息中的指标以开始更新。"
        } else {
            notice.text = "已固定 \(next.count) 个副本"
        }
        updateSubscription()
        renderReading()
    }

    private func toggleTrace() {
        if !trace.isHidden {
            trace.isHidden = true
            return
        }
        if let binding, let (message, result) = binding.origin?.resolve(in: binding.session) {
            trace.text = "\(timeFormatter.string(from: message.createdAt)) · \(message.id)\n\(result.content)"
        } else {
            trace.text = "原消息已不可用。"
        }
        trace.isHidden = false
    }

    private func updateSubscription() {
        guard isActive, !pins.isEmpty, let binding, binding.origin?.resolve(in: binding.session) != nil else {
            stopSubscription()
            return
        }
        guard subscriptionID == nil else {
            return
        }
        let id = UUID()
        subscriptionID = id
        let cancel = source.subscribe(for: binding.session) { [weak self] sample in
            guard let self, self.subscriptionID == id else {
                return
            }
            self.receive(sample)
        }
        if subscriptionID == id {
            cancelSubscription = cancel
        } else {
            cancel()
        }
    }

    private func stopSubscription() {
        subscriptionID = nil
        let cancel = cancelSubscription
        cancelSubscription = nil
        refreshTask?.cancel()
        refreshTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        cancel?()
    }

    private func receive(_ sample: AppAgentWorkspaceMetricSample) {
        guard sample.value.isFinite, sample.sampledAt.timeIntervalSinceReferenceDate.isFinite,
              sample.sampledAt <= Date(),
              latest.map({
                  sample.sampledAt > $0.sampledAt
              }) ?? true else {
            return
        }
        latest = sample
        guard refreshTask == nil else {
            return
        }
        refreshTask = Task { @MainActor [weak self] in
            // Bound UIKit work during a burst and paint only the newest accepted reading.
            try? await Task.sleep(nanoseconds: 33_000_000)
            guard !Task.isCancelled, let self else {
                return
            }
            self.refreshTask = nil
            self.renderReading(measureSample: true)
        }
    }

    private func renderReading(measureSample: Bool = false) {
        guard isActive, !rows.isEmpty else {
            return
        }
        let measure = measureSample ? onMetricRefresh : nil
        let started = measure == nil ? 0 : CACurrentMediaTime()
        let cpuStarted = measure == nil ? 0 : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        expiryTask?.cancel()
        expiryTask = nil
        guard let latest else {
            reading = Reading(value: "—", detail: "等待样本", expired: false)
            applyVisibleReading()
            return
        }

        let age = max(0, Date().timeIntervalSince(latest.sampledAt))
        let expired = age >= freshFor
        let value = (numberFormatter.string(from: NSNumber(value: latest.value)) ?? String(latest.value)) + unit
        let timestamp = timeFormatter.string(from: latest.sampledAt)
        let detail = expired ? "已过期 · 末次采样 \(timestamp)" : "最新 · 采样于 \(timestamp)"
        let formatted = measure == nil ? 0 : CACurrentMediaTime()
        reading = Reading(value: value, detail: detail, expired: expired)
        applyVisibleReading()
        if !expired, subscriptionID != nil {
            let remaining = min(3_600, freshFor - age)
            expiryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else {
                    return
                }
                self?.renderReading()
            }
        }
        if let measure {
            measure(latest, RefreshTiming(
                start: started, end: CACurrentMediaTime(), formatDuration: formatted - started,
                cpuNanoseconds: clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStarted
            ))
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        applyVisibleReading()
    }

    private func applyVisibleReading() {
        guard isActive, let reading else {
            return
        }
        let viewport = scroll.bounds
        for row in rows.values where row.convert(row.bounds, to: scroll).intersects(viewport) {
            row.apply(value: reading.value, detail: reading.detail, expired: reading.expired)
        }
    }

    private func setUpView(title: String) {
        view.backgroundColor = .systemGroupedBackground
        view.accessibilityIdentifier = "workspace-metric-slot"
        scroll.accessibilityIdentifier = "workspace-metric-scroll"
        scroll.delegate = self
        scroll.onSizeChange = { [weak self] in
            self?.applyVisibleReading()
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        view.addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        cards.axis = .vertical
        cards.spacing = 12

        let heading = UILabel()
        heading.text = title
        heading.font = .preferredFont(forTextStyle: .title1)
        heading.adjustsFontForContentSizeCategory = true
        heading.numberOfLines = 0
        heading.accessibilityTraits.insert(.header)
        notice.numberOfLines = 0
        notice.font = .preferredFont(forTextStyle: .subheadline)
        notice.textColor = .secondaryLabel
        notice.accessibilityIdentifier = "workspace-metric-notice"
        trace.numberOfLines = 0
        trace.font = .preferredFont(forTextStyle: .footnote)
        trace.adjustsFontForContentSizeCategory = true
        trace.accessibilityIdentifier = "workspace-metric-origin"
        trace.isHidden = true

        configure(pinButton, title: "固定此结果", id: "workspace-metric-pin") { [weak self] in
            guard let self, self.pins.count < Self.pinLimit, let binding = self.binding,
                  binding.origin?.resolve(in: binding.session) != nil else {
                return
            }
            self.changePins(self.pins + [UUID()])
        }
        configure(undoButton, title: "撤销", id: "workspace-metric-undo") { [weak self] in
            guard let self, let previous = self.previousPins else {
                return
            }
            self.changePins(previous, undo: true)
        }
        let traceButton = WorkspaceActionButton(type: .system)
        configure(traceButton, title: "查看原消息", id: "workspace-metric-trace") { [weak self] in
            self?.toggleTrace()
        }

        let controls = UIStackView(arrangedSubviews: [pinButton, undoButton, traceButton])
        controls.distribution = .fillProportionally
        controls.spacing = 8
        for item in [heading, controls, trace, notice, cards] {
            stack.addArrangedSubview(item)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40)
        ])
    }

    private func configure(_ button: UIButton, title: String, id: String, action: @escaping @MainActor () -> Void) {
        button.setTitle(title, for: .normal)
        button.accessibilityIdentifier = id
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.addAction(UIAction { _ in
            action()
        }, for: .touchUpInside)
    }

    private final class MetricRow: UIStackView {
        let valueLabel = UILabel()
        let detailLabel = UILabel()
        let removeButton = WorkspaceActionButton(type: .system)

        init() {
            super.init(frame: .zero)
            axis = .vertical
            spacing = 4
            alignment = .fill
            isLayoutMarginsRelativeArrangement = true
            directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 8, trailing: 16)
            backgroundColor = .secondarySystemGroupedBackground
            layer.cornerRadius = 16

            valueLabel.accessibilityIdentifier = "workspace-metric-value"
            valueLabel.text = "—"
            detailLabel.accessibilityIdentifier = "workspace-metric-freshness"
            detailLabel.text = "等待样本"
            detailLabel.textColor = .secondaryLabel
            removeButton.setTitle("移除", for: .normal)
            removeButton.contentHorizontalAlignment = .leading
            removeButton.accessibilityIdentifier = "workspace-metric-remove"
            removeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            let value = ReadoutLine(valueLabel, style: .title1, baseFont: .monospacedDigitSystemFont(ofSize: 34, weight: .semibold))
            let detail = ReadoutLine(detailLabel, style: .subheadline)
            for item in [value, detail, removeButton] {
                addArrangedSubview(item)
            }
        }

        required init(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func apply(value: String, detail: String, expired: Bool) {
            if valueLabel.text != value {
                valueLabel.text = value
            }
            if detailLabel.text != detail {
                detailLabel.text = detail
                detailLabel.textColor = expired ? .systemOrange : .secondaryLabel
            }
        }
    }

    private final class MetricScrollView: UIScrollView {
        var onSizeChange: (() -> Void)?
        private var reportedViewportSize = CGSize.zero
        private var reportedContentSize = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            if reportedViewportSize != bounds.size || reportedContentSize != contentSize {
                reportedViewportSize = bounds.size
                reportedContentSize = contentSize
                onSizeChange?()
            }
        }
    }

    /// Labels can change intrinsic width on every sample. Size the outer line from its font so the
    /// scrolling stack's constraints do not depend on the current reading.
    private final class ReadoutLine: UIView {
        private let label: UILabel
        private let style: UIFont.TextStyle
        private let baseFont: UIFont?

        init(_ label: UILabel, style: UIFont.TextStyle, baseFont: UIFont? = nil) {
            self.label = label
            self.style = style
            self.baseFont = baseFont
            super.init(frame: .zero)
            addSubview(label)
            updateFont()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: ceil(label.font.lineHeight) + 2)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            label.frame = bounds
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
                updateFont()
            }
        }

        private func updateFont() {
            if let baseFont {
                label.font = UIFontMetrics(forTextStyle: style).scaledFont(for: baseFont, compatibleWith: traitCollection)
            } else {
                label.font = .preferredFont(forTextStyle: style, compatibleWith: traitCollection)
            }
            invalidateIntrinsicContentSize()
        }
    }
}
#endif
