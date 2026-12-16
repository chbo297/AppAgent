#if canImport(UIKit)
import UIKit

/// 长按由 UIKit 识别，触摸开始和结束时通知按钮更新按压反馈。
final class AppAgentQuickActionsPressGestureRecognizer: UILongPressGestureRecognizer {
    var onPressChanged: ((Bool) -> Void)?
    private(set) var touchBeganTimestamp: TimeInterval?

    convenience init(target: Any, action: Selector, duration: TimeInterval) {
        self.init(target: target, action: action)
        minimumPressDuration = duration
        numberOfTouchesRequired = 1
        allowableMovement = 10
        delaysTouchesBegan = false
        cancelsTouchesInView = true
    }

    func event(in host: UIView?) -> AppAgentInputBarQuickActionsGestureEvent? {
        let phase: AppAgentInputBarQuickActionsGestureEvent.Phase
        switch state {
        case .began:
            phase = .began
        case .changed:
            phase = .moved
        case .ended:
            phase = .ended
        case .cancelled, .failed:
            phase = .cancelled
        default:
            return nil
        }
        return AppAgentInputBarQuickActionsGestureEvent(phase: phase, locationInHost: location(in: host))
    }

    func cancelPress() {
        isEnabled = false
        isEnabled = true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touchBeganTimestamp == nil, let touch = touches.first {
            touchBeganTimestamp = touch.timestamp
            onPressChanged?(true)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        // UIKit 在 super 内分发 ended：先恢复按压反馈，入口回调拿到的是已结束的按钮状态。
        onPressChanged?(false)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        onPressChanged?(false)
        super.touchesCancelled(touches, with: event)
    }

    override func reset() {
        super.reset()
        touchBeganTimestamp = nil
        onPressChanged?(false)
    }
}
#endif
