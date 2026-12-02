#if canImport(UIKit)
import UIKit

public struct AgentUIError: LocalizedError {
    public let message: String
    public var errorDescription: String? {
        message
    }
}

/// 一套 AppAgent 前台界面的唯一公开入口。Agent/Session 管数据，本类型只绑定和展示。
/// 初始化后隐藏；show/hide 与 ShowMode 独立，隐藏期间切换会话或模式不会唤起 UI。
@MainActor
public final class AgentUI {
    public enum ShowMode: Sendable {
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
    public var showMode: ShowMode {
        isVisible && viewController.hasLaidOutInputBar
            ? (viewController.inputBar.isCollapsed ? .collapsed : .expanded) : storedShowMode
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
            viewController.inputBar.quickActionsPressDuration = max(0, newValue)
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
    let window: any AgentUIWindow
    let viewController: AppAgentViewController
    private var storedShowMode: ShowMode
    private var selectionRevision = UUID()
    private var pendingShowRevision: UUID?
    private var lifecycleObservation: AgentUINotificationObservation?

    public static func start(
        in scene: UIWindowScene,
        showMode: ShowMode = .expanded
    ) async throws -> AgentUI {
        try await start(in: scene, agent: AIAgent.default, showMode: showMode)
    }

    static func start(
        in scene: UIWindowScene,
        agent resolved: AIAgent,
        showMode: ShowMode = .expanded
    ) async throws -> AgentUI {
        let session = try await resolved.prepareInitialSession()
        let ui = AgentUI(agent: resolved, session: session, window: AppAgentWindow(windowScene: scene), showMode: showMode)
        await ui.workspace.installTools(for: resolved)
        return ui
    }

    init(agent: AIAgent, session: AISession, window: any AgentUIWindow, showMode: ShowMode = .expanded) {
        self.agent = agent
        self.window = window
        self.storedShowMode = showMode
        let controller = AppAgentViewController()
        self.viewController = controller
        self.workspace = AgentWorkspaceUI(chatViewController: controller)
        controller.isManagedByAgentUI = true
        controller.uiOwner = self
        controller.startsInputBarCollapsed = showMode == .collapsed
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

    /// 将当前输入栏、小球和面板的可见遮挡转换到宿主网页视口坐标。
    public func workspaceOverlays(in view: UIView) -> [[String: Any]] {
        state.workspaceOverlays(in: view, from: viewController.viewIfLoaded?.window)
    }

    /// 切换当前会话的查看目标；原对话档位由会话继续持有。
    public func switchView(to target: AppAgentViewTarget, for session: AISession, animated: Bool = true) throws {
        guard Self.foreground === self, self.session === session else {
            throw AppAgentViewSwitchError.notForeground
        }
        if target == .workspace {
            try workspace.showForBrowsing(session)
        }
        let mode: ShowMode = target == .workspace ? .collapsed : .expanded
        if target == .workspace, showMode == .expanded {
            viewController.chatPanelView.listView.rememberWorkspaceReadingPosition()
            viewController.inputBar.endEditing(true)
        }
        if showMode != mode {
            setShowMode(mode, animated: animated)
        }
    }

    public func setShowMode(_ mode: ShowMode, animated: Bool = true) {
        storedShowMode = mode
        guard isVisible else {
            viewController.notifyUIStateChangeIfNeeded(reason: .visibility)
            return
        }
        viewController.setInputBarCollapsed(mode == .collapsed, animated: animated)
        viewController.updateDecisionPresentationEligibility()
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
        viewController.setInputBarCollapsed(storedShowMode == .collapsed, animated: false)
        window.isHidden = false
        window.layoutIfNeeded()
        viewController.view.layoutIfNeeded()
        viewController.applySessionChatPanel(session.chatPanel, animated: false)
        AgentWorkspaceUI.active = workspace
        viewController.activateUIBinding()
        viewController.prepareChatForPresentation()
        delegate?.appAgentChatPanelWillShow()
        viewController.notifyUIStateChangeIfNeeded(reason: .visibility)
    }

    public func hide() {
        selectionRevision = UUID()
        pendingShowRevision = nil
        guard isVisible else {
            return
        }
        storedShowMode = showMode
        window.isHidden = true
        if Self.foreground === self {
            Self.foreground = nil
        }
        if AgentWorkspaceUI.active === workspace {
            AgentWorkspaceUI.active = nil
        }
        viewController.deactivateUIBinding()
        viewController.inputBar.textView.resignFirstResponder()
        viewController.inputBar.cancelQuickActionsPress()
        viewController.dismissQuickActions()
        workspace.chatViewControllerDidHidePanel(viewController)
        delegate?.appAgentChatPanelDidHide()
        viewController.notifyUIStateChangeIfNeeded(reason: .visibility)
    }

    public func invalidateHostReservedBottomHeight() {
        viewController.invalidateHostReservedBottomHeight()
    }

    /// 在 AppAgent 自己的窗口里打开 AppAgent 设置页；UI 隐藏时先显示，会话还在准备时不打开。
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
