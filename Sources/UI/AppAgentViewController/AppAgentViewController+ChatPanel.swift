//
//  AppAgentViewController+ChatPanel.swift
//  AppAgentUI
//

#if canImport(UIKit)
import UIKit

// MARK: - Chat Panel（接线层）
//
// BODragScroll 的尺寸、档位和滚动交接在 AppAgentChatPanelCoordinator；
// 这里只把 ViewController 环境、键盘避让和消息通路接到 coordinator。

extension AppAgentViewController {

    /// 初始化会话容器和对话流面板：会话容器铺满、插在 inputBar 之下，面板在它里面，默认半屏档。
    func setupChatPanel() {
        sessionContainer.frame = view.bounds
        sessionContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(sessionContainer, belowSubview: inputBar)
        chatPanelContainer.translatesAutoresizingMaskIntoConstraints = true
        chatPanelContainer.installContentView(chatPanelCoordinator.dragScrollView)
        sessionContainer.installChatPanel(chatPanelContainer)

        chatPanelView.onSessionListRequested = { [weak self] in
            self?.toggleSessionSidebar()
        }
        chatPanelCoordinator.onDisplayHeightChanged = { [weak self] in
            self?.cancelChatPanelQuickActionsIfAnchorMoved()
            self?.workspace?.followChatPanelToggle()
        }
        chatPanelCoordinator.onMovementEnded = { [weak self] reason in
            if let reason {
                // 自动展开也补齐折叠态跳过的阶段通知，并保留本轮回复高度。
                self?.refreshChatIfNeeded(reason: reason)
                self?.chatPanelView.listView.restoreWorkspaceReadingPosition()
            }
            self?.notifyUIStateChangeIfNeeded(reason: .chatPanelHeightPan)
        }
        chatPanelView.onCollapseRequested = { [weak self] in
            guard let self else {
                return
            }
            self.makeQuickActionsHapticGenerator().impactOccurred()
            self.setChatPanelDetent(.peek, animated: true)
        }
        chatPanelView.navigationBar.onCollapseButtonPress = { [weak self] gesture in
            guard let self, let event = gesture.event(in: self.view) else {
                return
            }
            self.handleQuickActionsGesture(event, source: .chatPanel)
        }
        chatPanelView.onNewSessionRequested = { [weak self] in
            self?.startNewSession()
        }
        chatPanelView.onSessionSettingsRequested = { [weak self] in
            self?.presentSessionSettings()
        }
        chatPanelView.navigationBar.onAccessoryTapped = { [weak self] in
            self?.onNavigationAccessoryTapped?()
        }
        chatPanelView.navigationBar.onWorkspaceTapped = { [weak self] in
            guard let self, let action = self.onWorkspaceTapped else {
                return
            }
            self.makeQuickActionsHapticGenerator().impactOccurred()
            action()
        }
        chatPanelCoordinator.onDetentSettled = { [weak self] detent in
            self?.chatPanelDidSettle(at: detent)
        }
        chatPanelView.listView.chatActionAvailable = { [weak self] action in
            guard let session = self?.currentSession else {
                return false
            }
            return action.isAvailable(in: session)
        }
        chatPanelView.listView.onFailureAction = { [weak self] message in
            self?.performFailureAction(in: message)
        }
        chatPanelView.listView.onChatAction = { [weak self] message in
            self?.performChatAction(in: message)
        }
        chatPanelView.listView.onOpenReminder = { [weak self] id in
            self?.uiDelegate?.appAgentOpenReminder(id)
        }
        chatPanelView.listView.workspaceButtonState = { [weak self] message in
            self?.workspace?.buttonState(for: message) ?? (false, false)
        }
        chatPanelView.listView.onBrowseWorkspace = { [weak self] message in
            self?.workspace?.selectWorkspaceAnswer(for: message)
        }
        // 过程区展开态由 ViewController 持有：列表每轮结束都会整体重建，
        // 只有把「用户点开了哪一轮」记在这边才不会被重建擦掉。
        chatPanelView.listView.onActivityToggled = { [weak self] message in
            self?.handleActivityToggled(message)
        }
    }

    private func performFailureAction(in message: ChatMessage) {
        guard let action = message.failure?.action, presentedViewController == nil,
              chatMessages.contains(where: {
                  $0.id == message.id
              }) else {
            return
        }
        switch action {
        case .configure:
            if uiDelegate?.appAgentRequestModelSetup() != true {
                presentSettings()
            }
        case .edit, .switchModel:
            presentSettings()
        case .retry:
            guard let session = currentSession, !session.isRunning, !session.isHistoryReadOnly,
                  let turnID = message.turnID, session.currentTurnID == turnID,
                  chatMessages.last?.id == message.id,
                  let question = chatMessages.last(where: {
                      $0.turnID == turnID && $0.role == .user
                  })
            else {
                return
            }
            sendMessage(text: question.text, attachments: question.attachments, preservingDraft: true)
        }
    }

    private func performChatAction(in message: ChatMessage) {
        guard chatActionTask == nil, let session = currentSession, let turnID = message.turnID,
              let action = message.chatAction, let saved = session.turnRecord(turnID: turnID)?.chatAction,
              saved.toolName == action.toolName, saved.arguments == action.arguments else {
            return
        }
        chatActionTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else {
                return
            }
            async let tapInterval: Void? = try? Task.sleep(nanoseconds: 350_000_000)
            let error = await LLMExecutor.performChatAction(action, session: session)
            _ = await tapInterval
            guard !Task.isCancelled, let self, self.currentSession === session else {
                return
            }
            self.chatActionTask = nil
            if let error {
                let alert = UIAlertController(title: action.content.title, message: error,
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "好", style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    /// 保留会话绑定和现有行。只有展示数据或过程区设置变化才重新组装。
    func refreshChatIfNeeded(reason: AppAgentChatReloadReason = .browsing) {
        guard isViewLoaded, let session = currentSession,
              lastChatContent != ChatContentVersion(session) else {
            return
        }
        // 发送消息会先插入乐观占位再自动展开；此时 Core 可能尚未建立本轮记录。
        // 不能用上一轮快照覆盖刚插入的提问与占位。
        if let latest = chatMessages.last,
           latest.role == .assistant, latest.status == .streaming, latest.turnID == nil {
            guard let start = latest.activity?.startedAt,
                  let record = session.turnRecord(turnID: session.currentTurnID),
                  record.startedAt >= start else { return }
        }
        reloadFromSession(reason: reason)
    }

    /// 新建一个会话并切换过去；未绑定 agent 时无操作。
    func startNewSession() {
        guard let agent else { return }
        Task { @MainActor [weak self] in
            let session = await agent.createSession(title: "对话")
            guard let self, self.agent === agent else { return }
            self.switchSession(to: session.id)
        }
    }

    /// 将当前 viewport、安全区和 inputBar 展开宽度交给 coordinator 更新固定面板几何。
    func layoutChatPanel() {
        let inputBarExpandedFrame = AppAgentInputBarFramePolicy.preferredExpandedFrame(inputBarLayoutContext)
        applyChatPanelContainerLayout(
            inputBarFrame: inputBar.frame,
            inputBarExpandedFrame: inputBarExpandedFrame,
            animation: .immediate
        )
    }

    /// 三个档位共享输入栏底边，收成小球的过渡仍使用展开位置作为面板锚点。
    func applyChatPanelContainerLayout(
        inputBarFrame: CGRect,
        inputBarExpandedFrame: CGRect,
        animation: AppAgentInputBarFrameAnimation
    ) {
        // 默认贴底时，画布覆盖输入栏下面的安全区，最小档仍按输入栏自身高度裁切。
        let anchor = inputBarFrame.width > AppAgentInputBarMetrics.collapsedMinWidth
            ? inputBarFrame : inputBarExpandedFrame
        let safeBottom = view.bounds.maxY - view.safeAreaInsets.bottom
        let restsAtBottom = inputBarBottomAvoidanceHeight == 0 && abs(anchor.maxY - safeBottom) < 0.5
        let bottomInset = restsAtBottom ? max(0, view.bounds.maxY - anchor.maxY) : 0
        let handleHeight = AppAgentChatPanelGeometry.dragHandleAreaHeight
        let canvasHeight = view.bounds.height + max(0, handleHeight - view.safeAreaInsets.top)
        let canvas = CGRect(
            x: view.bounds.minX,
            y: anchor.maxY + bottomInset - canvasHeight,
            width: view.bounds.width,
            height: canvasHeight
        )
        var canvasInsets = view.safeAreaInsets
        canvasInsets.top = view.bounds.minY + view.safeAreaInsets.top - canvas.minY
        canvasInsets.bottom = bottomInset
        chatPanelCoordinator.updateLayout(
            bounds: canvas,
            safeAreaInsets: canvasInsets,
            expandedInputBarWidth: inputBarExpandedFrame.width,
            inputBarHeight: anchor.height
        )
        let layout = AppAgentChatPanelContainerLayout(
            bounds: canvas,
            inputBarFrame: inputBarFrame,
            inputBarExpandedFrame: inputBarExpandedFrame
        )
        // 横向完全收起后重新展开；用实际显隐边界，不能把每帧 resize 当成重新进入。
        let revealingChat = chatPanelContainer.alpha <= 0.01 && chatPanelContainer.isVisuallyHidden
            && layout.panelAlpha > 0.01
        if revealingChat {
            refreshChatIfNeeded()
        }
        // 收球时面板跟随输入栏淡出，工作区由绑定状态驱动。
        chatPanelContainer.apply(layout, animation: animation)
        workspace?.followChatPanelToggle()
        if revealingChat {
            chatPanelView.listView.restoreWorkspaceReadingPosition()
        }

        // 决策卡片要停在 inputBar 上方：面板 viewport 会一直延伸到 inputBar 底下那一段。
        let panelBottomInView = chatPanelContainer.frame.maxY
        chatPanelView.decisionCardBottomInset = max(0, panelBottomInView - inputBar.frame.minY + 8)
    }

    /// 工作区容器挂进会话容器，位于对话面板之下。由 `AgentWorkspaceUI` 在要显示工作区时调用。
    func installWorkspaceContainer(_ container: UIViewController) {
        loadViewIfNeeded()
        addChild(container)
        sessionContainer.installWorkspace(container.view)
        container.didMove(toParent: self)
    }

    /// 工作区浏览和返回对话共享会话的原档位，程序化收起只改变当前展示。
    func setWorkspaceFocus(_ focus: WorkspaceFocus?, animated: Bool) {
        guard workspaceFocus != focus else {
            return
        }
        if workspaceFocus == nil {
            chatPanelView.listView.rememberWorkspaceReadingPosition()
        }
        workspaceFocus = focus

        // 全屏时面板跟随输入栏退场。挂载成功后由收球布局统一通知，避免重复渲染插槽。
        if focus == .fullscreen {
            return
        }
        applySessionChatPanel(currentSession?.chatPanel ?? .half, animated: animated)
        notifyUIStateChangeIfNeeded(reason: .workspace)
        updateDecisionCardEligibility()
    }

    /// 普通浏览工作区时暂用最小档，其余情况按会话保存的档位摆面板。
    func applySessionChatPanel(_ panel: SessionChatPanel, animated: Bool) {
        let detent: AppAgentChatPanelDetent
        switch (workspaceFocus == .peek, panel) {
        case (true, _), (_, .collapsed):
            detent = .peek
        case (_, .half):
            detent = .half
        case (_, .full):
            detent = .full
        }
        guard chatPanelCoordinator.currentDetent != detent else {
            return
        }
        setChatPanelDetent(detent, animated: animated && isViewLoaded && !inputBar.isCollapsed)
    }

    /// 用户把面板拖停在某一档（或新消息自动展开）后写回当前会话。
    func chatPanelDidSettle(at detent: AppAgentChatPanelDetent) {
        guard !inputBar.isCollapsed, workspaceFocus != .fullscreen else {
            return
        }
        let wasYielding = isChatPanelYieldingToWorkspace
        guard !wasYielding || detent != .peek else {
            return
        }
        workspaceFocus = nil
        let panel: SessionChatPanel
        switch detent {
        case .peek:
            panel = .collapsed
        case .half:
            panel = .half
        case .full:
            panel = .full
        }
        currentSession?.setChatPanel(panel)
        if wasYielding {
            notifyUIStateChangeIfNeeded(reason: .workspace)
            updateDecisionCardEligibility()
        }
    }

    /// 业务主动切换档位，实际动画和中途打断由 BODragScroll 管理。
    func setChatPanelDetent(_ detent: AppAgentChatPanelDetent, animated: Bool, source: String = #function) {
        chatPanelCoordinator.move(to: detent, animated: animated, source: "VC.\(source)")
    }

    /// 将消息列表滚到最新一条；真实 session、mock、键盘和 inputBar 共用这一条路径。
    func scrollToBottom(animated: Bool, source: String = #function) {
        chatPanelView.listView.scrollToBottom(animated: animated, source: "VC.\(source)")
    }

    /// mock 与真实 session 共用：新消息出现时若面板收在 peek，直接发起一次 half 移动。
    func revealChatPanelForNewMessagesIfNeeded() {
        guard chatPanelCoordinator.isAtPeekDetent else { return }
        chatPanelCoordinator.move(to: .half, animated: true, preservingReplyHeight: true)
    }

    // MARK: - 消息通路

    /// 发送分发：UI 调试模式走模拟回路，否则走真实 session；两者使用同一个 ChatPanel 列表。
    /// 输入栏里待发送的图片 / 文件随这一条一起发出（打字发送与语音转文字都走这里）。
    func dispatchOutgoingMessage(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = inputBar.attachments
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            return
        }
        setWorkspaceFocus(nil, animated: false)
        if usesFixedDebugReply {
            sendFixedDebugReply(to: trimmed, attachments: attachments)
        } else {
            sendMessage(text: trimmed, attachments: attachments)
        }
    }

    /// 发送后收尾：清空草稿与附件并收起键盘（两条发送通路共用，别各写一份）。
    func finishInputBarAfterSend() {
        inputBar.clearText()
        inputBar.removeAllAttachments()
        inputBar.hideAttachmentPanel(showKeyboard: false)
        inputBar.textView.resignFirstResponder()
    }

    private func sendFixedDebugReply(to text: String, attachments: [AIAgentMessage.Attachment]) {
        finishInputBarAfterSend()

        let userMessage = ChatMessage(role: .user, text: text, attachments: attachments)
        chatMessages.append(userMessage)
        chatPanelView.listView.append(userMessage, followLatest: false)

        let replyMessage = ChatMessage(role: .assistant, text: "收到了")
        chatMessages.append(replyMessage)
        chatPanelView.listView.append(replyMessage, followLatest: false)

        // 面板收着时来了新消息，自动弹到半屏，让用户看到回复。
        revealChatPanelForNewMessagesIfNeeded()
        scrollToBottom(animated: true)
    }
}

#endif
