//
//  AppAgentViewController+InputBarLayout.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

// MARK: - Input Bar Layout（接线层）
//
// frame 的纯计算与落位策略在 AppAgentInputBarFramePolicy，持久化在 AppAgentInputBarLayoutStoring；
// 这里只保留状态（拖拽标志、宽度停留计时、已存偏好）与视图应用。

/// 一次展开态 resize 手势的阻尼坐标映射状态。
/// 视觉 frame 可以越过左边界少量拉伸，raw frame 始终保留手指未经阻尼的真实宽度变化。
struct AppAgentExpandedInputBarResizeTracking {
    let displayedAnchorFrame: CGRect
    let rawAnchorFrame: CGRect
    var latestRawFrame: CGRect

    init(displayedAnchorFrame: CGRect, rawAnchorFrame: CGRect) {
        self.displayedAnchorFrame = displayedAnchorFrame
        self.rawAnchorFrame = rawAnchorFrame
        latestRawFrame = rawAnchorFrame
    }

    /// 将 inputBar 基于视觉锚点提出的 resize frame，转换为同一手势下连续的阻尼前 frame。
    mutating func rawFrame(for displayedProposal: CGRect) -> CGRect {
        let rightEdge = rawAnchorFrame.maxX
            + displayedProposal.maxX
            - displayedAnchorFrame.maxX
        let width = max(
            AppAgentInputBarMetrics.collapsedMinWidth,
            rawAnchorFrame.width
                + displayedProposal.width
                - displayedAnchorFrame.width
        )
        latestRawFrame = CGRect(
            x: rightEdge - width,
            y: displayedProposal.minY,
            width: width,
            height: AppAgentInputBarMetrics.barHeight
        )
        return latestRawFrame
    }
}

/// 一次收起态 move 手势的阻尼坐标映射状态。
/// `displayedAnchorFrame` 对应手势起点的屏幕位置，`rawAnchorFrame` 对应同一点在阻尼前的逻辑位置。
struct AppAgentCollapsedInputBarMoveTracking {
    let displayedAnchorFrame: CGRect
    let rawAnchorFrame: CGRect
    var latestRawFrame: CGRect

    init(displayedAnchorFrame: CGRect, rawAnchorFrame: CGRect) {
        self.displayedAnchorFrame = displayedAnchorFrame
        self.rawAnchorFrame = rawAnchorFrame
        latestRawFrame = rawAnchorFrame
    }

    /// 将 inputBar 基于视觉锚点提出的 frame，转换为同一手势下连续的阻尼前逻辑 frame。
    mutating func rawFrame(for displayedProposal: CGRect) -> CGRect {
        latestRawFrame = rawAnchorFrame.offsetBy(
            dx: displayedProposal.minX - displayedAnchorFrame.minX,
            dy: displayedProposal.minY - displayedAnchorFrame.minY
        )
        return latestRawFrame
    }
}

extension AppAgentViewController {

    /// 当前布局决策的环境快照。展开高度按展开宽度下的草稿行数取（输入栏内部缓存测量结果）。
    var inputBarLayoutContext: AppAgentInputBarFramePolicy.Context {
        var context = AppAgentInputBarFramePolicy.Context(
            bounds: view.bounds,
            safeAreaInsets: view.safeAreaInsets,
            keyboardHeight: inputBarBottomAvoidanceHeight,
            storedExpandedWidth: storedExpandedInputBarWidth,
            storedCollapsedPlacement: storedCollapsedInputBarPlacement,
            hostReservedBottomLift: hostReservedBottomLift
        )
        context.expandedBarHeight = inputBar.expandedHeight(
            forWidth: AppAgentInputBarFramePolicy.preferredExpandedWidth(context)
        )
        return context
    }

    /// 布局实际使用的预留高度。配套页面展开时盖住了宿主底部控件，输入栏回到安全区位置；
    /// 非有限或负值按 0 处理，避免宿主传错值把输入栏推出可用区。
    var effectiveHostReservedBottomHeight: CGFloat {
        guard navigationAccessory?.isActive != true, workspaceAccessory?.isActive != true else {
            return 0
        }
        return hostReservedBottomHeight.isFinite ? max(0, hostReservedBottomHeight) : 0
    }

    /// 宿主底部预留高度变化时，输入栏与停在 peek 的面板一起移动所用的时长。
    static let hostReservedBottomChangeDuration: TimeInterval = 0.2

    /// 生效的预留高度可能变了（宿主页面切换、配套页面展开 / 收起）：已上屏时在一个 UIView 动画块里重排，
    /// 输入栏 frame、面板容器和 peek 展示高度都在块内写入，共用同一条曲线移动；首帧前只标记布局。
    func relayoutForHostReservedBottomChange() {
        guard isViewLoaded else {
            return
        }
        view.setNeedsLayout()
        guard hasLaidOutInputBar, view.window != nil else {
            return
        }
        UIView.animate(
            withDuration: Self.hostReservedBottomChangeDuration,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut],
            animations: {
                self.view.layoutIfNeeded()
            }
        )
    }

    /// 展开态输入栏此刻实际让出的宿主预留高度：面板收在 peek 时让满，向 half 展开的过程中
    /// 随面板底部延伸同步降为 0，回到安全区位置。键盘弹起时 frame 策略不用这个值。
    var hostReservedBottomLift: CGFloat {
        effectiveHostReservedBottomHeight * chatPanelView.compactProgress
    }

    /// 面板收起进度变化让 `hostReservedBottomLift` 变了时重排输入栏（由那次布局通知宿主），返回是否重排。
    func relayoutInputBarIfReservedLiftChanged(reason: AppAgentUIChangeReason) -> Bool {
        guard abs(hostReservedBottomLift - appliedHostReservedBottomLift) > 0.01 else {
            return false
        }
        // 先记下，layoutInputBar 因容器无效提前返回时也不会反复触发。
        appliedHostReservedBottomLift = hostReservedBottomLift
        layoutInputBar(reason: reason)
        return true
    }

    var inputBarContainerAvailableFrame: CGRect {
        AppAgentInputBarFramePolicy.availableFrame(in: inputBarLayoutContext, avoidingKeyboard: false)
    }

    func isWideInputBarLayout() -> Bool {
        AppAgentInputBarFramePolicy.isWideLayout(inputBarLayoutContext)
    }

    // MARK: 布局分发

    /// 每次布局变化（首次上屏、旋转、键盘、拖拽中容器重排）都从这里统一算出 inputBar 该待在哪。
    /// 优先级从上到下：首帧 → 正在拖拽（跟手，不能被策略值拽回去）→ 静止时按收起/展开取偏好位置。
    func layoutInputBar(reason: AppAgentUIChangeReason) {
        // 容器还没有有效尺寸（view 尚未布局完），算出来的 frame 没有意义，直接跳过等下一次。
        guard inputBarContainerAvailableFrame.width > 0, inputBarContainerAvailableFrame.height > 0 else {
            return
        }

        // context = 这一刻的环境快照：bounds、safeArea、键盘高度、已持久化的宽度/贴边位置。
        let context = inputBarLayoutContext
        let targetFrame: CGRect
        if !hasLaidOutInputBar {
            // 第一次布局：没有任何历史状态，按宿主意图落首帧——默认展开态，
            // 宿主把 overlay 当常驻悬浮入口时（startsInputBarCollapsed）以收起态胶囊落位。
            targetFrame = startsInputBarCollapsed
                ? AppAgentInputBarFramePolicy.preferredCollapsedFrame(context)
                : AppAgentInputBarFramePolicy.preferredExpandedFrame(context)
            hasLaidOutInputBar = true
        } else if isDraggingExpandedInputBar {
            // 展开态正在被左右拖拽改宽度：用「最近一次手指原始位置」重算约束后的 frame，
            // 而不是回到偏好位置，否则拖拽中途来一次布局就会把手里的 bar 弹回去。
            targetFrame = currentConstrainedExpandedInputBarFrame(context: context)
        } else if isDraggingCollapsedInputBar {
            // 收起态（小圆胶囊）正在被拖着移动：同理用最近一次原始位置重算橡皮筋效果，
            // 保证越界回弹的阻尼不会被重复施加。
            targetFrame = currentRubberBandedCollapsedInputBarFrame(context: context)
        } else if inputBar.isCollapsed {
            // 静止 + 收起态：回到策略算出的收起位置（含上次保存的贴边落点）。
            targetFrame = AppAgentInputBarFramePolicy.preferredCollapsedFrame(context)
        } else {
            // 静止 + 展开态：回到策略算出的展开位置（含上次保存的宽度、避让键盘）。
            targetFrame = AppAgentInputBarFramePolicy.preferredExpandedFrame(context)
        }
        // 布局分发不做动画：动画只属于「抬手落位」那条路径（expand/collapse/松手结算）。
        applyInputBarFrame(targetFrame, animation: .immediate, reason: reason)
    }

    func applyInputBarFrame(
        _ targetFrame: CGRect,
        animation: AppAgentInputBarFrameAnimation,
        reason: AppAgentUIChangeReason
    ) {
        let oldFrame = inputBar.frame
        let didChange = didInputBarFrameChange(from: oldFrame, to: targetFrame)
        appliedHostReservedBottomLift = hostReservedBottomLift
        // 面板可见区的变化会从面板侧冒泡回这里，让它沿用本次的原因，而不是一律记成竖向拖拽。
        currentUIChangeReason = reason
        defer {
            currentUIChangeReason = nil
        }
        if didChange {
            if quickActionsView != nil {
                inputBar.cancelQuickActionsPress()
                dismissQuickActions()
            }
            inputBar.setInputBarFrame(targetFrame, animation: animation)
        }
        // inputBar 手势 changed 使用 `.immediate`，ChatPanel frame 与 alpha 会随每个 frame 直接更新；
        // 抬手落位使用动画类型，由 ChatPanelContainerView 分别处理 frame 动画和 easeOut alpha 动画。
        applyChatPanelContainerLayout(
            inputBarFrame: inputBar.frame,
            inputBarExpandedFrame: AppAgentInputBarFramePolicy.preferredExpandedFrame(inputBarLayoutContext),
            animation: animation
        )
        // 面板布局可能刚发布了新的收起进度（如延迟发布的档位变化）：按新进度补一次落位。
        if relayoutInputBarIfReservedLiftChanged(reason: reason) {
            return
        }
        // 故意**不**按 `didChange` 短路：键盘顶起时 inputBar 可能没动、面板容器却整体上移了，
        // 那也是宿主要知道的遮挡变化。重复通知由状态判等去重。
        notifyUIStateChangeIfNeeded(reason: reason, animation: animation.uiAnimation)
        updateDecisionPresentationEligibility()
    }

    func didInputBarFrameChange(from oldFrame: CGRect, to newFrame: CGRect) -> Bool {
        !oldFrame.isApproximatelyEqual(to: newFrame)
    }

    func expandInputBar(animated: Bool) {
        expandInputBar(animation: animated ? .standard : .immediate)
    }

    func expandInputBar(animation: AppAgentInputBarFrameAnimation) {
        isDraggingExpandedInputBar = false
        isDraggingCollapsedInputBar = false
        resetExpandedResizeInteractionTracking()
        resetCollapsedMoveTracking()
        resetExpandedResizeWidthHoldTracking()
        applyInputBarFrame(
            AppAgentInputBarFramePolicy.preferredExpandedFrame(inputBarLayoutContext),
            animation: animation,
            reason: .expand
        )
    }

    func collapseInputBar(animated: Bool) {
        // 收成小球时附件输入态一并结束，面板不留在屏幕上。
        inputBar.hideAttachmentPanel(showKeyboard: false)
        isDraggingExpandedInputBar = false
        isDraggingCollapsedInputBar = false
        resetExpandedResizeInteractionTracking()
        resetCollapsedMoveTracking()
        resetExpandedResizeWidthHoldTracking()
        applyInputBarFrame(
            AppAgentInputBarFramePolicy.preferredCollapsedFrame(inputBarLayoutContext),
            animation: animated ? .standard : .immediate,
            reason: .collapse
        )
    }

    // MARK: 拖拽约束（inputBar delegate 拖拽期间调用）

    func constrainedExpandedInputBarFrame(_ proposedFrame: CGRect) -> CGRect {
        let context = inputBarLayoutContext
        guard !Self.allowsExpandedResizeWidthCustomization else {
            return AppAgentInputBarFramePolicy.constrainedExpandedResizeFrame(
                proposedFrame,
                allowsWidthCustomization: true,
                context: context
            )
        }

        var tracking = expandedResizeTracking ?? AppAgentExpandedInputBarResizeTracking(
            displayedAnchorFrame: inputBar.frame,
            rawAnchorFrame: AppAgentInputBarFramePolicy.rawExpandedResizeFrame(
                from: inputBar.frame,
                context: context
            )
        )
        let rawFrame = tracking.rawFrame(for: proposedFrame)
        expandedResizeTracking = tracking
        return AppAgentInputBarFramePolicy.constrainedExpandedResizeFrame(
            rawFrame,
            allowsWidthCustomization: false,
            context: context
        )
    }

    /// 拖拽期间发生容器布局时，继续用最近一次 raw frame 计算展开态橡皮筋，避免重复施加阻尼。
    func currentConstrainedExpandedInputBarFrame(
        context: AppAgentInputBarFramePolicy.Context
    ) -> CGRect {
        guard !Self.allowsExpandedResizeWidthCustomization,
              let rawFrame = expandedResizeTracking?.latestRawFrame else {
            return AppAgentInputBarFramePolicy.constrainedExpandedResizeFrame(
                inputBar.frame,
                allowsWidthCustomization: Self.allowsExpandedResizeWidthCustomization,
                context: context
            )
        }
        return AppAgentInputBarFramePolicy.constrainedExpandedResizeFrame(
            rawFrame,
            allowsWidthCustomization: false,
            context: context
        )
    }

    func resetExpandedResizeInteractionTracking() {
        expandedResizeTracking = nil
        expandedResizeWouldCollapseAtZeroVelocity = nil
    }

    func constrainedCollapsedInputBarFrame(_ proposedFrame: CGRect) -> CGRect {
        AppAgentInputBarFramePolicy.constrainedCollapsedFrame(proposedFrame, context: inputBarLayoutContext)
    }

    func rubberBandedCollapsedInputBarFrame(_ proposedFrame: CGRect) -> CGRect {
        let context = inputBarLayoutContext
        var tracking = collapsedMoveTracking ?? AppAgentCollapsedInputBarMoveTracking(
            displayedAnchorFrame: inputBar.frame,
            rawAnchorFrame: AppAgentInputBarFramePolicy.rawCollapsedMoveFrame(
                from: inputBar.frame,
                context: context
            )
        )
        let rawFrame = tracking.rawFrame(for: proposedFrame)
        collapsedMoveTracking = tracking
        return AppAgentInputBarFramePolicy.rubberBandedCollapsedMoveFrame(
            rawFrame,
            context: context
        )
    }

    /// 拖拽期间发生容器布局时，继续用最近一次逻辑 frame 计算橡皮筋效果，避免对视觉 frame 重复施加阻尼。
    func currentRubberBandedCollapsedInputBarFrame(
        context: AppAgentInputBarFramePolicy.Context
    ) -> CGRect {
        guard let rawFrame = collapsedMoveTracking?.latestRawFrame else {
            return inputBar.frame
        }
        return AppAgentInputBarFramePolicy.rubberBandedCollapsedMoveFrame(
            rawFrame,
            context: context
        )
    }

    func resetCollapsedMoveTracking() {
        collapsedMoveTracking = nil
    }

    // MARK: 展开 resize 状态分界反馈

    /// 第一次收到 resize frame 提案时，以拖拽前 frame 建立零速抬手结果并预热触觉反馈。
    func beginExpandedResizeDecisionTrackingIfNeeded(initialFrame: CGRect) {
        guard expandedResizeWouldCollapseAtZeroVelocity == nil else { return }
        expandedResizeWouldCollapseAtZeroVelocity = wouldCollapseExpandedResizeAtZeroVelocity(
            frame: initialFrame
        )
        expandedResizeDecisionHapticGenerator.prepare()
    }

    /// frame 跟手更新后重新计算零速抬手结果；只有展开/收起结果发生翻转时才震动一次。
    func updateExpandedResizeDecisionHapticIfNeeded(frame: CGRect) {
        guard let previousResult = expandedResizeWouldCollapseAtZeroVelocity else { return }
        let nextResult = wouldCollapseExpandedResizeAtZeroVelocity(frame: frame)
        guard nextResult != previousResult else { return }

        expandedResizeWouldCollapseAtZeroVelocity = nextResult
        expandedResizeDecisionHapticGenerator.prepare()
        expandedResizeDecisionHapticGenerator.impactOccurred(intensity: 1)
        expandedResizeDecisionHapticGenerator.prepare()
    }

    /// 与真正松手结算共用同一策略，仅把速度固定为零，避免触觉阈值与最终状态阈值不一致。
    func wouldCollapseExpandedResizeAtZeroVelocity(frame: CGRect) -> Bool {
        let context = inputBarLayoutContext
        let strictFrame = AppAgentInputBarFramePolicy.strictlyConstrainedExpandedResizeFrame(
            frame,
            allowsWidthCustomization: Self.allowsExpandedResizeWidthCustomization,
            context: context
        )
        return AppAgentInputBarFramePolicy.shouldCollapseExpanded(
            velocityX: 0,
            frame: strictFrame,
            context: context
        )
    }

    /// 创建 resize 分界反馈发生器；新系统绑定当前 view，旧系统使用兼容初始化方式。
    func makeExpandedResizeDecisionHapticGenerator() -> UIImpactFeedbackGenerator {
        if #available(iOS 17.5, *) {
            return UIImpactFeedbackGenerator(style: .light, view: view)
        }
        return UIImpactFeedbackGenerator(style: .light)
    }

    // MARK: 松手结算

    func finishExpandedInputBarResize(velocity: CGPoint, frame: CGRect) {
        let context = inputBarLayoutContext
        let wasOverdragged = !Self.allowsExpandedResizeWidthCustomization
            && AppAgentInputBarFramePolicy.isExpandedResizeOverdragged(frame, context: context)
        let currentFrame = AppAgentInputBarFramePolicy.strictlyConstrainedExpandedResizeFrame(
            frame,
            allowsWidthCustomization: Self.allowsExpandedResizeWidthCustomization,
            context: context
        )
        let speed = abs(velocity.x)

        if currentFrame.width < AppAgentInputBarMetrics.minimumExpandedWidth {
            collapseInputBar(animated: true)
            return
        }

        if Self.allowsExpandedResizeWidthCustomization,
           speed <= AppAgentInputBarFramePolicy.slowVelocityThreshold,
           didHoldExpandedResizeWidth(width: currentFrame.width),
           let storedWidth = AppAgentInputBarFramePolicy.storableExpandedWidth(currentFrame.width, context: context) {
            persistExpandedInputBarWidth(storedWidth)
            expandInputBar(animated: true)
            return
        }

        if AppAgentInputBarFramePolicy.shouldCollapseExpanded(velocityX: velocity.x, frame: currentFrame, context: context) {
            collapseInputBar(animated: true)
        } else {
            expandInputBar(animation: wasOverdragged ? .boundaryRebound : .standard)
        }
    }

    func finishCollapsedInputBarMove(_ context: AppAgentInputBarFramePanEndContext) {
        let layoutContext = inputBarLayoutContext
        let currentFrame = AppAgentInputBarFramePolicy.constrainedCollapsedFrame(
            context.frame,
            context: layoutContext
        )
        let wasOutsideLegalRange = !context.frame.isApproximatelyEqual(to: currentFrame)
        let targetFrame = context.didHoldNearFinalPosition
            ? currentFrame
            : AppAgentInputBarFramePolicy.collapsedSnapFrame(
                velocity: context.velocity,
                frame: currentFrame,
                context: layoutContext
            )
        let animation: AppAgentInputBarFrameAnimation
        if wasOutsideLegalRange {
            animation = .boundaryRebound
        } else {
            animation = context.didHoldNearFinalPosition ? .immediate : .standard
        }
        persistCollapsedInputBarPlacement(for: targetFrame)
        isDraggingExpandedInputBar = false
        isDraggingCollapsedInputBar = false
        resetCollapsedMoveTracking()
        applyInputBarFrame(
            targetFrame,
            animation: animation,
            reason: .collapsedMoveResolution
        )
    }

    // MARK: 展开宽度停留跟踪（时间状态在 VC）

    func updateExpandedResizeWidthHoldTracking(width: CGFloat) {
        guard Self.allowsExpandedResizeWidthCustomization else { return }

        guard isWideInputBarLayout(),
              width >= AppAgentInputBarMetrics.minimumExpandedWidth else {
            resetExpandedResizeWidthHoldTracking()
            return
        }

        guard let stableWidth = expandedResizeStableWidth,
              abs(width - stableWidth) <= Self.expandedResizeWidthStabilityThreshold else {
            expandedResizeStableWidth = width
            expandedResizeStableStartTime = Date.timeIntervalSinceReferenceDate
            return
        }
    }

    func didHoldExpandedResizeWidth(width: CGFloat) -> Bool {
        guard Self.allowsExpandedResizeWidthCustomization,
              isWideInputBarLayout(),
              width >= AppAgentInputBarMetrics.minimumExpandedWidth,
              let stableWidth = expandedResizeStableWidth,
              let startTime = expandedResizeStableStartTime,
              abs(width - stableWidth) <= Self.expandedResizeWidthStabilityThreshold else {
            return false
        }

        return Date.timeIntervalSinceReferenceDate - startTime >= Self.expandedResizeHoldDuration
    }

    func resetExpandedResizeWidthHoldTracking() {
        expandedResizeStableWidth = nil
        expandedResizeStableStartTime = nil
    }

    // MARK: 持久化

    func loadPersistedInputBarLayout() {
        storedExpandedInputBarWidth = inputBarLayoutStore.loadExpandedWidth()
        storedCollapsedInputBarPlacement = inputBarLayoutStore.loadCollapsedPlacement()
    }

    func persistExpandedInputBarWidth(_ width: CGFloat) {
        guard let storedWidth = AppAgentInputBarFramePolicy.storableExpandedWidth(width, context: inputBarLayoutContext) else {
            return
        }
        storedExpandedInputBarWidth = storedWidth
        inputBarLayoutStore.saveExpandedWidth(storedWidth)
    }

    func persistCollapsedInputBarPlacement(for frame: CGRect) {
        let context = inputBarLayoutContext
        let constrainedFrame = AppAgentInputBarFramePolicy.constrainedCollapsedFrame(frame, context: context)
        let placement = AppAgentInputBarFramePolicy.collapsedPlacement(for: constrainedFrame, context: context)
        storedCollapsedInputBarPlacement = placement
        inputBarLayoutStore.saveCollapsedPlacement(placement)
    }
}

#endif
