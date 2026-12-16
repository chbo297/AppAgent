//
//  AppAgentWindow.swift
//  AppAgentUI
//

#if canImport(UIKit)
import BOUIKit
import UIKit

/// UI 门面只依赖显隐与根控制器；窗口替身供无 UIApplication 的生命周期单测使用。
@MainActor
protocol AgentUIWindow: AnyObject, Sendable {
    var isHidden: Bool {
        get
        set
    }
    var rootViewController: UIViewController? {
        get
        set
    }
    var sceneIdentifier: String? { get }
    var sceneActivationState: UIScene.ActivationState { get }
    var sceneActivitySource: AnyObject? { get }
    func configureForAgentUI()
    func layoutIfNeeded()
}

/// A full-screen passthrough window. Only subviews that handle touches
/// receive interaction; taps on empty areas pass through to the window below.
///
/// BOUIKit 让根视图的空白区域穿透，窗口再过滤 UIKit 的全屏容器命中。
final class AppAgentWindow: UIWindow, AgentUIWindow {
    var sceneIdentifier: String? { windowScene?.session.persistentIdentifier }
    var sceneActivationState: UIScene.ActivationState { windowScene?.activationState ?? .unattached }
    var sceneActivitySource: AnyObject? { windowScene }

    func configureForAgentUI() {
        backgroundColor = .clear
        windowLevel = .normal + 1
        isHidden = true
    }

    /// Convenience initializer that wires up an overlay window:
    /// installs `rootViewController`, applies overlay defaults
    /// (clear background, `windowLevel = .normal + 1`) and makes the window
    /// visible without stealing key status from the host window.
    convenience init(windowScene: UIWindowScene, rootViewController: UIViewController) {
        self.init(windowScene: windowScene)
        self.rootViewController = rootViewController
        self.backgroundColor = .clear
        self.windowLevel = .normal + 1
        self.isHidden = false
    }

    override var rootViewController: UIViewController? {
        didSet {
            rootViewController?.view.bo_skipsSelfInHitTest = true
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event), hit !== self,
              let controller = rootViewController, let root = controller.viewIfLoaded else {
            return nil
        }
        // UIKit owns the backdrop and tap-to-dismiss behavior while a modal is presented.
        if controller.presentedViewController != nil {
            return hit
        }
        // UIKit may return a full-screen transition container after the root view passes.
        return hit !== root && hit.isDescendant(of: root) ? hit : nil
    }
}

/// UIKit 会改向全屏呈现的控制器查询转屏策略。AppAgent 自己的模态页面沿用窗口宿主的限制。
extension UIViewController {
    var appAgentOrientationOwner: AppAgentViewController? {
        let window = viewIfLoaded?.window ?? presentingViewController?.viewIfLoaded?.window
        return window?.rootViewController as? AppAgentViewController
    }
}

class AppAgentNavigationController: UINavigationController {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        appAgentOrientationOwner?.orientationMaskOverride ?? super.supportedInterfaceOrientations
    }

    override var shouldAutorotate: Bool {
        appAgentOrientationOwner?.autorotationOverride ?? super.shouldAutorotate
    }
}

#endif
