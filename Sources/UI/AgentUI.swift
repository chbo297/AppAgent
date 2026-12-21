#if canImport(UIKit)
import UIKit

/// In-process command channel for native host integrations. Only explicitly registered commands run.
@MainActor
public final class AgentUICommandChannel {
    public static let shared = AgentUICommandChannel()
    public nonisolated static let request = Notification.Name("AppAgent.Command.Request")
    public nonisolated static let result = Notification.Name("AppAgent.Command.Result")

    public typealias Handler = @MainActor ([String: Any]) -> [String: Any]
    private var handlers: [String: Handler] = [:]

    private init() {
        NotificationCenter.default.addObserver(forName: Self.request, object: nil, queue: nil) { notification in
            Self.receive(notification)
        }
    }

    public func register(_ command: String, handler: @escaping Handler) {
        handlers[command] = handler
    }

    private nonisolated static func receive(_ notification: Notification) {
        guard let fields = notification.userInfo, let id = fields["requestID"] as? String, !id.isEmpty else {
            return
        }
        guard Thread.isMainThread else {
            postReply(["ok": false, "code": "main_thread_required"], id: id)
            return
        }
        // A synchronous main-thread notification may contain arbitrary ObjC objects.
        // The dictionary is consumed before this observer returns.
        nonisolated(unsafe) let mainThreadFields = fields
        MainActor.assumeIsolated {
            postReply(shared.reply(to: mainThreadFields), id: id)
        }
    }

    private func reply(to fields: [AnyHashable: Any]) -> [String: Any] {
        guard (fields["version"] as? String) == "1" else {
            return ["ok": false, "code": "unsupported_version"]
        }
        guard let command = fields["command"] as? String, let args = fields["arguments"] as? [String: Any] else {
            return ["ok": false, "code": "invalid_request"]
        }
        guard let handler = handlers[command] else {
            return ["ok": false, "code": "unknown_command"]
        }
        return handler(args)
    }

    private nonisolated static func postReply(_ reply: [String: Any], id: String) {
        NotificationCenter.default.post(name: result, object: nil, userInfo: [
            "version": "1", "requestID": id, "result": reply
        ])
    }
}

public struct AgentUIError: LocalizedError {
    public let message: String
    public var errorDescription: String? {
        message
    }
}

/// 一套 AppAgent 前台界面的唯一公开入口。Agent/Session 管数据，本类型只绑定和展示。
/// 初始化后隐藏；show/hide 与 DisplayState 独立，隐藏期间切换会话或模式不会唤起 UI。
@MainActor
public final class AgentUI {
    public enum DisplayState: String, Sendable {
        case collapsed
        case expanded
    }

    public let agent: AIAgent
    public let workspace: AgentWorkspaceUI
    public var session: AISession? {
        viewController.currentSession
    }
    public var isVisible: Bool {
        !window.isHidden
    }
    public var displayState: DisplayState {
        guard isVisible && viewController.hasLaidOutInputBar else {
            return storedDisplayState
        }
        if viewController.inputBar.isCollapsed {
            return .collapsed
        }
        return .expanded
    }
    public var state: AppAgentUIState {
        viewController.uiState
    }
    public var quickActions: [AppAgentQuickAction] {
        get {
            viewController.quickActions
        }
        set {
            viewController.quickActions = newValue
        }
    }
    /// 是否在快捷操作最远端固定加入 AppAgent 设置入口，默认 true。
    /// 宿主关掉后自己决定是否在 `quickActions` 里放设置入口，需要时调用 `presentSettings()`。
    public var includesSettingsQuickAction: Bool {
        get {
            viewController.includesSettingsQuickAction
        }
        set {
            viewController.includesSettingsQuickAction = newValue
        }
    }
    /// 按住小球多久呼出快捷操作，默认 `AppAgentInputBar.defaultQuickActionsPressDuration`（0.7 秒）。
    /// 只有宿主 App 经这里配置；负数按 0 处理。
    public var quickActionsPressDuration: TimeInterval {
        get {
            viewController.inputBar.quickActionsPressDuration
        }
        set {
            let duration = max(0, newValue)
            viewController.inputBar.quickActionsPressDuration = duration
            viewController.chatPanelView.navigationBar.quickActionsPressDuration = duration
        }
    }
    /// Optional host formatting of tool batches. Does not change tool execution or stored messages.
    public var toolActivitySummaries: ToolActivitySummary.Provider? {
        didSet {
            if viewController.isViewLoaded {
                viewController.reloadFromSession(reason: .runningUpdate)
                workspace.refreshProgress()
            }
        }
    }

    public var delegate: AppAgentUIDelegate? {
        get {
            viewController.uiDelegate
        }
        set {
            viewController.uiDelegate = newValue
        }
    }
    public var navigationAccessory: AppAgentNavigationAccessory? {
        get {
            viewController.navigationAccessory
        }
        set {
            viewController.navigationAccessory = newValue
        }
    }
    public var onNavigationAccessoryTapped: (() -> Void)? {
        get {
            viewController.onNavigationAccessoryTapped
        }
        set {
            viewController.onNavigationAccessoryTapped = newValue
        }
    }

    static weak var foreground: AgentUI?
    // SDK 内部测试/诊断可访问，不作为宿主接入 API。
    weak var suggestionBubble: UIView?
    let window: any AgentUIWindow
    let viewController: AppAgentViewController
    private var storedDisplayState: DisplayState
    private var selectionRevision = UUID()
    private var pendingShowRevision: UUID?
    private var lifecycleObservation: AgentUINotificationObservation?

    public static func start(
        in scene: UIWindowScene,
        displayState: DisplayState = .expanded
    ) async throws -> AgentUI {
        try await start(in: scene, agent: AIAgent.default, displayState: displayState)
    }

    static func start(
        in scene: UIWindowScene,
        agent resolved: AIAgent,
        displayState: DisplayState = .expanded
    ) async throws -> AgentUI {
        let session = try await resolved.prepareInitialSession()
        let ui = AgentUI(agent: resolved, session: session, window: AppAgentWindow(windowScene: scene), displayState: displayState)
        await ui.workspace.installTools(for: resolved)
        return ui
    }

    init(agent: AIAgent, session: AISession, window: any AgentUIWindow, displayState: DisplayState = .expanded) {
        self.agent = agent
        self.window = window
        self.storedDisplayState = displayState
        let controller = AppAgentViewController()
        self.viewController = controller
        self.workspace = AgentWorkspaceUI(chatViewController: controller)
        controller.isManagedByAgentUI = true
        controller.uiOwner = self
        controller.observeSceneActivity(of: window)
        controller.startsInputBarCollapsed = displayState == .collapsed
        controller.agent = agent
        window.configureForAgentUI()
        window.rootViewController = controller
        controller.switchSession(to: session.id)
        controller.onSessionSelected = { [weak self] _ in
            self?.selectionRevision = UUID()
            self?.pendingShowRevision = nil
        }
        AppAgentRunLog.shared.install()
        lifecycleObservation = AgentUINotificationObservation(
            NotificationCenter.default.addObserver(
                forName: AISessionManager.sessionsDidChangeNotification, object: agent.sessionManager, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.recoverSessionIfNeeded()
                }
            }
        )
    }

    public func setSession(_ session: AISession) throws {
        guard agent.sessionManager.isActive(session), session.delegationDepth == 0 else {
            throw AgentUIError(message: "the session must be an active session owned by this AgentUI's agent")
        }
        viewController.switchSession(to: session.id)
    }

    /// 用户选中宿主提供的建议后填入当前输入栏，发送仍由用户确认。
    /// 必须传入展示建议时的会话，避免等待选择期间切换会话或丢失草稿。
    public func prepareDraft(_ text: String, for session: AISession) throws {
        guard Self.foreground === self, isVisible, self.session === session,
              agent.sessionManager.isActive(session) else {
            throw AgentUIError(message: "当前会话已切换或关闭，请重新选择")
        }
        guard !session.isRunning, session.uiState.pendingDecision == nil else {
            throw AgentUIError(message: "请先完成当前任务，再试一次")
        }
        let bar = viewController.inputBar

        // 刚选中的照片可能还在读取，不能等附件列表有值才保护已有输入。
        guard bar.text.isEmpty, bar.textView.markedTextRange == nil, bar.attachments.isEmpty,
              viewController.recentPhotoSelections.isEmpty, !bar.isShowingAttachmentPanel,
              viewController.voiceInputOrientation == nil else {
            throw AgentUIError(message: "已保留当前输入，请先处理草稿或附件")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentUIError(message: "草稿内容不能为空")
        }
        bar.setInputSource(.keyboard, animated: false)
        bar.text = text
        setDisplayState(.expanded)
    }

    /// 仅用于用户明确点选的发送操作。复用输入栏对会话、已有草稿和附件的检查，以及常规发送流程。
    public func sendUserRequest(_ text: String, for session: AISession) throws {
        try prepareDraft(text, for: session)
        guard self.session === session, Self.foreground === self, isVisible else {
            throw AgentUIError(message: "会话已切换，未发送")
        }
        viewController.dispatchOutgoingMessage(text: text)
    }

    /// 将当前输入栏、小球和面板的可见遮挡转换到宿主网页视口坐标。
    public func workspaceOverlays(in view: UIView) -> [[String: Any]] {
        workspaceOverlays(in: view, using: state)
    }

    /// 将宿主已收到的遮挡快照转到网页视口，沿用同一个窗口坐标系。
    public func workspaceOverlays(in view: UIView, using snapshot: AppAgentUIState) -> [[String: Any]] {
        snapshot.workspaceOverlays(in: view, from: viewController.viewIfLoaded?.window)
    }

    /// 切换当前会话的查看目标；原对话档位由会话继续持有。
    /// 全屏浏览时只将输入栏收成小球，工作区继续显示。
    public func switchView(
        to target: AppAgentViewTarget,
        for session: AISession,
        fullscreen: Bool = false,
        animated: Bool = true
    ) throws {
        guard Self.foreground === self, let binding = SessionUIOperationBinding.capture(session), binding.isCurrent,
              viewController.isApplicationActive, !Task.isCancelled else {
            throw AppAgentViewSwitchError.notForeground
        }
        if target == .workspace {
            try workspace.showForBrowsing(binding, fullscreen: fullscreen)
            guard binding.isCurrent, !Task.isCancelled else {
                throw AppAgentViewSwitchError.notForeground
            }
            if fullscreen {
                setDisplayState(.collapsed, animated: animated)
            } else {
                viewController.inputBar.endEditing(true)
                guard binding.isCurrent, !Task.isCancelled else {
                    throw AppAgentViewSwitchError.notForeground
                }
                workspace.prepareProgressForBrowsing()
                viewController.setWorkspaceFocus(.peek, animated: animated)
            }
        } else {
            setDisplayState(.expanded, animated: animated)
        }
    }

    /// 切换输入栏与对话面板的展示，已打开的 Workspace 保持显示。
    public func setDisplayState(_ mode: DisplayState, animated: Bool = true) {
        if isVisible, mode == .collapsed {
            workspace.prepareProgressForBrowsing()
        }
        storedDisplayState = mode
        guard isVisible else {
            viewController.notifyUIStateChangeIfNeeded(reason: .visibility)
            return
        }
        applyDisplayState(mode, animated: animated)
        viewController.updateDecisionCardEligibility()
    }

    private func applyDisplayState(_ mode: DisplayState, animated: Bool) {
        viewController.setInputBarCollapsed(mode == .collapsed, animated: animated)
        viewController.notifyUIStateChangeIfNeeded(reason: .visibility)
    }

    public func show() {
        guard let session, agent.sessionManager.isActive(session) else {
            recoverSessionIfNeeded(showWhenReady: true)
            return
        }
        if Self.foreground !== self {
            Self.foreground?.hide()
            Self.foreground = self
        }
        _ = agent.recordSelectedSession(session)
        guard !isVisible else {
            return
        }
        applyDisplayState(storedDisplayState, animated: false)
        window.isHidden = false
        viewController.invalidateInterfaceOrientations()
        window.layoutIfNeeded()
        viewController.view.layoutIfNeeded()
        viewController.applySessionChatPanel(session.chatPanel, animated: false)
        AgentWorkspaceUI.active = workspace
        viewController.activateUIBinding()
        viewController.refreshChatIfNeeded()
        delegate?.appAgentChatPanelWillShow()
        viewController.notifyUIStateChangeIfNeeded(reason: .visibility)
    }

    public func hide() {
        dismissSuggestion()
        selectionRevision = UUID()
        pendingShowRevision = nil
        guard isVisible else {
            return
        }
        storedDisplayState = displayState
        window.isHidden = true
        if viewController.voiceInputOrientation != nil {
            viewController.voiceInputCoordinator.dismissPanel()
        }
        if Self.foreground === self {
            Self.foreground = nil
        }
        if AgentWorkspaceUI.active === workspace {
            AgentWorkspaceUI.active = nil
        }
        viewController.deactivateUIBinding()
        viewController.inputBar.textView.resignFirstResponder()
        viewController.cancelQuickActionsPress()
        workspace.chatViewControllerDidHidePanel(viewController)
        delegate?.appAgentChatPanelDidHide()
        viewController.notifyUIStateChangeIfNeeded(reason: .visibility)
    }

    /// 宿主页面的方向策略变化后，请 UIKit 重新查询当前窗口。
    public func invalidateHostInterfaceOrientations() {
        viewController.invalidateInterfaceOrientations()
    }

    public func invalidateHostReservedBottomHeight() {
        viewController.invalidateHostReservedBottomHeight()
    }

    /// 供宿主独立打开模型配置。保存和清除均回传配置，清除时返回空配置。
    public static func settingsNavigationController(
        onSave: @escaping (AppAgentEndpointSettings) -> Void
    ) -> UINavigationController {
        settingsNavigationController(agent: .default, onSave: onSave)
    }

    public static func settingsNavigationController(
        agent: AIAgent, onSave: @escaping (AppAgentEndpointSettings) -> Void
    ) -> UINavigationController {
        let models = AppAgentSettingsViewController()
        models.useModelProbes(of: agent)
        models.appliesChangesImmediately = true
        models.onSave = onSave
        return AppAgentNavigationController(rootViewController: models)
    }

    /// 在 AppAgent 自己的窗口里打开模型配置。UI 隐藏时先显示，会话还在准备时不打开。
    public func presentSettings() {
        if !isVisible {
            show()
        }
        guard isVisible else {
            return
        }
        viewController.presentSettings()
    }

    deinit {
        let resources = AgentUIRetiredResources(window: window, controller: viewController, workspace: workspace)
        Task { @MainActor in
            resources.dispose()
        }
    }

    private func recoverSessionIfNeeded(showWhenReady: Bool = false) {
        if let session, agent.sessionManager.isActive(session) {
            return
        }
        if showWhenReady {
            pendingShowRevision = selectionRevision
        }
        Task { @MainActor [weak self, agent] in
            do {
                let next = try await agent.prepareInitialSession()
                guard let self else {
                    return
                }
                let shouldShow = self.pendingShowRevision == self.selectionRevision
                if self.session.map({ session in
                    agent.sessionManager.isActive(session)
                }) != true {
                    try self.setSession(next)
                }
                if shouldShow {
                    self.pendingShowRevision = nil
                    self.show()
                }
            } catch {
                Logger.error("AgentUI", "session preparation failed: \(error.localizedDescription)")
            }
        }
    }
}

private final class AgentUIRetiredResources: @unchecked Sendable {
    private let window: any AgentUIWindow
    private let controller: AppAgentViewController
    private let workspace: AgentWorkspaceUI

    init(window: any AgentUIWindow, controller: AppAgentViewController, workspace: AgentWorkspaceUI) {
        self.window = window
        self.controller = controller
        self.workspace = workspace
    }

    @MainActor func dispose() {
        window.isHidden = true
        controller.deactivateUIBinding()
        controller.releaseSessionUIBinding(controller.currentSession)
        workspace.tearDown()
        window.rootViewController = nil
    }
}

private final class AgentUINotificationObservation: @unchecked Sendable {
    private let token: NSObjectProtocol
    init(_ token: NSObjectProtocol) {
        self.token = token
    }
    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
#endif
