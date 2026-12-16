#if canImport(UIKit)
import UIKit

extension AgentUI {
    public var canPresentSuggestion: Bool {
        let vc = viewController
        let bar = vc.inputBar
        guard isVisible, vc.hasLaidOutInputBar, bar.window != nil, vc.presentedViewController == nil,
              vc.quickActionsView == nil, vc.voiceInputOrientation == nil, !bar.isShowingAttachmentPanel,
              !bar.textView.isFirstResponder, !vc.uiBinding.isWorkspaceVisible,
              session?.isRunning != true, session?.uiState.pendingDecision == nil else {
            return false
        }
        if bar.isCollapsed {
            return true
        }
        return bar.text.isEmpty && bar.attachments.isEmpty && vc.recentPhotoSelections.isEmpty &&
            (vc.chatPanelCoordinator.isFullyCollapsed || session?.messages.isEmpty == true)
    }

    public func dismissSuggestion() {
        suggestionBubble?.removeFromSuperview()
        suggestionBubble = nil
    }

    /// The accessory follows the input bar, without changing the bar's hit testing or drag gestures.
    public func presentSuggestion(_ message: AppInboxMessage, symbol: String, action: String,
                                  onOpen: @escaping () -> Void, onClose: @escaping () -> Void) -> Bool {
        guard canPresentSuggestion, let root = viewController.viewIfLoaded, suggestionBubble == nil else {
            return false
        }
        let bar = viewController.inputBar
        let anchor = bar.convert(bar.bounds, to: root)
        let bounds = root.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 12, dy: 8)
        let width = min(324, bounds.width)
        guard width >= 232 else {
            return false
        }
        let bubble = AppSuggestionBubble(message: message, symbol: symbol, action: action)
        let size = bubble.systemLayoutSizeFitting(CGSize(width: width, height: 0),
                                                  withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let right = anchor.midX > bounds.midX
        let x = min(bounds.maxX - width, max(bounds.minX, right ? anchor.maxX - width : anchor.minX))
        let above = anchor.minY - size.height - 12 >= bounds.minY
        let y = above ? anchor.minY - size.height - 12 : anchor.maxY + 12
        guard y >= bounds.minY, y + size.height <= bounds.maxY else {
            return false
        }
        bubble.frame = CGRect(x: x, y: y, width: width, height: size.height)
        let center = bar.menuButton.convert(bar.menuButton.bounds, to: root).midX
        bubble.pointTo(x: max(24, min(width - 24, center - x)), above: above)
        bubble.addAction(UIAction { [weak self] _ in
            self?.dismissSuggestion()
            onOpen()
        }, for: .touchUpInside)
        bubble.close.addAction(UIAction { [weak self] _ in
            self?.dismissSuggestion()
            onClose()
        }, for: .touchUpInside)
        root.addSubview(bubble)
        suggestionBubble = bubble
        if !UIAccessibility.isReduceMotionEnabled {
            bubble.alpha = 0
            UIView.animate(withDuration: 0.18, delay: 0, options: .allowUserInteraction) {
                bubble.alpha = 1
            }
        }
        return true
    }

    public func containsSuggestionTouch(_ touch: UITouch) -> Bool {
        guard let bubble = suggestionBubble else {
            return false
        }
        return touch.view?.isDescendant(of: bubble) == true
    }
}

private final class AppSuggestionBubble: UIControl {
    let close = UIButton(type: .system)

    init(message: AppInboxMessage, symbol: String, action: String) {
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        layer.shadowRadius = 9
        layer.shadowOffset = CGSize(width: 0, height: 3)
        layer.shadowOpacity = 0.16
        layer.shadowColor = UIColor.black.cgColor
        let glyph = UIImageView(image: UIImage(systemName: symbol))
        glyph.contentMode = .center
        glyph.tintColor = ReminderStyle.accent
        glyph.backgroundColor = ReminderStyle.accent.withAlphaComponent(0.09)
        glyph.layer.cornerRadius = 18
        let title = UILabel()
        title.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 16, weight: .semibold))
        title.numberOfLines = 2
        title.text = message.title
        let detail = UILabel()
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.textColor = .secondaryLabel
        detail.numberOfLines = 0
        detail.text = message.detail
        let verb = UILabel()
        verb.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13, weight: .semibold))
        verb.textColor = ReminderStyle.accent
        verb.text = action + " ›"
        verb.setContentCompressionResistancePriority(.required, for: .horizontal)
        let line = UIStackView(arrangedSubviews: [detail, verb])
        line.axis = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical : .horizontal
        line.spacing = 8
        line.alignment = .leading
        let copy = UIStackView(arrangedSubviews: [title, line])
        copy.axis = .vertical
        copy.spacing = 4
        let row = UIStackView(arrangedSubviews: [glyph, copy])
        row.isUserInteractionEnabled = false
        row.spacing = 10
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        close.translatesAutoresizingMaskIntoConstraints = false
        close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13)), for: .normal)
        close.tintColor = .secondaryLabel
        close.accessibilityLabel = "关闭建议"
        addSubview(close)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: close.leadingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13),
            glyph.widthAnchor.constraint(equalToConstant: 36),
            glyph.heightAnchor.constraint(equalToConstant: 36),
            close.widthAnchor.constraint(equalToConstant: 44),
            close.heightAnchor.constraint(equalToConstant: 44),
            close.topAnchor.constraint(equalTo: topAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
        accessibilityIdentifier = "appagent.suggestion"
        accessibilityTraits = .button
        accessibilityLabel = [message.title, message.detail, action].joined(separator: "，")
        isAccessibilityElement = true
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "关闭建议") { [weak self] _ in
            self?.close.sendActions(for: .touchUpInside)
            return true
        }]
    }

    func pointTo(x: CGFloat, above: Bool) {
        let tip = UIView(frame: CGRect(x: x - 6, y: above ? bounds.height - 7 : -5, width: 12, height: 12))
        tip.transform = CGAffineTransform(rotationAngle: .pi / 4)
        tip.layer.cornerRadius = 3
        tip.isUserInteractionEnabled = false
        tip.backgroundColor = backgroundColor
        insertSubview(tip, at: 0)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
#endif
