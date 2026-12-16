//
//  AppAgentViewController+QuickActions.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

extension AppAgentViewController {
    enum QuickActionsSource {
        case inputBar
        case chatPanel
    }

    /// 两个入口共用手势阶段、菜单展示及松手选中。
    func handleQuickActionsGesture(_ event: AppAgentInputBarQuickActionsGestureEvent, source: QuickActionsSource = .inputBar) {
        let anchor = source == .inputBar ? inputBar.menuButton : chatPanelView.navigationBar.collapseButton
        quickActionsPresentation.handle(event, from: anchor, in: view) {
            showQuickActions(animated: true, source: source)
        }
    }

    func makeQuickActionsSnapshot() -> [AppAgentQuickAction] {
        let collapsed = inputBar.isCollapsed
        // 展开态用实际收起落点，因为菜单按钮固定在输入栏左侧。
        let ballFrame = collapsed
            ? quickActionsAnchorFrame
            : AppAgentInputBarFramePolicy.preferredCollapsedFrame(inputBarLayoutContext)
        let ballOnLeft = ballFrame.midX <= view.bounds.midX
        let arrowPointsRight = collapsed ? ballOnLeft : !ballOnLeft
        var snapshot = [
            AppAgentQuickAction(
                title: collapsed ? "展开" : "收起",
                imageProvider: {
                    UIImage(
                        systemName: arrowPointsRight ? "chevron.right" : "chevron.left",
                        withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
                    )
                },
                handler: { [weak self] _ in
                    if collapsed {
                        self?.expandInputBar(animated: true)
                    } else {
                        self?.collapseInputBar(animated: true)
                    }
                }
            )
        ] + quickActions
        guard includesSettingsQuickAction else {
            return snapshot
        }
        snapshot.append(
            AppAgentQuickAction(
                title: "设置",
                imageProvider: {
                    UIImage(systemName: "gearshape", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium))
                },
                handler: { [weak self] _ in
                    self?.presentSettings()
                }
            )
        )
        return snapshot
    }

    /// 两种状态均以原按钮的 56×56pt 真实边界为锚点。
    var quickActionsAnchorFrame: CGRect {
        inputBar.convert(inputBar.menuButton.frame, to: view)
    }

    func showQuickActions(animated: Bool, source: QuickActionsSource = .inputBar) {
        dismissQuickActions()
        let navigationBar = chatPanelView.navigationBar
        let anchor: UIView
        let actions: [AppAgentQuickAction]
        switch source {
        case .inputBar:
            anchor = inputBar.menuButton
            actions = makeQuickActionsSnapshot()
            inputBar.setQuickActionsVisible(true)
        case .chatPanel:
            anchor = navigationBar.collapseButton
            actions = [
                AppAgentQuickAction(title: "收起对话面板", imageProvider: {
                    UIImage(systemName: "chevron.down")
                }, handler: { [weak navigationBar] _ in
                    navigationBar?.didTapCollapseButton()
                }),
                AppAgentQuickAction(title: "会话设置", imageProvider: {
                    UIImage(systemName: "gearshape")
                }, handler: { [weak navigationBar] _ in
                    navigationBar?.onSessionSettingsRequested?()
                })
            ]
        }
        quickActionsPresentation.show(
            from: anchor, in: view, anchorAction: actions.first, options: Array(actions.dropFirst()), animated: animated,
            onHighlight: { [weak self] index in
                if source == .inputBar {
                    self?.inputBar.menuButton.setPressFeedback(index == 0)
                }
            }, onDismiss: { [weak self] in
                self?.inputBar.setQuickActionsVisible(false)
                self?.inputBar.menuButton.setPressFeedback(false)
                self?.chatPanelView.navigationBar.setCollapsePressFeedback(false)
            }
        )
    }

    func dismissQuickActions(animated: Bool = false) {
        quickActionsPresentation.dismiss(animated: animated)
    }

    func cancelQuickActionsPress() {
        inputBar.cancelQuickActionsPress()
        chatPanelView.navigationBar.cancelQuickActionsPress()
        dismissQuickActions()
    }

    func cancelChatPanelQuickActionsIfAnchorMoved() {
        let button = chatPanelView.navigationBar.collapseButton
        guard quickActionsPresentation.anchor === button, let layout = quickActionsView?.layout else {
            return
        }
        if !layout.anchorFrame.isApproximatelyEqual(to: button.convert(button.bounds, to: view)) {
            cancelQuickActionsPress()
        }
    }

    func makeQuickActionsHapticGenerator() -> UIImpactFeedbackGenerator {
        AppAgentQuickActionsPresentation.makeImpactGenerator(in: view)
    }

    #if DEBUG
    /// 仅展示截图；真实长按由 recognizer 的 touchesBegan 开始计时。
    public func debugShowQuickActions(collapsed: Bool, highlightedIndex: Int) {
        if collapsed {
            collapseInputBar(animated: false)
        } else {
            expandInputBar(animated: false)
        }
        view.layoutIfNeeded()
        showQuickActions(animated: false)
        guard let panel = quickActionsView,
              let layout = panel.layout,
              panel.actions.indices.contains(highlightedIndex) else {
            return
        }
        let row = layout.rowFrame(at: highlightedIndex)
        panel.highlightItem(at: CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.minY + row.midY))
    }
    #endif
}
#endif
