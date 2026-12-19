//
//  AppAgentVoiceBottomPanelView.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

final class AppAgentVoiceBottomPanelView: UIView {
    private static let topHitExpansion: CGFloat = 8
    private static let selectionAnimationDuration: TimeInterval = 0.12
    private static let normalVerticalOffset: CGFloat = 10
    private static let selectedFillColor = UIColor(red: 0.84, green: 0.85, blue: 0.84, alpha: 1)
    private static let selectedGradientEndColor = UIColor(red: 0.46, green: 0.47, blue: 0.46, alpha: 1)
    private static let normalFillColor = UIColor(red: 0.30, green: 0.30, blue: 0.29, alpha: 1)
    private static let selectedPromptColor = UIColor.black.withAlphaComponent(0.82)
    private static let normalPromptColor = UIColor.white.withAlphaComponent(0.82)
    private static let selectedPromptText = "松开 发送"
    private static let normalPromptText = "语音"

    private let selectedBackgroundView = AppAgentVoiceBottomPanelSelectionBackgroundView(
        startColor: AppAgentVoiceBottomPanelView.selectedFillColor,
        endColor: AppAgentVoiceBottomPanelView.selectedGradientEndColor
    )
    private let normalPromptLabel = UILabel()
    private let selectedPromptLabel = UILabel()
    private var isPanelSelected = false
    private var cachedPanelBounds: CGRect = .null
    private var cachedPanelPath: UIBezierPath?

    var lowerArcDepth: CGFloat = 0 {
        didSet {
            guard lowerArcDepth != oldValue else {
                return
            }
            invalidatePanelPathCache()
            setNeedsLayout()
            if !isPanelSelected {
                updateAppearance(animated: false)
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    func setSelected(_ selected: Bool) {
        guard isPanelSelected != selected else { return }
        isPanelSelected = selected
        updateAppearance(animated: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if cachedPanelBounds != bounds {
            invalidatePanelPathCache()
        }
        let promptFrame = CGRect(
            x: 0,
            y: 4,
            width: bounds.width,
            height: 36
        )
        selectedBackgroundView.frame = bounds
        selectedBackgroundView.panelPath = cachedPanelPath(for: bounds)
        normalPromptLabel.frame = promptFrame
        selectedPromptLabel.frame = promptFrame
    }

    override func draw(_ rect: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        Self.normalFillColor.setFill()
        cachedPanelPath(for: bounds).fill()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard bounds.width > 0, bounds.height > 0 else { return false }
        let panelPath = cachedPanelPath(for: bounds)
        if panelPath.contains(point) {
            return true
        }

        // 贴底沿用上沿 8pt 容差，抬高时仅在可见双弧内发送。
        guard lowerArcDepth == 0 else {
            return false
        }
        let topExpandedPoint = CGPoint(x: point.x, y: point.y + Self.topHitExpansion)
        return panelPath.contains(topExpandedPoint)
    }

    private func setup() {
        backgroundColor = .clear
        contentMode = .redraw
        setupPromptLabel(normalPromptLabel, text: Self.normalPromptText, textColor: Self.normalPromptColor)
        setupPromptLabel(selectedPromptLabel, text: Self.selectedPromptText, textColor: Self.selectedPromptColor)
        addSubview(normalPromptLabel)
        addSubview(selectedBackgroundView)
        addSubview(selectedPromptLabel)
        updateAppearance(animated: false)
    }

    private func updateAppearance(animated: Bool) {
        // 抬高后固定双弧位置，避免滑出下沿时面板下移，手指重新落入发送区。
        let updates = {
            self.transform = self.isPanelSelected || self.lowerArcDepth > 0
                ? .identity
                : CGAffineTransform(translationX: 0, y: Self.normalVerticalOffset)
            self.selectedBackgroundView.alpha = self.isPanelSelected ? 1 : 0
            self.selectedPromptLabel.alpha = self.isPanelSelected ? 1 : 0
        }

        guard animated else {
            updates()
            return
        }

        UIView.animate(
            withDuration: Self.selectionAnimationDuration,
            delay: 0,
            options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState],
            animations: updates
        )
    }

    private func setupPromptLabel(_ label: UILabel, text: String, textColor: UIColor) {
        label.text = text
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 16, weight: .semibold)
        label.textColor = textColor
    }

    private func invalidatePanelPathCache() {
        cachedPanelBounds = .null
        cachedPanelPath = nil
        setNeedsDisplay()
    }

    private func cachedPanelPath(for rect: CGRect) -> UIBezierPath {
        if cachedPanelBounds == rect, let cachedPanelPath {
            return cachedPanelPath
        }

        // draw(_:) 首次绘制或尺寸变化后生成路径并缓存；
        // point(inside:with:) 高频命中测试直接复用这条路径，避免拖拽过程中重复构造贝塞尔曲线。
        let path = AppAgentVoiceBottomPanelPathFactory.makePanelPath(in: rect, lowerArcDepth: lowerArcDepth)
        cachedPanelBounds = rect
        cachedPanelPath = path
        return path
    }
}

private final class AppAgentVoiceBottomPanelSelectionBackgroundView: UIView, AppAgentRuntimeOwned {
    private let startColor: UIColor
    private let endColor: UIColor

    var panelPath: UIBezierPath? {
        didSet {
            if panelPath !== oldValue {
                setNeedsDisplay()
            }
        }
    }

    init(startColor: UIColor, endColor: UIColor) {
        self.startColor = startColor
        self.endColor = endColor
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        self.startColor = .clear
        self.endColor = .clear
        super.init(coder: coder)
        setup()
    }

    override func draw(_ rect: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        drawSelectionGradient(in: bounds)
    }

    private func setup() {
        alpha = 0
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    private func drawSelectionGradient(in rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), let path = panelPath else {
            return
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let colors = [startColor.cgColor, endColor.cgColor] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: colors,
            locations: [0, 1]
        ) else {
            startColor.setFill()
            path.fill()
            return
        }

        // 绘制思路：先裁剪到 bottom 的贝塞尔形状，保证渐变不会溢出面板边缘。
        // 线性渐变从底部的选中浅色向上方暗灰色过渡；
        // 终点放在距离底部 4 倍 bottom 高度的位置，让面板可见区域里的渐变变化更柔和。
        context.saveGState()
        path.addClip()
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.midX, y: rect.maxY),
            end: CGPoint(x: rect.midX, y: rect.maxY - rect.height * 4),
            options: [.drawsAfterEndLocation]
        )
        context.restoreGState()
    }
}

private enum AppAgentVoiceBottomPanelPathFactory {
    static func makePanelPath(in rect: CGRect, lowerArcDepth: CGFloat) -> UIBezierPath {
        let arc = AppAgentVoiceArcMetrics.symmetricTopArc(
            minX: rect.minX,
            maxX: rect.maxX,
            apexY: rect.minY
        )

        let path = UIBezierPath()
        path.addArc(
            withCenter: arc.center,
            radius: arc.radius,
            startAngle: arc.startAngle,
            endAngle: arc.endAngle,
            clockwise: true
        )

        if lowerArcDepth > 0 {
            // 将同宽的顶弧旋转半圈，从右到左画出通栏下弧。
            let lower = AppAgentVoiceArcMetrics.symmetricTopArc(
                minX: rect.minX,
                maxX: rect.maxX,
                apexY: 0,
                sideYOffset: lowerArcDepth
            )
            path.addArc(
                withCenter: CGPoint(x: rect.midX, y: rect.maxY - lower.radius),
                radius: lower.radius,
                startAngle: lower.startAngle + .pi,
                endAngle: lower.endAngle + .pi,
                clockwise: true
            )
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
        path.close()
        return path
    }
}

#endif
