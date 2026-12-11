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
    func configureForAgentUI()
    func layoutIfNeeded()
}

/// A full-screen passthrough window. Only subviews that handle touches
/// receive interaction; taps on empty areas pass through to the window below.
///
/// 穿透由 BOUIKit 的 `bo_skipsSelfInHitTest` 实现：window 与 rootViewController.view
/// 命中自己时都返回 nil，触摸落到下层窗口；命中任意子视图时照常响应。
final class AppAgentWindow: UIWindow, AgentUIWindow {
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
            // window 自身与根视图都不接触摸，只让业务子视图响应。
            bo_skipsSelfInHitTest = true
            rootViewController?.view.bo_skipsSelfInHitTest = true
        }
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
