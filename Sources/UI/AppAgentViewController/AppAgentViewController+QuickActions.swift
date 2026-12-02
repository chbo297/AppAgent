//
//  AppAgentViewController+QuickActions.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

extension AppAgentViewController {
    /// 输入栏识别手势，面板负责选中样式，控制器只负责展示和执行已有动作。
    func handleQuickActionsGesture(_ event: AppAgentInputBarQuickActionsGestureEvent) {
        switch event.phase {
        case .began:
            makeQuickActionsHapticGenerator().impactOccurred()
            showQuickActions(animated: true)
        case .moved:
            quickActionsView?.highlightItem(at: event.locationInHost)
        case .ended:
            quickActionsView?.highlightItem(at: event.locationInHost)
            let action = quickActionsView?.highlightedAction
            let selectedAt = Date()
            // 先摘掉面板，再改变输入栏 frame，避免面板跟着输入栏收缩或移动；松手时面板淡出。
            dismissQuickActions(animated: true)
            action?.handler(selectedAt)
        case .cancelled:
            dismissQuickActions()
        }
    }

    func makeQuickActionsSnapshot() -> [AppAgentQuickAction] {
        let collapsed = inputBar.isCollapsed
        var snapshot = [
            AppAgentQuickAction(
                title: collapsed ? "展开" : "收起",
                imageProvider: {
                    UIImage(systemName: collapsed ? "chevron.left" : "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium))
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

    func showQuickActions(animated: Bool) {
        dismissQuickActions()
        let panel = AppAgentQuickActionsView(actions: makeQuickActionsSnapshot())
        // 原按钮行选中时圆环保持按下的放大尺寸，选中其他行或移出菜单时缩回输入栏里的原尺寸。
        panel.onHighlightChange = { [weak self] index in
            self?.inputBar.menuButton.setPressFeedback(index == 0)
        }
        inputBar.setQuickActionsVisible(true)
        panel.show(
            anchorFrame: quickActionsAnchorFrame,
            in: view,
            below: inputBar.menuButton,
            animated: animated
        )
        quickActionsView = panel
    }

    func dismissQuickActions(animated: Bool = false) {
        quickActionsView?.dismiss(animated: animated)
        quickActionsView = nil
        inputBar.setQuickActionsVisible(false)
        inputBar.menuButton.setPressFeedback(false)
    }

    private func makeQuickActionsHapticGenerator() -> UIImpactFeedbackGenerator {
        if #available(iOS 17.5, *) {
            return UIImpactFeedbackGenerator(style: .medium, view: view)
        }
        return UIImpactFeedbackGenerator(style: .medium)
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
