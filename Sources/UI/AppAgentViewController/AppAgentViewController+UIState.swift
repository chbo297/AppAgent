//
//  AppAgentViewController+UIState.swift
//  AppAgentUI
//
//  把「AppAgent 现在长在哪、挡住了宿主什么」报给宿主。
//
//  只有一个出口：`notifyUIStateChangeIfNeeded`。所有几何写入路径最后都汇到这里，
//  再按几何判等去重，所以多调几次无害、少调一次才要命。发射点有四类：
//    1. `applyInputBarFrame` —— 输入栏、面板容器、键盘避让（reason 由调用方给）
//    2. 面板滚动控件停稳 —— 竖向移动的最终遮挡（`chatPanelHeightPan`）
//    3. 侧栏 / 语音浮层 / 决策卡片的显隐
//    4. `AgentUI.show()/hide()`（`visibility`）
//

#if canImport(UIKit)
import UIKit

extension AppAgentViewController {

    /// 宿主可随时主动查当前展示状态（push 之外的 pull 入口）。
    public var uiState: AppAgentUIState {
        currentUIState(reason: .layout, animation: .immediate)
    }

    /// 当前会话此刻和这套界面的绑定状态，按实况现算界面显隐、对话面板与工作区展开、App 和窗口场景的活动状态。`syncSessionUIBinding()` 把它写进绑定的会话（`AISession.uiBinding`）。
    var uiBinding: SessionUIBinding {
        SessionUIBinding(
            isUIVisible: isUIVisible,
            isChatPanelExpanded: !isChatPanelCollapsed && !isChatPanelYieldingToWorkspace,
            isWorkspaceExpanded: isWorkspaceExpanded,
            isApplicationActive: isApplicationActive,
            isSceneActive: isSceneActive
        )
    }

    private var isWorkspaceExpanded: Bool {
        workspace?.shouldPresent(allowingNewPage: !isChatPanelCollapsed || workspaceFocus == .fullscreen) == true
    }

    /// 对话界面整体在显示（含收成小球）。不为读状态而加载视图。
    private var isUIVisible: Bool {
        uiOwner?.isVisible ?? (viewIfLoaded?.window.map { window in
            !window.isHidden
        } ?? false)
    }

    /// 输入栏收成了小球（对话面板随之收起）。界面隐藏时是下次显示的样子。
    private var isChatPanelCollapsed: Bool {
        uiOwner.map { owner in
            owner.displayState == .collapsed
        } ?? inputBar.isCollapsed
    }

    /// 把绑定状态写进当前会话。只有前台界面能接管别的界面已绑定的会话；后台界面只更新自己写的那份。
    func syncSessionUIBinding() {
        guard let session = currentSession else {
            return
        }
        session.setUIBinding(uiBinding, owner: ObjectIdentifier(self), takesOver: allowsUIUpdates)
    }

    /// 会话不再绑定在这套界面上（切走、换 agent、界面卸载）。
    func releaseSessionUIBinding(_ session: AISession?) {
        session?.clearUIBinding(owner: ObjectIdentifier(self))
    }

    /// 用已有的 UI 快照判等，工作区显隐变化时同步会话与宿主。
    func reportWorkspaceExpansionIfChanged() {
        guard lastReportedUIState?.isWorkspaceExpanded != isWorkspaceExpanded else {
            return
        }
        notifyUIStateChangeIfNeeded(reason: .workspace)
    }

    func notifyUIStateChangeIfNeeded(
        reason: AppAgentUIChangeReason,
        animation: AppAgentUIAnimation = .immediate
    ) {
        // 几何跟手保留在 UIKit。根视图布局不能绕过手势的最终遮挡通知。
        switch reason {
        case .expandedResizePan, .collapsedMovePan:
            return
        case .attachmentPanel:
            guard !attachmentPanelCoordinator.dragScrollView.isMovementActive else {
                return
            }
        case .layout:
            if lastReportedUIState != nil,
               chatPanelCoordinator.dragScrollView.isMovementActive
                || attachmentPanelCoordinator.dragScrollView.isMovementActive
                || isDraggingExpandedInputBar || isDraggingCollapsedInputBar {
                return
            }
        default:
            break
        }
        syncSessionUIBinding()
        guard uiDelegate != nil || workspace != nil, isViewLoaded else {
            return
        }
        let state = currentUIState(reason: reason, animation: animation)

        // 判等只看几何与显隐：reason / animation 是伴随信息，不该把「同一份画面」报第二次。
        if let last = lastReportedUIState, last.hasSameGeometry(as: state) {
            // 面板本来就在最小档时，焦点变化仍需更新工作区的进度展示。
            if reason == .workspace {
                workspace?.chatViewController(self, didChangeUIState: state)
            }
            return
        }
        lastReportedUIState = state
        uiDelegate?.appAgentUIStateDidChange(state)
        workspace?.chatViewController(self, didChangeUIState: state)
    }

    private func currentUIState(
        reason: AppAgentUIChangeReason,
        animation: AppAgentUIAnimation
    ) -> AppAgentUIState {
        // window 被显式隐藏时什么都挡不住，areas 必须清空——宿主只看 areas 也不会判错。
        // 还没挂到 window 上（首次布局、单元测试）则照常给几何：见 `uiCoordinateSpace`。
        let isHidden = uiOwner.map { owner in
            !owner.isVisible
        } ?? (view.window?.isHidden ?? false)
        return AppAgentUIState(
            reason: reason,
            // 键盘那条路把 `layoutInputBar` 包在键盘自己的动画块里跑，inputBar 侧拿到的是
            // `.immediate`；真正的时长和曲线只有 ambient 那份记得住，宿主要靠它才能同速。
            animation: ambientKeyboardAnimation ?? animation,
            isWindowVisible: isUIVisible,
            isInputBarCollapsed: isChatPanelCollapsed,
            isWorkspaceExpanded: isWorkspaceExpanded,
            keyboardHeight: isHidden ? 0 : inputBarBottomAvoidanceHeight,
            areas: isHidden ? [] : currentOccludingAreas()
        )
    }

    /// 上报用的坐标系：宿主 window。
    ///
    /// 没挂到 window 上时退回控制器自己的 view——`AppAgentWindow` 全屏、`rootViewController.view`
    /// 铺满整个 window，两个坐标系在真实配置下**数值相同**，所以这不是近似而是等价；
    /// 同时让不能建 UIWindow 的 Catalyst package test 也能验证几何。
    private var uiCoordinateSpace: UICoordinateSpace {
        view.window ?? view
    }

    /// 当前盖住宿主的所有区域。
    ///
    /// 对话面板取的是 **`viewportView`**：它 `clipsToBounds = true`，是裁切后真正可见的那块。
    /// 别换成容器 frame（容器按注释明确「不参与裁切」）或 `messageListFrame`（列表按完整
    /// contentArea 布局，底边通常在可见区外面——决策卡片就是踩这个坑踩出来的）。
    private func currentOccludingAreas() -> [AppAgentOccludingArea] {
        var areas: [AppAgentOccludingArea] = []
        appendOccludingArea(&areas, kind: .inputBar, source: inputBar)
        appendOccludingArea(&areas, kind: .chatPanel, source: chatPanelView.viewportView)
        appendOccludingArea(&areas, kind: .sessionSidebar, source: sessionSidebarView)
        appendOccludingArea(&areas, kind: .voiceInputOverlay, source: voiceInputOverlayView)
        appendOccludingArea(&areas, kind: .decisionCard, source: chatPanelView.decisionCard)
        if let frame = attachmentPanelCoordinator.visibleFrame {
            areas.append(
                AppAgentOccludingArea(
                    kind: .attachmentPanel,
                    frame: uiCoordinateSpace.convert(frame, from: view),
                    opacity: 1
                )
            )
        }
        return areas
    }

    private func appendOccludingArea(
        _ areas: inout [AppAgentOccludingArea],
        kind: AppAgentOccludingArea.Kind,
        source: UIView
    ) {
        guard source.isDescendant(of: view) else {
            return
        }
        let opacity = effectiveOpacity(of: source)
        guard opacity > 0.001,
              source.bounds.width > 0.5,
              source.bounds.height > 0.5 else {
            return
        }
        areas.append(
            AppAgentOccludingArea(
                kind: kind,
                frame: uiCoordinateSpace.convert(source.bounds, from: source),
                opacity: opacity
            )
        )
    }

    /// 逐级乘上祖先的 alpha：面板淡出是写在**容器**上的，只看 viewport 自己的 alpha 会
    /// 报出「透明了但还在挡」的假遮挡。任意一级 hidden 直接算 0。
    private func effectiveOpacity(of source: UIView) -> CGFloat {
        var opacity = source.isHidden ? 0 : source.alpha
        var node = source.superview
        while let current = node, current !== view, opacity > 0 {
            opacity = current.isHidden ? 0 : opacity * current.alpha
            node = current.superview
        }
        return opacity
    }
}

extension AppAgentUIState {
    /// 几何与显隐是否完全一致（忽略 reason / animation）。
    func hasSameGeometry(as other: AppAgentUIState) -> Bool {
        isWindowVisible == other.isWindowVisible
            && isInputBarCollapsed == other.isInputBarCollapsed
            && isWorkspaceExpanded == other.isWorkspaceExpanded
            && abs(keyboardHeight - other.keyboardHeight) < 0.5
            && areas == other.areas
    }
}

#endif
