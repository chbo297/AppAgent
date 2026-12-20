//
//  AppAgentPageToggleButton.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

/// 展开 / 收起宿主配套页面的按钮。对话面板顶栏和宿主页面用同一个控件，两处长得一样。
///
/// 展开时，强调色色块居中填满窗口，四边等距；收起时，色块折成顶端一条细线。
public final class AppAgentPageToggleButton: UIControl {

    public enum Style {
        /// 放在对话面板顶栏里，与旁边的圆形按钮同底色。
        case bar
        /// 浮在网页或原生插槽之上，用毛玻璃底保证在任何背景上都看得清。
        case floating
    }

    /// 读屏名称，例如「工作区页面」；状态与动作由控件拼成「已展开，轻点收起」。
    public var accessibilityName: String = "页面" {
        didSet {
            updateAccessibility()
        }
    }

    public private(set) var isExpanded = false

    public static let visualSize: CGFloat = 36

    private var style: Style
    private let backgroundView: UIVisualEffectView?
    private let glyph = AppAgentPageToggleGlyph()

    public convenience init(style: Style) {
        self.init(style: style, showsBackground: true)
    }

    init(style: Style, showsBackground: Bool) {
        self.style = style
        backgroundView = showsBackground ? UIVisualEffectView(effect: nil) : nil
        super.init(frame: CGRect(x: 0, y: 0, width: Self.visualSize, height: Self.visualSize))
        updateBackgroundStyle()
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    /// 由页面绑定位置及其保存动作。切换所有者时丢弃未完成的拖动。
    public private(set) var floatingPosition: SessionWorkspace.TogglePosition?
    private var savePosition: ((SessionWorkspace.TogglePosition) throws -> Void)?
    var onFloatingMove: ((CGPoint) -> Void)?
    private var dragOrigin: CGPoint?
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(moveButton(_:)))

    func setStyle(_ style: Style) {
        guard self.style != style else {
            return
        }
        self.style = style
        if style == .bar {
            pan.isEnabled = false
            dragOrigin = nil
            floatingPosition = nil
            savePosition = nil
            onFloatingMove = nil
        }
        updateBackgroundStyle()
        applyColors()
    }

    private func updateBackgroundStyle() {
        guard let backgroundView else {
            return
        }
        backgroundView.effect = style == .floating ? UIBlurEffect(style: .systemThinMaterial) : nil
        backgroundView.layer.borderWidth = 0
        backgroundView.backgroundColor = .clear
    }

    public func bindFloatingPosition(_ position: SessionWorkspace.TogglePosition?,
                                     onDock: @escaping (SessionWorkspace.TogglePosition) throws -> Void) {
        guard style == .floating else {
            return
        }
        if pan.view == nil {
            pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan)
        }
        pan.isEnabled = false
        dragOrigin = nil
        layer.removeAnimation(forKey: "position")
        floatingPosition = position
        savePosition = onDock
        pan.isEnabled = true
        layoutFloatingPosition()
    }

    /// 容器在 viewDidLayoutSubviews 中调用，旋转或安全区变化时保留同一条边和沿边比例。
    public func layoutFloatingPosition() {
        guard style == .floating, let superview, savePosition != nil else {
            return
        }
        let limits = centerLimits(in: superview)
        if dragOrigin != nil {
            moveFloatingCenter(to: clampedCenter(center, in: limits))
        } else {
            let position = floatingPosition ?? .init(edge: .left, fraction: 0)
            moveFloatingCenter(to: position.center(in: limits))
        }
    }

    private func moveFloatingCenter(to position: CGPoint) {
        guard center != position else {
            return
        }
        center = position
        onFloatingMove?(position)
    }

    private func centerLimits(in container: UIView) -> CGRect {
        let safe = container.safeAreaLayoutGuide.layoutFrame
        let margin = Self.visualSize / 2 + 10
        let dx = min(margin, safe.width / 2)
        let dy = min(margin, safe.height / 2)
        return safe.insetBy(dx: dx, dy: dy)
    }

    private func clampedCenter(_ point: CGPoint, in limits: CGRect) -> CGPoint {
        CGPoint(x: AppAgentGeometry.clamp(point.x, limits.minX, limits.maxX),
                y: AppAgentGeometry.clamp(point.y, limits.minY, limits.maxY))
    }

    @objc private func moveButton(_ gesture: UIPanGestureRecognizer) {
        guard let superview else {
            return
        }
        switch gesture.state {
        case .began:
            dragOrigin = layer.presentation()?.position ?? center
            layer.removeAnimation(forKey: "position")
            fallthrough
        case .changed, .ended:
            guard let dragOrigin else {
                return
            }
            let delta = gesture.translation(in: superview)
            let limits = centerLimits(in: superview)
            let position = CGPoint(x: dragOrigin.x + delta.x, y: dragOrigin.y + delta.y)
            moveFloatingCenter(to: clampedCenter(position, in: limits))
            if gesture.state == .ended {
                self.dragOrigin = nil
                let next = SessionWorkspace.TogglePosition.nearest(to: center, in: limits)
                do {
                    try savePosition?(next)
                    floatingPosition = next
                } catch {
                    Logger.warning("AppAgentPageToggle", "could not save floating position: \(error.localizedDescription)")
                }
                UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2,
                               delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.layoutFloatingPosition()
                }
            }
        case .cancelled, .failed:
            dragOrigin = nil
            layoutFloatingPosition()
        default:
            break
        }
    }

    /// 切换展开状态。animated 为 true 时色块高度带弹簧动画。
    public func setExpanded(_ expanded: Bool, animated: Bool) {
        guard expanded != isExpanded else {
            return
        }
        isExpanded = expanded
        updateAccessibility()
        let changes = {
            self.applyColors()
            self.glyph.setActive(expanded)
        }
        if animated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.72,
                           initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                           animations: changes)
        } else {
            changes()
        }
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: Self.visualSize, height: Self.visualSize)
    }

    public override var isHighlighted: Bool {
        didSet {
            // 按下时整体缩一点。两个子视图都用 bounds + center 排版，所以 transform 不会打乱布局。
            let transform: CGAffineTransform = isHighlighted ? CGAffineTransform(scaleX: 0.92, y: 0.92) : .identity
            UIView.animate(withDuration: 0.12, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.backgroundView?.transform = transform
                self.glyph.transform = transform
            }
        }
    }

    /// 视觉 36pt，点按区域放大到 44pt。
    var touchBounds: CGRect {
        let dx = min(0, (bounds.width - 44) / 2)
        let dy = min(0, (bounds.height - 44) / 2)
        return bounds.insetBy(dx: dx, dy: dy)
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        touchBounds.contains(point)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        if let backgroundView {
            let side = min(bounds.width, bounds.height)
            backgroundView.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            backgroundView.center = center
            backgroundView.layer.cornerRadius = side / 2
        }
        glyph.bounds = CGRect(origin: .zero, size: glyph.intrinsicContentSize)
        glyph.center = center
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyColors()
    }

    private func setup() {
        if let backgroundView {
            backgroundView.isUserInteractionEnabled = false
            backgroundView.clipsToBounds = true
            addSubview(backgroundView)
        }

        addSubview(glyph)

        isAccessibilityElement = true
        accessibilityTraits = .button
        applyColors()
        updateAccessibility()
    }

    private func applyColors() {
        guard let backgroundView else {
            return
        }
        let accent = AppAgentAppearance.accent
        switch style {
        case .bar:
            backgroundView.backgroundColor = isExpanded
                ? accent.withAlphaComponent(0.14)
                : AppAgentAppearance.voicePressedBackground
        case .floating:
            backgroundView.layer.borderWidth = 1 / max(UIScreen.main.scale, 1)
            backgroundView.layer.borderColor = AppAgentAppearance.inputBarBorder.resolvedColor(with: traitCollection).cgColor
        }
    }

    private func updateAccessibility() {
        accessibilityLabel = accessibilityName
        accessibilityValue = isExpanded ? "已展开" : "已收起"
        accessibilityHint = isExpanded ? "轻点收起" : "轻点展开"
    }
}

/// The toolbar toggle draws a window. Reply selection uses the same pane on its own.
final class AppAgentPageToggleGlyph: UIView {
    private let pane = UIView()
    private let drawsOutline: Bool
    private var active = false

    init(drawsOutline: Bool = true) {
        self.drawsOutline = drawsOutline
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.cornerRadius = 3.5
        layer.borderWidth = drawsOutline ? 1.6 : 0
        layer.cornerCurve = .continuous
        pane.layer.cornerRadius = 1.4
        pane.layer.cornerCurve = .continuous
        addSubview(pane)
        setActive(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: 18, height: 15)
    }

    func setActive(_ active: Bool) {
        self.active = active
        let inset: CGFloat = 2.6
        let interior = CGRect(origin: .zero, size: intrinsicContentSize).insetBy(dx: inset, dy: inset)
        pane.frame = CGRect(origin: interior.origin, size: CGSize(
            width: interior.width, height: active || !drawsOutline ? interior.height : 2.2
        ))
        updateColors()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateColors()
    }

    private func updateColors() {
        let stroke = active ? AppAgentAppearance.accent : AppAgentAppearance.icon
        layer.borderColor = stroke.resolvedColor(with: traitCollection).cgColor
        pane.backgroundColor = drawsOutline || active ? AppAgentAppearance.accent : AppAgentAppearance.secondaryText
    }
}

extension SessionWorkspace.TogglePosition {
    static func nearest(to point: CGPoint, in limits: CGRect) -> Self {
        let dx = point.x - limits.minX
        let dy = point.y - limits.minY
        let right = limits.maxX - point.x
        let bottom = limits.maxY - point.y
        if min(dx, right) <= min(dy, bottom) {
            return Self(edge: dx <= right ? .left : .right,
                        fraction: limits.height > 0 ? dy / limits.height : 0)
        }
        return Self(edge: dy <= bottom ? .top : .bottom,
                    fraction: limits.width > 0 ? dx / limits.width : 0)
    }

    func center(in limits: CGRect) -> CGPoint {
        let ratio = AppAgentGeometry.clamp(CGFloat(fraction), 0, 1)
        switch edge {
        case .left, .right:
            return CGPoint(x: edge == .left ? limits.minX : limits.maxX, y: limits.minY + ratio * limits.height)
        case .top, .bottom:
            return CGPoint(x: limits.minX + ratio * limits.width, y: edge == .top ? limits.minY : limits.maxY)
        }
    }
}

#endif
