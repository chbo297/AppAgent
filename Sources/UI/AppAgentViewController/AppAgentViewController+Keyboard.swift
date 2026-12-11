//
//  AppAgentViewController+Keyboard.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

// MARK: - Keyboard

extension AppAgentViewController {
    func setupKeyboardObservers() {
        chatPanelView.decisionCard.onCustomInputFocusChange = { [weak self] in
            self?.layoutInputBar(reason: .keyboard)
        }

        let observer = AppAgentKeyboardObserver(referenceView: view)
        observer.onChange = { [weak self] height, animation in
            self?.handleKeyboardHeightChange(height: height, animation: animation)
        }
        observer.onDidShow = { [weak self] in
            self?.finishAttachmentPanelKeyboardHandoff()
        }
        keyboardObserver = observer
    }

    func handleKeyboardHeightChange(
        height: CGFloat,
        animation: AppAgentKeyboardObserver.Animation
    ) {
        let oldEffectiveKeyboardHeight = inputBarBottomAvoidanceHeight
        observedKeyboardHeight = height
        let newEffectiveKeyboardHeight = inputBarBottomAvoidanceHeight

        // 宿主自己的输入框弹出键盘时，有效避让高度保持为零。
        guard abs(oldEffectiveKeyboardHeight - newEffectiveKeyboardHeight) > 0.5 else {
            return
        }

        // 输入栏、面板三个档位和宿主遮挡通知共用系统键盘的时长与曲线。
        ambientKeyboardAnimation = AppAgentUIAnimation(
            duration: animation.duration,
            options: animation.options
        )
        defer { ambientKeyboardAnimation = nil }
        animation.run {
            self.layoutInputBar(reason: .keyboard)
        }
    }
}

#endif
