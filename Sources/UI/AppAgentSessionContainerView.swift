//
//  AppAgentSessionContainerView.swift
//  AppAgentUI
//

#if canImport(UIKit)
import BOUIKit
import UIKit

/// 会话内容的容器：铺满对话界面，放在输入栏之下，里面从下到上是工作区容器和对话面板容器。
///
/// 对话面板和工作区都属于当前会话，但各自显隐：面板有自己的三档，输入栏收成小球时只有面板淡出
/// （`AppAgentChatPanelContainerView`）；工作区按会话数据显示或隐藏，不随小球收起，用户点它的收起按钮才收。
/// 容器自身不改透明度，空白处命中穿透到宿主。
final class AppAgentSessionContainerView: UIView {
    private weak var workspaceView: UIView?
    private weak var chatPanelView: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    /// 放入对话面板容器，位于工作区之上。
    func installChatPanel(_ view: UIView) {
        chatPanelView = view
        if view.superview !== self {
            addSubview(view)
        }
    }

    /// 放入工作区容器的视图，位于对话面板之下，铺满本容器。
    func installWorkspace(_ view: UIView) {
        workspaceView = view
        view.frame = bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if let chatPanelView, chatPanelView.superview === self {
            insertSubview(view, belowSubview: chatPanelView)
        } else {
            insertSubview(view, at: 0)
        }
    }

    private func setup() {
        backgroundColor = .clear
        clipsToBounds = false
        isAccessibilityElement = false
        // 命中落在容器自身（透出宿主内容的空白区域）时穿透到下层，命中子视图时照常响应。
        bo_skipsSelfInHitTest = true
    }
}

#endif
