//
//  AppAgentWorkspaceContainerVC.swift
//  AppAgent — 工作区容器（每个 AgentUI 一个，里面只放那一个工作区页面）
//
//  容器是对话界面（`AppAgentViewController`）的子控制器，视图放在会话容器（`AppAgentSessionContainerView`）
//  里对话面板之下，不进宿主的界面层级。没有页面时隐藏根视图，触摸穿透到宿主窗口。
//  内部用标准 UIKit containment 承载当前页面：增删 child 驱动真实 appear/disappear
//  （而非 isHidden，后者不触发生命周期回调）。
//

#if canImport(UIKit)
import UIKit

@MainActor
final class AppAgentWorkspaceContainerVC: UIViewController {

    /// 当前挂载的页面（nil = 未展示任何页面）。
    private(set) var currentChild: AppAgentWorkspacePageVC?
    private weak var closingSnapshot: UIView?
    enum Reveal {
        case opening
        case closing(UIView)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // 自身透明；隐藏（无 child）时不应遮挡宿主触摸。
        view.backgroundColor = .clear
        view.isHidden = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        currentChild?.view.frame = view.bounds
    }

    /// 挂进对话界面的会话容器；已挂上时直接返回 true。
    @discardableResult
    func attach(to chatViewController: AppAgentViewController?) -> Bool {
        guard let chatViewController else {
            return false
        }
        if parent !== chatViewController {
            chatViewController.installWorkspaceContainer(self)
        }
        return parent === chatViewController
    }

    /// 收起当前页面并从会话容器移除。
    func detach() {
        closingSnapshot?.removeFromSuperview()
        hidePage()
        guard parent != nil else {
            return
        }
        willMove(toParent: nil)
        view.removeFromSuperview()
        removeFromParent()
    }

    /// 展示某个页面：先移除现有 child，再加入新的。传入与当前相同的实例时，刷新尺寸并确保容器可见。
    func showPage(_ page: AppAgentWorkspacePageVC) {
        if currentChild === page {
            page.view.frame = view.bounds
            view.isHidden = false
            return
        }
        closingSnapshot?.removeFromSuperview()
        removeCurrentChild()

        addChild(page)
        page.beginAppearanceTransition(true, animated: false)
        page.view.frame = view.bounds
        page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        currentChild = page
        view.isHidden = false
        view.addSubview(page.view)
        page.didMove(toParent: self)
        page.endAppearanceTransition()
    }

    /// Capture the rendered canvas before the native slot unbinds. The button and its backdrop are siblings.
    func captureClosingSnapshot() -> UIView? {
        guard !UIAccessibility.isReduceMotionEnabled, let canvas = currentChild?.canvas,
              canvas.window != nil, let host = view.superview, !canvas.bounds.isEmpty,
              let snapshot = canvas.snapshotView(afterScreenUpdates: false) else {
            return nil
        }
        snapshot.frame = host.convert(canvas.bounds, from: canvas)
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        return snapshot
    }

    /// Clips the fixed-size canvas or its closing snapshot. The caller's transaction also moves the icon.
    func animateReveal(_ reveal: Reveal, from source: CGRect, to destination: CGRect, in root: UIView) -> (@MainActor @Sendable () -> Void)? {
        let surface: UIView
        let opening: Bool
        switch reveal {
        case .opening:
            guard let canvas = currentChild?.canvas, !canvas.bounds.isEmpty else {
                return nil
            }
            surface = canvas
            opening = true
        case .closing(let snapshot):
            guard currentChild == nil, let host = view.superview else {
                return nil
            }
            host.insertSubview(snapshot, belowSubview: view)
            closingSnapshot = snapshot
            surface = snapshot
            opening = false
        }

        let start = surface.convert(CGPoint(x: source.midX, y: source.midY), from: root)
        let end = surface.convert(CGPoint(x: destination.midX, y: destination.midY), from: root)
        let dock = opening ? source : destination
        let dockRadius = min(dock.width, dock.height) / 2
        let fullCenter = opening ? end : start
        let bounds = surface.bounds
        let dx = max(abs(fullCenter.x - bounds.minX), abs(fullCenter.x - bounds.maxX))
        let dy = max(abs(fullCenter.y - bounds.minY), abs(fullCenter.y - bounds.maxY))
        let fullRadius = hypot(dx, dy) + 1
        let startPath = Self.circle(at: start, radius: opening ? dockRadius : fullRadius)
        let endPath = Self.circle(at: end, radius: opening ? fullRadius : dockRadius)

        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = endPath
        surface.layer.mask = mask
        let animation = CABasicAnimation(keyPath: "path")
        animation.fromValue = startPath
        animation.toValue = endPath
        animation.duration = CATransaction.animationDuration()
        animation.timingFunction = CATransaction.animationTimingFunction()
        mask.add(animation, forKey: "workspaceReveal")

        return { [weak surface, weak mask] in
            guard let surface, let mask, surface.layer.mask === mask else {
                return
            }
            if !opening {
                surface.removeFromSuperview()
            }
            surface.layer.mask = nil
        }
    }

    func cancelReveal() {
        currentChild?.canvas.layer.mask = nil
        closingSnapshot?.removeFromSuperview()
        closingSnapshot = nil
    }

    private static func circle(at center: CGPoint, radius: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                 width: radius * 2, height: radius * 2), transform: nil)
    }

    /// 收起当前页面：移除 child（触发 disappear），使容器不再遮挡宿主页面。
    func hidePage(animatingToggleBackdrop: Bool = false) {
        removeCurrentChild(animatingToggleBackdrop: animatingToggleBackdrop)
    }

    private func removeCurrentChild(animatingToggleBackdrop: Bool = false) {
        guard let child = currentChild else {
            // 空容器也必须隐藏；不为关闭操作主动加载视图。
            viewIfLoaded?.isHidden = true
            return
        }
        if animatingToggleBackdrop {
            child.fadeOutToggleBackdrop(above: view)
        }
        child.canvas.layer.mask = nil
        child.deactivate()
        currentChild = nil
        child.beginAppearanceTransition(false, animated: false)
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
        child.endAppearanceTransition()
        viewIfLoaded?.isHidden = true
    }
}

#endif
