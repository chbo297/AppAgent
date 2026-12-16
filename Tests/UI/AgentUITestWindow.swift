#if canImport(UIKit)
import UIKit
@testable import AppAgent

/// Shared headless window fixture. Never creates UIWindow/NSWindow or attaches a view to a real window.
/// Visibility and foreground ownership come from AgentUI, not fabricated AppAgentUIState callbacks.
@MainActor
final class AgentUITestWindow: AgentUIWindow {
    var isHidden = true
    let sceneIdentifier: String? = UUID().uuidString
    var sceneActivationState: UIScene.ActivationState = .foregroundActive {
        didSet {
            let name = sceneActivationState == .foregroundActive
                ? UIScene.didActivateNotification : UIScene.willDeactivateNotification
            NotificationCenter.default.post(name: name, object: sceneActivitySource)
        }
    }
    let sceneActivitySource: AnyObject? = NSObject()
    var rootViewController: UIViewController? {
        didSet {
            rootViewController?.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            rootViewController?.view.bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        }
    }

    func configureForAgentUI() {
        isHidden = true
    }

    func layoutIfNeeded() {
        rootViewController?.view.setNeedsLayout()
        rootViewController?.view.layoutIfNeeded()
    }
}
#endif
