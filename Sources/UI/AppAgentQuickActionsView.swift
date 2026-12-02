#if canImport(UIKit)
import UIKit

/// 展示当次快照。原按钮行固定，其他行放在裁切的滚动区域；图片只随可见行创建。
/// 长按期间手指停在列表上下边缘会自动滚动，仍由原输入栏上的同一次触摸选择。
final class AppAgentQuickActionsView: UIView {
    static let minimumWidth: CGFloat = 176
    static let maximumWidth: CGFloat = 266

    let actions: [AppAgentQuickAction]
    private(set) var layout: AppAgentQuickActionsLayout?
    private(set) var highlightedIndex: Int?
    /// 选中行变化时回调（含移出菜单变为 nil），控制器据此切换原按钮圆环的大小。
    var onHighlightChange: ((Int?) -> Void)?
    var highlightedAction: AppAgentQuickAction? {
        highlightedIndex.map { index in
            actions[index]
        }
    }

    private let dimmingView = UIView()
    private let materialView: UIVisualEffectView
    private let usesGlass: Bool
    private let listView = UIScrollView()
    private var rowViews: [Int: AppAgentQuickActionRowView] = [:]
    private let selectionFeedback = UISelectionFeedbackGenerator()
    private var lastTouchPoint: CGPoint?
    private var scrollDirection: CGFloat = 0
    private var displayLink: CADisplayLink?

    init(actions: [AppAgentQuickAction]) {
        let effect = Self.makeBackgroundEffect()
        self.actions = actions
        self.materialView = UIVisualEffectView(effect: effect)
        self.usesGlass = !(effect is UIBlurEffect)
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.zPosition = 1
        addSubview(materialView)
        listView.clipsToBounds = true
        listView.contentInsetAdjustmentBehavior = .never
        listView.isScrollEnabled = false
        listView.showsHorizontalScrollIndicator = false
        materialView.contentView.addSubview(listView)
        dimmingView.backgroundColor = AppAgentAppearance.quickActionsDimming
        dimmingView.isUserInteractionEnabled = false
        dimmingView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        applyAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyAppearance()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopAutoScroll()
        }
    }

    /// 只测量标题，不构造图片或菜单行。
    var preferredWidth: CGFloat {
        let font = UIFont.systemFont(ofSize: 17)
        let titleWidth = actions.dropFirst().map { action in
            ceil((action.title as NSString).size(withAttributes: [.font: font]).width)
        }.max() ?? 0
        let width = titleWidth + 16 * 2 + 24 + 12 + AppAgentQuickActionsLayout.contentInset * 2
        return min(max(width, Self.minimumWidth), Self.maximumWidth)
    }

    func show(anchorFrame: CGRect, in screenView: UIView, below anchorView: UIView, animated: Bool) {
        guard let cardHost = anchorView.superview, !actions.isEmpty else {
            return
        }
        let layout = AppAgentQuickActionsLayout.make(
            anchorFrame: anchorFrame, width: preferredWidth, itemCount: actions.count,
            bounds: screenView.bounds, safeAreaInsets: screenView.safeAreaInsets
        )
        self.layout = layout
        dimmingView.frame = screenView.bounds
        screenView.insertSubview(dimmingView, belowSubview: cardHost)
        cardHost.insertSubview(self, belowSubview: anchorView)
        bounds = CGRect(origin: .zero, size: layout.cardFrame.size)
        center = screenView.convert(CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.midY), to: cardHost)
        materialView.frame = bounds
        applyCornerStyle(layout)
        listView.frame = layout.listFrame
        listView.contentSize = CGSize(width: layout.listFrame.width, height: layout.listContentHeight)
        listView.contentOffset = CGPoint(x: 0, y: layout.initialContentOffset)
        let anchorRow = makeRow(at: 0)
        anchorRow.frame = layout.rowFrame(at: 0)
        anchorRow.iconCenter = CGPoint(
            x: layout.arrowCenterInCard.x - anchorRow.frame.minX,
            y: layout.arrowCenterInCard.y - anchorRow.frame.minY
        )
        rowViews[0] = anchorRow
        materialView.contentView.addSubview(anchorRow)
        updateVisibleRows()
        setHighlightedIndex(0, feedback: false)
        selectionFeedback.prepare()

        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            return
        }
        let dx = layout.scaleOrigin.x - bounds.midX
        let dy = layout.scaleOrigin.y - bounds.midY
        transform = CGAffineTransform(translationX: dx, y: dy)
            .scaledBy(x: 0.97, y: 0.97).translatedBy(x: -dx, y: -dy)
        let spring = UIViewPropertyAnimator(duration: 0.16, dampingRatio: 0.88) {
            self.transform = .identity
        }
        spring.startAnimation()
    }

    func highlightItem(at point: CGPoint) {
        lastTouchPoint = point
        updateHighlight()
        guard let layout, let index = highlightedIndex, index != 0, layout.maximumContentOffset > 0 else {
            stopAutoScroll()
            return
        }
        let y = point.y - layout.cardFrame.minY
        let viewport = layout.listFrame
        let direction: CGFloat
        if y < viewport.minY + 18 {
            direction = -1
        } else if y >= viewport.maxY - 18 && y < viewport.maxY {
            direction = 1
        } else {
            stopAutoScroll()
            return
        }
        scrollDirection = direction
        if displayLink == nil {
            let link = CADisplayLink(target: AppAgentQuickActionsScrollTarget(owner: self), selector: #selector(AppAgentQuickActionsScrollTarget.tick(_:)))
            link.preferredFramesPerSecond = 30
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    /// `animated` 时面板与背后的压暗层一起 0.14 秒淡出，结束后再移除；已不在窗口上时直接移除。
    /// 淡出前把面板从输入栏挪到屏幕层（位置不变，夹在压暗层与输入栏之间），松手后的展开 / 收起改变输入栏 frame 时
    /// 面板不跟着动，原按钮圆环仍在面板之上。
    func dismiss(animated: Bool = false) {
        stopAutoScroll()
        lastTouchPoint = nil
        highlightedIndex = nil
        onHighlightChange = nil
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled,
              let host = superview, let screen = dimmingView.superview, host.superview === screen else {
            tearDown()
            return
        }
        let centerInScreen = host.convert(center, to: screen)
        screen.insertSubview(self, belowSubview: host)
        center = centerInScreen
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: {
            self.alpha = 0
            self.dimmingView.alpha = 0
        }, completion: { _ in
            self.tearDown()
        })
    }

    private func tearDown() {
        for row in rowViews.values {
            row.releaseImage()
            row.removeFromSuperview()
        }
        rowViews.removeAll()
        removeFromSuperview()
        dimmingView.removeFromSuperview()
    }

    /// 自动滚动也走这个入口，滚动后统一更新图片可见性与命中。
    func scrollList(by delta: CGFloat) {
        guard let layout else {
            return
        }
        let offset = min(max(0, listView.contentOffset.y + delta), layout.maximumContentOffset)
        listView.contentOffset = CGPoint(x: 0, y: offset)
        updateVisibleRows()
        updateHighlight()
    }

    fileprivate func advanceScroll(_ link: CADisplayLink) {
        scrollList(by: scrollDirection * 180 * CGFloat(link.targetTimestamp - link.timestamp))
    }

    private func stopAutoScroll() {
        displayLink?.invalidate()
        displayLink = nil
        scrollDirection = 0
    }

    private func updateVisibleRows() {
        guard let layout, layout.listFrame.height > 0 else {
            return
        }
        let offset = listView.contentOffset.y
        let first = max(0, Int(floor(offset / AppAgentQuickActionsLayout.rowHeight)))
        let last = min(actions.count - 2, Int(ceil((offset + layout.listFrame.height) / AppAgentQuickActionsLayout.rowHeight)) - 1)
        guard first <= last else {
            return
        }
        let indices = (first...last).map { position in
            layout.growsUpward ? actions.count - 1 - position : position + 1
        }.sorted()
        let visible = Set(indices)
        for (index, row) in rowViews where index != 0 && !visible.contains(index) {
            row.removeFromSuperview()
        }
        for index in indices {
            let row: AppAgentQuickActionRowView
            if let existing = rowViews[index] {
                row = existing
            } else {
                row = makeRow(at: index)
                rowViews[index] = row
            }
            row.frame = layout.listRowFrame(at: index)
            row.isHighlighted = highlightedIndex == index
            if row.superview == nil {
                listView.addSubview(row)
            }
        }
    }

    private func makeRow(at index: Int) -> AppAgentQuickActionRowView {
        let row = AppAgentQuickActionRowView(action: actions[index], showsTitle: index != 0)
        row.iconOnTrailingSide = layout?.opensLeft ?? false
        row.scalesIconWithHighlight = index == 0
        row.layer.cornerRadius = AppAgentQuickActionsLayout.rowHeight / 2
        return row
    }

    private func updateHighlight() {
        guard let point = lastTouchPoint else {
            return
        }
        setHighlightedIndex(layout?.itemIndex(at: point, contentOffset: listView.contentOffset.y), feedback: true)
    }

    private func setHighlightedIndex(_ index: Int?, feedback: Bool) {
        guard index != highlightedIndex else {
            return
        }
        highlightedIndex = index
        for (rowIndex, row) in rowViews {
            row.isHighlighted = rowIndex == index
        }
        onHighlightChange?(index)
        if feedback, index != nil {
            selectionFeedback.selectionChanged()
            selectionFeedback.prepare()
        }
    }

    private static func makeBackgroundEffect() -> UIVisualEffect {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return UIGlassEffect(style: .regular)
        }
        #endif
        return UIBlurEffect(style: .systemThickMaterial)
    }

    private func applyCornerStyle(_ layout: AppAgentQuickActionsLayout) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), usesGlass {
            materialView.cornerConfiguration = .corners(radius: .fixed(Double(layout.cornerRadius)))
            return
        }
        #endif
        materialView.layer.cornerRadius = layout.cornerRadius
        materialView.layer.cornerCurve = .continuous
        materialView.layer.masksToBounds = true
        materialView.layer.borderWidth = 0.5
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 24
        layer.shadowOffset = CGSize(width: 0, height: 8)
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layout.cornerRadius).cgPath
    }

    private func applyAppearance() {
        guard !usesGlass else {
            return
        }
        layer.shadowColor = AppAgentAppearance.inputBarShadow.resolvedColor(with: traitCollection).cgColor
        materialView.layer.borderColor = AppAgentAppearance.inputBarBorder.resolvedColor(with: traitCollection).withAlphaComponent(0.6).cgColor
    }
}

/// displayLink 只弱持有面板；面板释放时下一帧自动停止，不形成循环引用。
@MainActor
private final class AppAgentQuickActionsScrollTarget: NSObject {
    weak var owner: AppAgentQuickActionsView?

    init(owner: AppAgentQuickActionsView) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.advanceScroll(link)
    }
}

private final class AppAgentQuickActionRowView: UIView {
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    var iconOnTrailingSide = true {
        didSet {
            setNeedsLayout()
        }
    }
    var iconCenter: CGPoint? {
        didSet {
            setNeedsLayout()
        }
    }
    var isHighlighted = false {
        didSet {
            backgroundColor = isHighlighted ? AppAgentAppearance.quickActionsHighlight : .clear
            updateIconScale(animated: oldValue != isHighlighted)
        }
    }

    /// 原按钮行的箭头随选中放大、未选中缩小，与圆环同步；其他行图标不缩放。
    var scalesIconWithHighlight = false {
        didSet {
            updateIconScale(animated: false)
        }
    }
    static let unhighlightedIconScale: CGFloat = 0.9
    static let highlightedIconScale: CGFloat = 1.1

    init(action: AppAgentQuickAction, showsTitle: Bool) {
        super.init(frame: .zero)
        iconView.image = action.imageProvider()
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = AppAgentAppearance.icon
        titleLabel.text = action.title
        titleLabel.font = .systemFont(ofSize: 17)
        titleLabel.textColor = AppAgentAppearance.primaryText
        titleLabel.isHidden = !showsTitle
        addSubview(iconView)
        addSubview(titleLabel)
        layer.cornerCurve = .continuous
        isAccessibilityElement = true
        accessibilityLabel = action.title
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func releaseImage() {
        iconView.image = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = iconCenter ?? CGPoint(x: iconOnTrailingSide ? bounds.width - 28 : 28, y: bounds.midY)
        // 图标可能带缩放 transform，只设 bounds/center，不碰 frame。
        iconView.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        iconView.center = center
        titleLabel.frame = CGRect(x: iconOnTrailingSide ? 16 : 52, y: 0, width: max(0, bounds.width - 68), height: bounds.height)
    }

    private func updateIconScale(animated: Bool) {
        let scale: CGFloat
        if scalesIconWithHighlight {
            scale = isHighlighted ? Self.highlightedIconScale : Self.unhighlightedIconScale
        } else {
            scale = 1
        }
        let transform = CGAffineTransform(scaleX: scale, y: scale)
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            iconView.transform = transform
            return
        }
        // 时长与原按钮圆环的按下反馈一致：放大 0.10 秒、缩小 0.14 秒。
        UIView.animate(withDuration: isHighlighted ? 0.10 : 0.14, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.iconView.transform = transform
        }
    }
}
#endif
