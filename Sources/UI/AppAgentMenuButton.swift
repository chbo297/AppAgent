//
//  AppAgentMenuButton.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

/// Circular menu button used by `AppAgentInputBar`.
public final class AppAgentMenuButton: UIButton {

    public static let iconSide: CGFloat = 24
    private let borderWidth: CGFloat = 4
    private let ringLayer = CAShapeLayer()
    private var isPressFeedbackActive = false

    /// 圆环内是否填底色。快捷操作菜单显示时关掉，只留圆环叠在菜单材质上。
    var showsFill = true {
        didSet {
            applyRingAppearance()
        }
    }

    public convenience init() {
        self.init(frame: .zero)
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        accessibilityLabel = "Menu"
        layer.addSublayer(ringLayer)
        applyRingAppearance()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: Self.iconSide, height: Self.iconSide)
    }

    public override var isEnabled: Bool {
        didSet {
            applyRingAppearance()
            if !isEnabled {
                setPressFeedback(false)
            }
        }
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyRingAppearance()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(Self.iconSide, min(bounds.width, bounds.height))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        ringLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        ringLayer.path = UIBezierPath(ovalIn: ringLayer.bounds.insetBy(dx: borderWidth / 2, dy: borderWidth / 2)).cgPath
        CATransaction.commit()
    }

    /// 只放大圆形图标，不变更 UIButton 的 frame、命中区或输入栏布局。
    func setPressFeedback(_ pressed: Bool) {
        let active = pressed && isEnabled
        guard active != isPressFeedbackActive else {
            return
        }
        isPressFeedbackActive = active
        let scale: CGFloat = active ? 1.25 : 1
        let current = ringLayer.presentation()?.transform ?? ringLayer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
        guard !UIAccessibility.isReduceMotionEnabled else {
            return
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: current)
        animation.toValue = NSValue(caTransform3D: ringLayer.transform)
        animation.duration = active ? 0.10 : 0.14
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ringLayer.add(animation, forKey: "pressFeedback")
    }

    private func applyRingAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.fillColor = showsFill
            ? AppAgentAppearance.menuFill.resolvedColor(with: traitCollection).cgColor
            : UIColor.clear.cgColor
        ringLayer.strokeColor = AppAgentAppearance.menuStroke.resolvedColor(with: traitCollection).cgColor
        ringLayer.lineWidth = borderWidth
        ringLayer.opacity = isEnabled ? 1 : 0.35
        CATransaction.commit()
    }
}

#endif
