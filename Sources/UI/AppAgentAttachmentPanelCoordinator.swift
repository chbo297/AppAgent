//
//  AppAgentAttachmentPanelCoordinator.swift
//  AppAgentUI
//
//  加号面板的几何与 BODragScroll 适配层。
//
//  面板和输入栏同级，都在 AppAgentViewController 里，拖拽容器盖在输入栏之上。面板（拖拽容器里的嵌入视图）从上到下是
//  固定行（拍照 / 图片 / 文件）和相册照片列表，展开、收起、下拉都是这一整块一起动。面板宽度与展开的对话面板一致，
//  三个展示高度：收起（0，完全收起）、默认（最多三行，不超过可用高度的一半）与全屏。输入栏只避让到默认高度，
//  面板拉得更高时直接盖住输入栏；低于默认高度时输入栏跟着往下，退到原位就停，面板继续往下收到 0。
//  没有相册读取权限时，最高档就是固定行加底部安全区，仍可下拉收起。
//  高于默认高度时面板内部换布局（列表上移、标题栏露出、固定行淡出），见 `AppAgentAttachmentPanelView.setHeaderReveal`。
//  收起时面板底色不透明，靠近收起档只淡出里面的内容，停在收起档才把面板移除。
//  切回键盘是另一条路：整块面板（含底色）在键盘完全展开后淡出，见 `dismissAfterKeyboardPresentation`。
//

#if canImport(UIKit)
import BODragScroll
import BOUIKit
import UIKit

/// 加号面板的纯几何：格子边长、固定行高度、三个展示高度和面板固定尺寸。不带主 actor 隔离，单测直接算。
struct AppAgentAttachmentPanelGeometry: Equatable {
    static let columnCount = 4
    static let visibleRowCount = 3
    static let tileSpacing: CGFloat = 8
    static let tileCornerRadius: CGFloat = 12
    static let panelCornerRadius: CGFloat = 16
    static let horizontalInset: CGFloat = 12
    static let topInset: CGFloat = 12

    /// 接近收起档的最后这段距离里，面板内容透明度从 1 渐变到 0（面板底色不变）。
    static let fadeDistance: CGFloat = 60

    /// 面板顶部的标题栏（左上角叉）高度。默认高度时被列表盖住，往全屏拉的前一半里逐渐露出。
    static let headerHeight: CGFloat = 52

    /// 面板顶边与输入栏底边之间的空隙。输入栏停的位置不变，默认高度让出这一段。
    static let inputBarGap: CGFloat = 8

    /// 一格边长：4 列加 3 个间距等分可用宽度，按像素向下取整，免得凑不满一行掉成 3 列。
    let tileSide: CGFloat
    /// 照片列表的留白：上边是和固定行之间的格间距，左右与固定行对齐。
    let sectionInset: UIEdgeInsets
    let bottomSafeAreaInset: CGFloat
    let showsRecentPhotos: Bool

    /// 固定行高度：顶部留白 + 一格。
    let sourceRowHeight: CGFloat

    /// 收起档：0，面板完全收到屏幕底边以下，不再露出底部安全区那一截。
    let collapsedHeight: CGFloat

    /// 默认展示高度：有读取权限时露出至多三行，无权限时保留固定行和底部安全区。
    /// 输入栏最多避让到这里再加上空隙。
    let defaultHeight: CGFloat

    /// 完全展开的展示高度：有读取权限时面板顶边可到顶部安全区下沿。
    let fullHeight: CGFloat

    /// BODragScroll 持有的固定面板尺寸，等于最高档位时的大小。
    let panelSize: CGSize

    init?(bounds: CGRect, safeAreaInsets: UIEdgeInsets, scale: CGFloat, showsRecentPhotos: Bool) {
        guard bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        self.showsRecentPhotos = showsRecentPhotos
        let columns = CGFloat(Self.columnCount)
        let inset = Self.horizontalInset
        let available = bounds.width - inset * 2 - Self.tileSpacing * (columns - 1)
        let pixelScale = max(1, scale)
        tileSide = max(0, floor(available / columns * pixelScale) / pixelScale)
        sectionInset = UIEdgeInsets(top: Self.tileSpacing, left: inset, bottom: Self.tileSpacing, right: inset)
        bottomSafeAreaInset = max(0, safeAreaInsets.bottom)
        sourceRowHeight = Self.topInset + tileSide

        let availableHeight = max(0, bounds.height - max(0, safeAreaInsets.top))
        if showsRecentPhotos {
            // 空间充足时默认露出固定行和两行照片。
            let listRows = CGFloat(Self.visibleRowCount - 1)
            fullHeight = availableHeight
            defaultHeight = min(
                fullHeight / 2,
                sourceRowHeight + Self.tileSpacing + tileSide * listRows + Self.tileSpacing * (listRows - 1)
                    + bottomSafeAreaInset - Self.inputBarGap
            )
        } else {
            defaultHeight = min(availableHeight, sourceRowHeight + bottomSafeAreaInset)
            fullHeight = defaultHeight
        }
        collapsedHeight = 0
        panelSize = CGSize(width: bounds.width, height: fullHeight)
    }

    var detentHeights: [CGFloat] {
        showsRecentPhotos ? [collapsedHeight, defaultHeight, fullHeight] : [collapsedHeight, defaultHeight]
    }

    /// 输入栏在这一展示高度下要让出的底部高度：面板顶边之上再空出 `inputBarGap`；跟着面板往下走，但不跟着往上超过默认高度。
    /// 空隙随面板内容一起淡掉。往下最多退到底部安全区（输入栏的原位），面板再往下收到 0 时输入栏不跟着掉进安全区，
    /// 移除面板时也不跳。
    func inputBarAvoidanceHeight(forDisplayHeight displayHeight: CGFloat) -> CGFloat {
        let followingPanel = min(max(0, displayHeight), defaultHeight)
            + Self.inputBarGap * contentAlpha(forDisplayHeight: displayHeight)
        return max(bottomSafeAreaInset, followingPanel)
    }

    /// 面板内容透明度：离收起档还剩 `fadeDistance` 以内时线性降到 0，其余时候为 1。面板本身始终不透明。
    func contentAlpha(forDisplayHeight displayHeight: CGFloat) -> CGFloat {
        min(1, max(0, (displayHeight - collapsedHeight) / Self.fadeDistance))
    }


    /// 标题栏露出进度：默认高度及以下为 0，到默认与全屏的正中间为 1。面板内部的换布局都按它走。
    func headerRevealProgress(forDisplayHeight displayHeight: CGFloat) -> CGFloat {
        let distance = (fullHeight - defaultHeight) / 2
        guard distance > 0.5 else {
            return 0
        }
        return min(1, max(0, (displayHeight - defaultHeight) / distance))
    }
}

/// 加号面板与 BODragScroll 之间的唯一适配层：拥有拖拽容器和固定尺寸面板，负责尺寸、档位、
/// 展开 / 收起的滚动、内容透明度，以及把展示高度折算成输入栏的避让高度。输入栏怎么落位仍由控制器决定。
@MainActor
final class AppAgentAttachmentPanelCoordinator: NSObject {
    /// 展开 / 收起都用系统滚动：每一帧都发布展示高度，输入栏和透明度逐帧跟住。
    private static let movementOptions = BODragScrollMovementOptions(style: .systemScroll)

    /// 与展开的对话面板水平对齐的透明外层，切换到键盘时整层淡出。
    let containerView = UIView()

    let dragScrollView = BODragScrollView(frame: .zero)

    /// 面板：固定行 + 照片列表 + 标题栏，整块放在拖拽容器里。
    let panelView = AppAgentAttachmentPanelView(sources: AppAgentInputBarAttachmentSource.allCases)

    /// 展示高度变化（拖动、回弹、程序化移动）；控制器据此重排输入栏、上报遮挡。
    var onDisplayHeightChanged: (() -> Void)?
    var onMovementEnded: (() -> Void)?

    /// 面板停在收起档、已经移除（点叉和下拉到底都走这里）；控制器据此退出附件输入态。
    var onCollapsed: (() -> Void)?

    private(set) var geometry: AppAgentAttachmentPanelGeometry?

    /// 面板在屏幕上，包含收起和淡出过程。
    private(set) var isPresented = false

    /// 这次收起已经提交（松手时目标就是收起档）：附件输入态已经退出，面板还在把剩下的一段滑完。
    private var isCollapseCommitted = false

    /// 最近一次移动（松手或程序化滚动）的落点，由 `willMoveToDisplayHeight` 记下。
    private var latestMoveTarget: CGFloat?

    /// 淡出时面板仍可见，输入栏已经交给键盘布局。
    private var keyboardDismissal: UUID?

    var avoidsInputBar: Bool {
        isPresented && keyboardDismissal == nil
    }

    override init() {
        super.init()
        containerView.backgroundColor = .clear
        containerView.isHidden = true
        // 外层不挡点击：面板以外的地方照常穿透给对话面板与宿主。
        containerView.bo_skipsSelfInHitTest = true
        dragScrollView.backgroundColor = .clear
        // 面板底边在屏幕外，阴影 / 回弹都不裁。
        dragScrollView.clipsToBounds = false
        dragScrollView.keyboardDismissMode = .none
        dragScrollView.behaviorProvider = self
        dragScrollView.eventDelegate = self

        var configuration = dragScrollView.configuration
        // 默认的组合滚动轴：在默认高度上往上滑先把面板拉到全屏，再滚格子；往下滑先滚回格子顶部再收面板。
        configuration.handoff.mode = .coordinated
        // 收起档就是最低点，不再往下越界；全屏时顶边也不再往上越界。
        configuration.bounce.allowsPanelTopBounce = false
        configuration.bounce.allowsPanelBottomBounce = false
        dragScrollView.configuration = configuration
        containerView.addSubview(dragScrollView)
        panelView.onHeaderClose = { [weak self] in
            self?.returnToDefaultHeight()
        }
    }

    var displayHeight: CGFloat {
        dragScrollView.displayHeight
    }

    /// 输入栏此刻要让出的底部高度；面板收起时为 0。
    var inputBarAvoidanceHeight: CGFloat {
        guard isPresented, let geometry else {
            return 0
        }
        return geometry.inputBarAvoidanceHeight(forDisplayHeight: displayHeight)
    }

    /// 面板实际露出来的区域（控制器坐标）；收起时为 nil。
    var visibleFrame: CGRect? {
        guard isPresented, !containerView.isHidden else {
            return nil
        }
        let frame = containerView.frame
        let height = min(displayHeight, frame.height)
        guard height > 0.5 else {
            return nil
        }
        return CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
    }

    /// 按控制器最新的 bounds、安全区和屏幕倍率更新面板尺寸与档位。
    func updateLayout(frame: CGRect, safeAreaInsets: UIEdgeInsets, scale: CGFloat) {
        containerView.bo_setFrame(frame)
        dragScrollView.bo_setFrame(containerView.bounds)
        guard let newGeometry = AppAgentAttachmentPanelGeometry(
            bounds: containerView.bounds,
            safeAreaInsets: safeAreaInsets,
            scale: scale,
            showsRecentPhotos: panelView.canBrowseAlbums()
        ), newGeometry != geometry else {
            return
        }
        let previousGeometry = geometry
        let followsCompactHeight = previousGeometry.map { previous in
            !previous.showsRecentPhotos && abs(displayHeight - previous.defaultHeight) <= 0.5
        } ?? false
        let staysAtDefaultHeight = followsCompactHeight && avoidsInputBar
            && dragScrollView.isUserInteractionEnabled && !dragScrollView.isTracking
        geometry = newGeometry
        panelView.apply(newGeometry)
        if isPresented, previousGeometry?.showsRecentPhotos != newGeometry.showsRecentPhotos {
            panelView.discardAlbumCache()
            panelView.reloadRecentPhotos()
        }
        dragScrollView.detentHeights = newGeometry.detentHeights
        if dragScrollView.panelView == nil {
            // provider、configuration 和 detent 先就绪，最后赋 panelView 才能得到正确首次布局。
            dragScrollView.panelView = panelView
        } else {
            dragScrollView.invalidatePanelLayout()
        }
        dragScrollView.setNeedsLayout()
        dragScrollView.layoutIfNeeded()
        if staysAtDefaultHeight, abs(displayHeight - newGeometry.defaultHeight) > 0.5 {
            // 固定行随窗口宽度变高时，仍要完整露出这一行和底部安全区。
            dragScrollView.scroll(toDisplayHeight: newGeometry.defaultHeight, animated: false)
        }
        if isPresented {
            // 窗口改尺寸时展示高度可能不变，淡出进度仍要按新的默认档和全屏档计算。
            updatePanelAlpha()
        }
    }

    /// 展开：没在屏幕上时先重读照片、从 `startHeight` 起步（键盘在时是键盘高度，输入栏不先掉到底；否则是收起档），
    /// 再滚到默认高度；收起途中再点加号直接滚回默认高度。输入栏和透明度都由展示高度回调逐帧驱动。
    func present(animated: Bool, startHeight: CGFloat) {
        guard let geometry else {
            return
        }
        // 收起途中再点加号：撤回这次收起，面板从当前位置滚回默认高度。
        isCollapseCommitted = false
        if !isPresented || keyboardDismissal != nil {
            keyboardDismissal = nil
            isPresented = true
            panelView.reloadRecentPhotos()
            panelView.collectionView.setContentOffset(.zero, animated: false)
            // 重新打开时取消上次淡出，恢复面板透明度。
            containerView.layer.removeAllAnimations()
            containerView.alpha = 1
            containerView.isHidden = false
            // 从键盘切过来时面板顶边起在键盘顶边下方一个空隙，输入栏原地不动。
            let start = min(
                geometry.defaultHeight,
                max(geometry.collapsedHeight, startHeight - AppAgentAttachmentPanelGeometry.inputBarGap)
            )
            dragScrollView.scroll(toDisplayHeight: start, animated: false)
            updatePanelAlpha()
        }
        dragScrollView.isUserInteractionEnabled = true
        dragScrollView.scroll(
            toDisplayHeight: geometry.defaultHeight,
            animated: canAnimate(animated),
            options: Self.movementOptions
        )
    }

    /// 收起（点叉）：和下拉到底同一条路，滚到收起档。确定要落到收起档的那一刻就退出附件输入态（见
    /// `willMoveToDisplayHeight`），停稳后在 `finishCollapseIfNeeded` 里移除面板。
    func collapse(animated: Bool) {
        // 松手时已经提交了收起：面板正在减速滑向收起档，不再发新的滚动去打断它。
        guard avoidsInputBar, !isCollapseCommitted, let geometry else {
            return
        }
        // 已经退出附件输入态，收起途中不让手指把面板拖回来。
        dragScrollView.isUserInteractionEnabled = false
        let animated = canAnimate(animated)
        dragScrollView.scroll(
            toDisplayHeight: geometry.collapsedHeight,
            animated: animated,
            options: Self.movementOptions
        )
        if !animated {
            finishCollapseIfNeeded()
        }
    }

    /// 标题栏的叉：回到默认高度（不收起面板）。
    func returnToDefaultHeight() {
        guard isPresented, let geometry else {
            return
        }
        dragScrollView.scroll(
            toDisplayHeight: geometry.defaultHeight,
            animated: canAnimate(true),
            options: Self.movementOptions
        )
    }

    /// 键盘展开后，面板留在原位独立淡出，结束时再归零展示高度。
    func dismissAfterKeyboardPresentation() {
        guard avoidsInputBar else {
            return
        }
        let dismissal = UUID()
        keyboardDismissal = dismissal
        dragScrollView.isUserInteractionEnabled = false
        UIView.animate(
            withDuration: 0.2,
            delay: 0,
            options: [.curveEaseOut, .beginFromCurrentState, .overrideInheritedDuration, .overrideInheritedCurve],
            animations: {
                self.containerView.alpha = 0
            },
            completion: { [weak self] _ in
                guard let self, self.keyboardDismissal == dismissal else {
                    return
                }
                self.keyboardDismissal = nil
                self.isPresented = false
                self.containerView.isHidden = true
                self.dragScrollView.scroll(toDisplayHeight: 0, animated: false)
                self.panelView.discardAlbumCache()
                self.onDisplayHeightChanged?()
            }
        )
    }

    private func canAnimate(_ animated: Bool) -> Bool {
        animated && containerView.window != nil
    }

    private func updatePanelAlpha() {
        guard let geometry else {
            return
        }
        // 只淡内容，面板底色始终不透明，收起途中不露出后面的东西。
        panelView.contentView.alpha = geometry.contentAlpha(forDisplayHeight: displayHeight)
        panelView.setHeaderReveal(geometry.headerRevealProgress(forDisplayHeight: displayHeight))
    }

    /// 确定要落到收起档：立刻退出附件输入态（加号变回、控制器收尾），不等面板慢慢滑到底。
    /// 面板仍在屏幕上把剩下的一段滑完，输入栏继续逐帧跟着展示高度走；停稳后再移除。
    private func commitCollapse() {
        guard avoidsInputBar, !isCollapseCommitted else {
            return
        }
        isCollapseCommitted = true
        // 已经收起，剩下的减速里不让手指把面板拖回来。
        dragScrollView.isUserInteractionEnabled = false
        onCollapsed?()
    }

    /// 停在收起档才算收起：移除面板。没在松手时提前提交的（如无动画的收起），这里补一次。
    /// 中途被拖回或重新展开的不会走到这里。
    private func finishCollapseIfNeeded() {
        guard avoidsInputBar, let geometry, displayHeight <= geometry.collapsedHeight + 0.5 else {
            return
        }
        commitCollapse()
        isPresented = false
        isCollapseCommitted = false
        containerView.isHidden = true
        // 相册列表缓存只活在这一次面板展示里，下次打开重读。
        panelView.discardAlbumCache()
    }

    private func isCollapsedTarget(_ displayHeight: CGFloat) -> Bool {
        guard let geometry else {
            return false
        }
        return displayHeight <= geometry.collapsedHeight + 0.5
    }
}

// MARK: - BODragScrollBehaviorProvider

extension AppAgentAttachmentPanelCoordinator: BODragScrollBehaviorProvider {
    func dragScrollView(
        _ dragScrollView: BODragScrollView,
        sizeFor panelView: UIView,
        firstLayout: Bool,
        proposedDisplayHeight: inout CGFloat
    ) -> CGSize? {
        guard panelView === self.panelView, let geometry else {
            return nil
        }
        if firstLayout {
            proposedDisplayHeight = geometry.collapsedHeight
        } else {
            // 旋转 / 分屏后落回新几何的档位范围内，不打断进行中的拖动。
            proposedDisplayHeight = min(geometry.fullHeight, max(geometry.collapsedHeight, proposedDisplayHeight))
        }
        return geometry.panelSize
    }
}

// MARK: - BODragScrollEventDelegate

extension AppAgentAttachmentPanelCoordinator: BODragScrollEventDelegate {
    func dragScrollView(
        _ dragScrollView: BODragScrollView,
        didChangeDisplayHeight displayHeight: CGFloat
    ) {
        guard isPresented else {
            return
        }
        updatePanelAlpha()
        onDisplayHeightChanged?()
    }

    /// 手指松开时 BODragScroll 已经算好了最终落点：目标是收起档就提交收起，不等 `didBecomeIdle`。
    /// 松手后的减速 / 回弹还要滑一段，等它停稳再切状态，用户会感觉明显慢了一拍。
    ///
    /// - 只认 `.dragRelease`：展开时先瞬移到收起档再滚上去、点叉 / 下滑输入栏的程序化收起，都会以收起档为目标
    ///   发这个回调；后两者在发起前已经退出了附件输入态，前者不能被当成收起。
    /// - 推到下一轮主线程再提交：这个回调里同步改状态，BODragScroll 会当成新的移动请求，取消正在开始的减速。
    func dragScrollView(
        _ dragScrollView: BODragScrollView,
        willMoveToDisplayHeight displayHeight: CGFloat,
        reason: BODragScrollMovementReason
    ) {
        latestMoveTarget = displayHeight
        guard reason == .dragRelease, isPresented, isCollapsedTarget(displayHeight) else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            // 这期间又有新的移动（重新拖动松手、点加号滚回默认高度）就以新的落点为准。
            guard let self, let target = self.latestMoveTarget, self.isCollapsedTarget(target) else {
                return
            }
            self.commitCollapse()
        }
    }

    /// 拖拽松手、程序化滚动都停稳后回调一次：停在收起档就移除。
    func dragScrollView(
        _ dragScrollView: BODragScrollView,
        didBecomeIdleAtDisplayHeight displayHeight: CGFloat
    ) {
        finishCollapseIfNeeded()
        onMovementEnded?()
    }
}

#endif
