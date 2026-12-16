//
//  AppAgentChatPanelGeometry.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

/// 对话流面板可以稳定停靠的三个业务档位。
enum AppAgentChatPanelDetent: CaseIterable {
    /// 可见内容与输入栏完全重合。
    case peek

    /// 沿可用展开距离向上展开一半。
    case half

    /// 展开时允许拖拽手柄区进入顶部安全区，内容区域仍从安全区下沿开始。
    case full
}

/// 一次 ChatPanel 布局所需的不可变几何结果，不包含任何手势或动画决策。
struct AppAgentChatPanelGeometry: Equatable {

    /// 面板展开时的圆角半径（四角相同）；收起过渡中插值到输入栏的圆角。
    static let cornerRadius: CGFloat = 20

    /// 顶部拖拽手柄区的固定高度；peek 时保留透明的拖动区域。
    static let dragHandleAreaHeight: CGFloat = 28

    /// BODragScroll 持有的固定面板尺寸。
    ///
    /// 高度由输入栏底边到顶部安全区的距离及手柄高度决定。
    let panelSize: CGSize

    /// peek 档对应的实际展示高度。
    let peekHeight: CGFloat

    /// half 档对应的实际展示高度：peek 和 full 的中点。
    let halfHeight: CGFloat

    /// ChatPanel 的最大展示高度：拖拽手柄区可占用顶部安全区，内容区域不越过安全区下沿。
    let maximumDisplayHeight: CGFloat

    /// 展开态输入栏占用列表底部的高度，含画布自身的底部安全区。
    let listBottomInset: CGFloat

    /// 展开态 inputBar 的高度（随草稿行数在单行与最大行数之间变化）；peek 的紧凑框与它等高。
    let inputBarHeight: CGFloat

    /// 根据控制器与安全区生成合法几何；无有效空间时返回 nil。
    ///
    /// **宽度 = inputBar 静止展开宽度 + 两侧 `horizontalOutset`，最多到 view 宽度**：peek 紧凑框左右各缩
    /// `compactHorizontalInset`，正好与展开态 inputBar 等宽；宽屏 inputBar 有最大宽度时面板随之封顶，
    /// 不会在收起时从 inputBar 两侧露出来。竖屏 inputBar 铺满可用区，面板即铺满安全区内宽度。
    /// 只取「静止展开宽度」（`preferredExpandedFrame`），不取 inputBar 实时 frame：拖窄 / 收起手势中
    /// inputBar 的可变宽度只驱动外层容器（`AppAgentChatPanelContainerView`）的横向平移与淡出，
    /// 不改面板尺寸——否则手势每帧都会连带触发列表宽度变化与整表行高重测。旋转、分屏等让静止展开宽度
    /// 变化时面板才跟着变。`expandedInputBarWidth` 为 nil 或无效时（inputBar 几何未就绪）按 view 宽度。
    init?(
        bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        expandedInputBarWidth: CGFloat? = nil,
        inputBarHeight: CGFloat = AppAgentInputBarMetrics.barHeight
    ) {
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        let topReservedHeight = max(0, safeAreaInsets.top - Self.dragHandleAreaHeight)
        // 面板自身的高度：只由窗口高度和顶部安全区决定。
        let panelHeight = max(0, bounds.height - topReservedHeight)
        let maximumDisplayHeight = panelHeight
        guard maximumDisplayHeight > 0 else { return nil }

        let panelWidth: CGFloat
        if let expandedInputBarWidth, expandedInputBarWidth > 0 {
            panelWidth = min(
                bounds.width,
                expandedInputBarWidth + AppAgentChatPanelContainerLayout.horizontalOutset * 2
            )
        } else {
            panelWidth = bounds.width
        }

        let listBottomInset = min(
            maximumDisplayHeight,
            max(0, safeAreaInsets.bottom + inputBarHeight)
        )
        let peekHeight = min(
            maximumDisplayHeight,
            max(0, listBottomInset + Self.dragHandleAreaHeight)
        )
        let halfHeight = (peekHeight + maximumDisplayHeight) / 2

        panelSize = CGSize(width: panelWidth, height: panelHeight)
        self.peekHeight = peekHeight
        self.halfHeight = halfHeight
        self.maximumDisplayHeight = maximumDisplayHeight
        self.listBottomInset = listBottomInset
        self.inputBarHeight = inputBarHeight
    }

    /// 交给 BODragScroll 的已排序、去重档位，避免紧凑窗口中多个业务档位重合。
    var detentHeights: [CGFloat] {
        [peekHeight, halfHeight, maximumDisplayHeight].reduce(into: []) { result, height in
            guard height > 0 else { return }
            if let last = result.last, abs(last - height) <= 0.5 { return }
            result.append(height)
        }
    }

    /// 返回业务档位在当前几何中的展示高度。
    func height(for detent: AppAgentChatPanelDetent) -> CGFloat {
        switch detent {
        case .peek:
            return peekHeight
        case .half:
            return halfHeight
        case .full:
            return maximumDisplayHeight
        }
    }

    /// 顶栏即将被输入栏盖住的最后一段距离。相同高度在两个手势方向使用同一进度。
    func inputBarHandoffProgress(at displayHeight: CGFloat) -> CGFloat {
        let span = min(halfHeight - peekHeight, AppAgentChatPanelMetrics.navigationBarHeight + 12)
        guard span > 0.5 else {
            return displayHeight <= peekHeight + 0.5 ? 1 : 0
        }
        return AppAgentGeometry.clamp((peekHeight + span - displayHeight) / span, 0, 1)
    }

    /// 将任意展示高度映射到当前几何中距离最近的业务档位。
    ///
    /// 紧凑窗口中多个业务档位可能对应同一个物理高度；距离相同时优先保留原业务档位，
    /// 避免窗口恢复后把原来的 half/full 错误恢复成 peek。
    func nearestDetent(
        to displayHeight: CGFloat,
        preferredDetent: AppAgentChatPanelDetent? = nil
    ) -> AppAgentChatPanelDetent {
        let distances = AppAgentChatPanelDetent.allCases.map { detent in
            (detent: detent, distance: abs(height(for: detent) - displayHeight))
        }
        guard let minimumDistance = distances.map({ $0.distance }).min() else { return .half }

        if let preferredDetent,
           let preferredDistance = distances.first(where: { $0.detent == preferredDetent })?.distance,
           abs(preferredDistance - minimumDistance) <= 0.5 {
            return preferredDetent
        }
        return distances.first(where: { abs($0.distance - minimumDistance) <= 0.5 })?.detent ?? .half
    }

    /// 把布局回调保留下来的旧展示高度约束到新几何的合法范围。
    func clampedDisplayHeight(_ displayHeight: CGFloat) -> CGFloat {
        min(maximumDisplayHeight, max(peekHeight, displayHeight))
    }
}

/// ChatPanel 内部层级的一次纯布局结果。
///
/// `contentFrame` 始终以完整 `contentAreaFrame` 为坐标基准；viewport 只按当前展示高度（以及 compact
/// 过渡的插值结果）裁切，实际聊天内容不会跟着重排。面板自身高度恒定，所以「展示高度变小」等价于
/// 「viewport 变矮」，多出来的内容留在可见区下方。
struct AppAgentChatPanelContentLayout: Equatable {
    /// A/B 过渡曲线系数；当前配置对应线性变化。
    static let compactTransitionEaseOutCoefficient: CGFloat = 1

    /// compact 状态与 inputBar 对齐所需的左右间距。
    static let compactHorizontalInset = AppAgentInputBarFramePolicy.horizontalInset

    /// 顶部拖拽指示条的固定尺寸。
    static let grabberSize = CGSize(width: 36, height: 5)

    let dragHandleAreaFrame: CGRect
    let grabberFrame: CGRect
    let contentAreaFrame: CGRect
    let backgroundFrame: CGRect
    let viewportFrame: CGRect
    let contentFrame: CGRect
    let navigationBarFrame: CGRect
    let messageListFrame: CGRect
    /// 背景与 viewport 共用的圆角半径，四角相同。
    let cornerRadius: CGFloat
    let compactProgress: CGFloat

    init(
        bounds: CGRect,
        displayHeight: CGFloat,
        minimumDisplayHeight: CGFloat,
        compactTransitionStartDisplayHeight: CGFloat,
        compactHeight: CGFloat = AppAgentInputBarMetrics.barHeight
    ) {
        guard bounds.width > 0, bounds.height > 0 else {
            dragHandleAreaFrame = .zero
            grabberFrame = .zero
            contentAreaFrame = .zero
            backgroundFrame = .zero
            viewportFrame = .zero
            contentFrame = .zero
            navigationBarFrame = .zero
            messageListFrame = .zero
            cornerRadius = 0
            compactProgress = 0
            return
        }

        let dragHandleAreaHeight = min(Self.dragHandleAreaHeight, bounds.height)
        dragHandleAreaFrame = CGRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: dragHandleAreaHeight
        )
        grabberFrame = CGRect(
            x: (bounds.width - Self.grabberSize.width) / 2,
            y: (dragHandleAreaHeight - Self.grabberSize.height) / 2,
            width: Self.grabberSize.width,
            height: Self.grabberSize.height
        )
        contentAreaFrame = CGRect(
            x: 0,
            y: dragHandleAreaHeight,
            width: bounds.width,
            height: max(0, bounds.height - dragHandleAreaHeight)
        )

        // 【竖向收起进度计算点】展示高度从 half 档降到最小档时，进度由展开端增长到收起端；
        // `compactTransitionCurve(_:)` 是唯一的曲线入口，后续可在不修改 A/B 几何的情况下更换曲线。
        let normalizedDisplayHeight = max(0, displayHeight)
        let normalizedMinimumHeight = AppAgentGeometry.clamp(minimumDisplayHeight, 0, bounds.height)
        let transitionStart = AppAgentGeometry.clamp(
            compactTransitionStartDisplayHeight,
            normalizedMinimumHeight,
            bounds.height
        )
        let transitionSpan = transitionStart - normalizedMinimumHeight
        let linearCompactProgress: CGFloat
        if transitionSpan > 0.001 {
            linearCompactProgress = AppAgentGeometry.clamp(
                (transitionStart - normalizedDisplayHeight) / transitionSpan,
                0,
                1
            )
        } else {
            // 紧凑窗口中 half 与最小档可能重合，避免除零并确保最小态仍完整对齐 inputBar。
            linearCompactProgress = normalizedDisplayHeight <= normalizedMinimumHeight ? 1 : 0
        }
        compactProgress = Self.compactTransitionCurve(linearCompactProgress)

        // 背景与 viewport 的高度**只由展示高度决定**，和面板自身高度无关：面板高度恒定，
        // 键盘抬起只让展示高度变小，多出来那一段留在可见区下方被裁掉。
        // compact 过渡区间内锚在 A 点（transitionStart）上，再由 compactProgress 插到 B 点。
        let presentationSourceHeight = min(
            contentAreaFrame.height,
            max(0, max(normalizedDisplayHeight, transitionStart) - dragHandleAreaHeight)
        )
        let sourceFrame = CGRect(
            x: 0,
            y: 0,
            width: contentAreaFrame.width,
            height: presentationSourceHeight
        )

        // B 状态：最小展示高度下，背景和 viewport 与展开态 inputBar 的背景区域对齐。
        let compactInset = min(Self.compactHorizontalInset, contentAreaFrame.width / 2)
        let compactFrame = CGRect(
            x: compactInset,
            y: 0,
            width: max(0, contentAreaFrame.width - compactInset * 2),
            height: min(compactHeight, contentAreaFrame.height)
        )

        let presentationFrame = Self.interpolate(
            from: sourceFrame,
            to: compactFrame,
            progress: compactProgress
        )
        backgroundFrame = presentationFrame
        viewportFrame = presentationFrame

        // viewport 缩小时通过负 origin 保持内容在 contentArea 坐标系中的原始位置和完整尺寸。
        contentFrame = CGRect(
            x: -presentationFrame.minX,
            y: -presentationFrame.minY,
            width: contentAreaFrame.width,
            height: contentAreaFrame.height
        )
        let navigationBarHeight = min(
            AppAgentChatPanelMetrics.navigationBarHeight,
            contentFrame.height
        )
        navigationBarFrame = CGRect(
            x: contentFrame.minX,
            y: contentFrame.minY,
            width: contentFrame.width,
            height: navigationBarHeight
        )
        messageListFrame = CGRect(
            x: contentFrame.minX,
            y: navigationBarFrame.maxY,
            width: contentFrame.width,
            height: max(0, contentFrame.height - navigationBarHeight)
        )

        // 四角始终同半径，高于 A 点也不变直角：宿主预留底部高度时面板底边可能离开屏幕底部，
        // 直角会在拉起途中突然露出来。
        let maximumRadius = max(0, min(presentationFrame.width, presentationFrame.height) / 2)
        cornerRadius = min(
            maximumRadius,
            Self.interpolate(
                from: AppAgentChatPanelGeometry.cornerRadius,
                to: AppAgentInputBarMetrics.expandedCornerRadius,
                progress: compactProgress
            )
        )
    }

    private static var dragHandleAreaHeight: CGFloat {
        AppAgentChatPanelGeometry.dragHandleAreaHeight
    }

    /// A/B 跟手变化的统一曲线入口；具体曲线由 `compactTransitionEaseOutCoefficient` 配置。
    private static func compactTransitionCurve(_ linearProgress: CGFloat) -> CGFloat {
        AppAgentGeometry.easeOut(
            linearProgress,
            coefficient: compactTransitionEaseOutCoefficient
        )
    }

    private static func interpolate(from start: CGFloat, to end: CGFloat, progress: CGFloat) -> CGFloat {
        start + (end - start) * AppAgentGeometry.clamp(progress, 0, 1)
    }

    static func interpolate(from start: CGRect, to end: CGRect, progress: CGFloat) -> CGRect {
        CGRect(
            x: interpolate(from: start.minX, to: end.minX, progress: progress),
            y: interpolate(from: start.minY, to: end.minY, progress: progress),
            width: interpolate(from: start.width, to: end.width, progress: progress),
            height: interpolate(from: start.height, to: end.height, progress: progress)
        )
    }
}

#endif
