//
//  AppAgentViewController+AttachmentPanel.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

// MARK: - Attachment Panel（接线层）
//
// 加号面板的尺寸、档位、拖拽和收起判定在 AppAgentAttachmentPanelCoordinator；这里只把它摆进视图层级、
// 把格子点击接回 inputBar 的代理通路，并在展示高度变化时重排输入栏。

extension AppAgentViewController {

    /// 面板外层和输入栏同级、在输入栏之上；语音浮层和侧栏仍在它之上。
    func setupAttachmentPanel() {
        let coordinator = attachmentPanelCoordinator
        view.insertSubview(coordinator.containerView, aboveSubview: inputBar)
        inputBar.onAttachmentKeyboardPressChanged = { [weak coordinator] pressed in
            coordinator?.prepareKeyboardFade(pressed)
        }
        coordinator.panelView.sourceRowView.onSelect = { [weak self] source in
            self?.inputBar.selectAttachmentSource(source)
        }
        coordinator.panelView.onTogglePhoto = { [weak self] localIdentifier, selected in
            self?.inputBar.toggleRecentPhoto(localIdentifier: localIdentifier, selected: selected)
        }
        // 展开、收起、拖动都改变展示高度：输入栏按「最多到默认高度」的避让量逐帧跟着走，遮挡区重新上报。
        coordinator.onDisplayHeightChanged = { [weak self] in
            self?.layoutInputBar(reason: .attachmentPanel)
        }
        // 面板停在收起档已移除：输入栏回到原位；下拉到底时附件输入态还在，走和点叉同一个入口退出。
        coordinator.onCollapsed = { [weak self] in
            guard let self else {
                return
            }
            self.layoutInputBar(reason: .attachmentPanel)
            self.inputBar.hideAttachmentPanel(showKeyboard: false)
        }
    }

    func layoutAttachmentPanel() {
        let expandedFrame = AppAgentInputBarFramePolicy.preferredExpandedFrame(inputBarLayoutContext)
        let panelFrame = AppAgentChatPanelContainerLayout.containerFrame(
            bounds: view.bounds,
            inputBarFrame: expandedFrame
        ).intersection(view.bounds)
        guard !panelFrame.isEmpty else {
            return
        }
        attachmentPanelCoordinator.updateLayout(
            frame: panelFrame,
            safeAreaInsets: view.safeAreaInsets,
            scale: view.traitCollection.displayScale
        )
    }

    /// 进入 / 退出附件输入态：面板滚到默认高度或收起档，输入栏跟着展示高度走。
    func setAttachmentPanelPresented(_ presented: Bool, animated: Bool) {
        chatPanelCoordinator.setInputActive(presented || inputBar.textView.isFirstResponder)
        layoutAttachmentPanel()
        if presented {
            // 切回键盘的等待中又点了加号：面板本来就在，取消这次交接即可。
            attachmentPanelKeyboardHandoff = nil
            attachmentPanelCoordinator.present(animated: animated, startHeight: effectiveKeyboardHeight)
        } else if attachmentPanelKeyboardHandoff == nil {
            attachmentPanelCoordinator.collapse(animated: animated)
        }
    }

    /// 文字输入开始时登记交接。键盘通知可能先于或晚于编辑回调。
    func beginAttachmentPanelKeyboardHandoff() {
        attachmentPanelCoordinator.prepareKeyboardFade(true)
        let handoff = UUID()
        attachmentPanelKeyboardHandoff = handoff
        if observedKeyboardHeight > 0 {
            finishAttachmentPanelKeyboardHandoff(animation: observedKeyboardAnimation)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.attachmentPanelKeyboardHandoffTimeout) { [weak self] in
            guard let self, self.attachmentPanelKeyboardHandoff == handoff else {
                return
            }
            self.finishAttachmentPanelKeyboardHandoff(animation: nil)
        }
    }

    static let attachmentPanelKeyboardHandoffTimeout: TimeInterval = 0.6

    // MARK: 最近照片的勾选

    /// 勾选：先打上勾（读图要一会儿，不能等），读完再放进输入栏；中途取消勾选或换了会话就丢弃。
    func selectRecentPhoto(_ photoID: String) {
        guard !recentPhotoSelections.contains(where: { selection in
            selection.photoID == photoID
        }) else {
            return
        }
        guard inputBar.remainingImageAttachmentSlots > pendingRecentPhotoCount else {
            presentRecentPhotoLimitAlert()
            return
        }
        recentPhotoSelections.append((photoID, nil))
        publishRecentPhotoSelections()
        let sessionID = currentSessionId
        attachmentPicker.loadRecentPhoto(localIdentifier: photoID) { [weak self] attachment in
            guard let self else {
                return
            }
            guard let index = self.recentPhotoSelections.firstIndex(where: { selection in
                selection.photoID == photoID && selection.attachmentID == nil
            }), self.currentSessionId == sessionID, let attachment else {
                // 读失败、已取消勾选或换了会话：去掉这次勾选，附件不放进来。
                self.recentPhotoSelections.removeAll { selection in
                    selection.photoID == photoID && selection.attachmentID == nil
                }
                self.publishRecentPhotoSelections()
                return
            }
            self.recentPhotoSelections[index].attachmentID = attachment.id
            self.inputBar.addAttachments([attachment])
        }
    }

    /// 取消勾选：附件已经在输入栏里就一起移除；还在读图的那次读完会被丢弃。
    func deselectRecentPhoto(_ photoID: String) {
        guard let index = recentPhotoSelections.firstIndex(where: { selection in
            selection.photoID == photoID
        }) else {
            return
        }
        let attachmentID = recentPhotoSelections[index].attachmentID
        recentPhotoSelections.remove(at: index)
        publishRecentPhotoSelections()
        if let attachmentID {
            inputBar.removeAttachment(id: attachmentID)
        }
    }

    /// 附件变了：已读完但附件不在了（点叉、发送后清空）的勾选一并去掉，还在读图的保留。
    func syncRecentPhotoSelections() {
        let present = Set(inputBar.attachments.map(\.id))
        let before = recentPhotoSelections.count
        recentPhotoSelections.removeAll { selection in
            guard let attachmentID = selection.attachmentID else {
                return false
            }
            return !present.contains(attachmentID)
        }
        if recentPhotoSelections.count != before {
            publishRecentPhotoSelections()
        }
    }

    /// 还在读图、尚未进输入栏的照片数；算剩余张数时要先占位，免得连点超过上限。
    private var pendingRecentPhotoCount: Int {
        recentPhotoSelections.filter { selection in
            selection.attachmentID == nil
        }.count
    }

    private func publishRecentPhotoSelections() {
        attachmentPanelCoordinator.panelView.setSelectedPhotos(recentPhotoSelections.map(\.photoID))
    }

    private func presentRecentPhotoLimitAlert() {
        guard presentedViewController == nil, !isBeingDismissed else {
            return
        }
        let alert = UIAlertController(
            title: nil,
            message: "最多只能选 \(AppAgentInputBar.maximumImageAttachmentCount) 张图片。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        present(alert, animated: true)
    }

    /// 随键盘淡出；外接键盘或零时长通知使用短淡出。
    func finishAttachmentPanelKeyboardHandoff(animation: AppAgentKeyboardObserver.Animation?) {
        guard attachmentPanelKeyboardHandoff != nil else {
            return
        }
        attachmentPanelKeyboardHandoff = nil
        let fade = animation ?? .init(duration: 0.25, options: .curveEaseOut)
        attachmentPanelCoordinator.dismissAlongsideKeyboard(fade) { [weak self] in
            self?.layoutInputBar(reason: .keyboard)
        }
    }
}

#endif
