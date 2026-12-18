//
//  AppAgentViewController.swift
//  AppAgentUI
//

#if canImport(UIKit)
import BOUIKit
import UIKit

/// Main view controller for AppAgent chat interface.
/// Hosts a draggable ChatPanel and an input bar (AppAgentInputBar).
/// All layout is done via manual frames in `viewDidLayoutSubviews`.
///
/// **只能作为 `AppAgentWindow` 的 rootViewController 使用**（由 `AgentUI` 装配）。
/// 不支持宿主把它塞进自己的 VC 层级：面板几何、键盘联动、决策卡片定位都按「独占一个穿透
/// window」推导，嵌进宿主容器后这些前提都不成立。宿主要自定义 UI 就直接对着 `AISession` 写。
class AppAgentViewController: UIViewController {
    weak var uiOwner: AgentUI?
    var isManagedByAgentUI = false
    var onSessionSelected: ((AISession) -> Void)?
    private var activationValidity: Locked<Bool>?
    private static weak var bindingOwner: AppAgentViewController?

    var allowsUIUpdates: Bool {
        guard let uiOwner else {
            return !isManagedByAgentUI // 仅 SDK 内部独立控制器；owner 释放不能恢复 UI 权限。
        }
        return uiOwner.isVisible && AgentUI.foreground === uiOwner
    }

    // Never cache the session's contents here. One dirty bit is enough to rebuild
    // the bound conversation after a burst of inactive updates.
    private var needsSessionRefresh = false

    var canRenderSession: Bool {
        guard uiOwner != nil else { return allowsUIUpdates }
        return allowsUIUpdates && isApplicationActive && isSceneActive
    }

    func deferSessionRefreshIfNeeded() -> Bool {
        if canRenderSession { return false }
        needsSessionRefresh = true
        return true
    }

    var canShowDecisionCard: Bool {
        allowsUIUpdates && !isChatPanelYieldingToWorkspace && (uiOwner == nil || !inputBar.isCollapsed)
    }

    /// App 处于 active。界面层四个绑定状态之一（见 `uiBinding`），由这里统一观察，工作区不再另记一份。
    private(set) var isApplicationActive = UIApplication.shared.applicationState == .active
    private var sceneIsDeactivating = false

    var isSceneActive: Bool {
        !sceneIsDeactivating && (uiOwner.map { $0.window.sceneActivationState == .foregroundActive } ?? true)
    }

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        observeApplicationActivity()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        observeApplicationActivity()
    }

    private func observeApplicationActivity() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(applicationWillResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    func observeSceneActivity(of window: any AgentUIWindow) {
        guard let scene = window.sceneActivitySource else { return }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sceneWillDeactivate),
                           name: UIScene.willDeactivateNotification, object: scene)
        center.addObserver(self, selector: #selector(sceneDidActivate),
                           name: UIScene.didActivateNotification, object: scene)
        center.addObserver(self, selector: #selector(sceneDidDisconnect),
                           name: UIScene.didDisconnectNotification, object: scene)
    }

    @objc private func sceneWillDeactivate() {
        sceneIsDeactivating = true
        activityDidChange()
    }

    @objc private func sceneDidActivate() {
        sceneIsDeactivating = false
        activityDidChange()
    }

    @objc private func sceneDidDisconnect() {
        sceneIsDeactivating = true
        releaseSessionUIBinding(currentSession)
        workspace?.activityDidChange()
    }

    @objc private func applicationWillResignActive() {
        isApplicationActive = false
        activityDidChange()
    }

    @objc private func applicationDidBecomeActive() {
        isApplicationActive = true
        activityDidChange()
    }

    private func activityDidChange() {
        syncSessionUIBinding()
        // UIKit can post an activity notification even if the last snapshot already matches.
        currentSession?.notifyUIBindingChange()
        workspace?.activityDidChange()
        guard canRenderSession, let session = currentSession else { return }
        if needsSessionRefresh {
            needsSessionRefresh = false
            applySessionChatPanel(session.chatPanel, animated: false)
            reloadFromSession(reason: .runningUpdate)
            refreshInputBarRunState()
            if session.uiState.pendingDecision == nil && !chatPanelView.decisionCard.isHidden {
                dismissDecisionCard()
            }
        }
        if chatPanelView.decisionCard.isHidden { showPendingDecisionCard(for: session.id) }
    }

    // MARK: - Public API

    /// 是否打印 inputBar delegate 调试日志；默认关闭，避免拖拽和语音手势 changed 阶段产生高频控制台 I/O。
    public static var isInputBarDelegateDebugLoggingEnabled = false

    /// The agent powering this chat.
    public var agent: AIAgent? {
        didSet {
            if oldValue !== agent {
                if allowsUIUpdates, let currentSessionId {
                    oldValue?.session(id: currentSessionId)?.uiState.onChange = nil
                }
                detachStreamConsumer()
                releaseSessionUIBinding(boundSession)
                boundSession = nil
                // 旧 agent 的请求不结束、不替用户拍板：只是不再由这块面板展示，回到 presenter 挂着，
                // 等能展示那个会话的面板（或换绑回来）再贴出来。
                pendingDecisions.removeAll()
                if isViewLoaded { dismissDecisionCard() }
                if decisionCardControllerAttached {
                    decisionCardController.releaseDecisions(of: self)
                }
                // 不等旧归档 await 返回就解除 UI 锁；旧 completion 必须匹配自己的 token。
                archiveOperationToken = nil
                sessionSidebarView.sessionListView.finishArchiving()
            }
            // 绑定了真实 agent 就走真实 session/模型；未绑定时回落到本地固定回复，
            // 让纯 UI 调试无需模型配置也能跑。
            usesFixedDebugReply = (agent == nil)
            // 让 session 的 'switch' 能真正切换当前展示的会话（核心不认识 current session）。
            if allowsUIUpdates {
                oldValue?.activateSessionHandler = nil
                activateUIBinding()
            }
            guard isViewLoaded else { return }
            reloadSessionSidebarItems()
        }
    }

    /// UI 层展示事件（会话切换、面板显隐、展示几何与遮挡区域）的宿主回调。与核心 `AIAgentDelegate`
    /// 分离：「当前展示的是哪个会话 / 面板是否可见 / 挡住了什么」是纯 UI 概念，核心 `AIAgent` 不应依赖 UI 层。
    public weak var uiDelegate: AppAgentUIDelegate? {
        didSet {
            if oldValue !== uiDelegate {
                lastReportedUIState = nil
                invalidateInterfaceOrientations()
            }
            invalidateHostReservedBottomHeight()
            notifyUIStateChangeIfNeeded(reason: .layout)
        }
    }

    // nil 表示按宿主策略转屏。保留面板出现时的界面方向，包括左右横屏的区别。
    var voiceInputOrientation: UIInterfaceOrientation? {
        didSet {
            if oldValue != voiceInputOrientation {
                invalidateInterfaceOrientations()
            }
        }
    }

    var orientationMaskOverride: UIInterfaceOrientationMask? {
        if let voiceInputOrientation {
            switch voiceInputOrientation {
            case .portrait: return .portrait
            case .portraitUpsideDown: return .portraitUpsideDown
            case .landscapeLeft: return .landscapeLeft
            case .landscapeRight: return .landscapeRight
            default: return nil
            }
        }
        guard let mask = uiDelegate?.appAgentSupportedInterfaceOrientations(), !mask.isEmpty else {
            return nil
        }
        return mask
    }

    var autorotationOverride: Bool? {
        voiceInputOrientation == nil ? uiDelegate?.appAgentShouldAutorotate() : false
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        orientationMaskOverride ?? super.supportedInterfaceOrientations
    }

    override var shouldAutorotate: Bool {
        autorotationOverride ?? super.shouldAutorotate
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, macCatalyst 26.0, *)
    override var prefersInterfaceOrientationLocked: Bool {
        voiceInputOrientation != nil || super.prefersInterfaceOrientationLocked
    }
    #endif

    func invalidateInterfaceOrientations() {
        guard let window = viewIfLoaded?.window, !window.isHidden else {
            return
        }
        if #available(iOS 16.0, *) {
            var controller: UIViewController? = self
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
            #if compiler(>=6.2)
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                setNeedsUpdateOfPrefersInterfaceOrientationLocked()
            }
            #endif
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    /// AgentUI 装配的工作区；会话切换及展示状态变更由这里送过去。
    weak var workspace: AgentWorkspaceUI?

    /// 工作区浏览方式只属于当前界面，会话继续保存返回对话时的档位。
    enum WorkspaceFocus {
        case peek
        case fullscreen
    }

    var workspaceFocus: WorkspaceFocus?

    var isChatPanelYieldingToWorkspace: Bool {
        workspaceFocus != nil
    }

    /// 上一次报出去的展示状态，用来判等去重。
    var lastReportedUIState: AppAgentUIState?

    /// 键盘驱动布局时的动画参数。键盘那条路是把 `layoutInputBar` 包在键盘自己的动画块里跑的，
    /// inputBar 侧拿到的是 `.immediate`，真正的时长曲线只有这里记得住。
    var ambientKeyboardAnimation: AppAgentUIAnimation?

    /// The currently displayed session ID.
    public private(set) var currentSessionId: String?
    private weak var boundSession: AISession?

    /// Convenience: the current session object.
    public var currentSession: AISession? {
        boundSession
    }

    /// Switch to a different session.
    public func switchSession(to sessionId: String) {
        guard let selected = agent?.session(id: sessionId), agent?.sessionManager.isActive(selected) == true,
              selected.delegationDepth == 0 else {
            return
        }
        if currentSession === selected {
            _ = agent?.recordSelectedSession(selected)
            onSessionSelected?(selected)
            return
        }
        workspaceFocus = nil
        let old = currentSessionId
        detachStreamConsumer()
        if allowsUIUpdates {
            currentSession?.uiState.onChange = nil
        }
        currentSessionId = sessionId
        releaseSessionUIBinding(boundSession)
        boundSession = selected
        // 会话一绑定，它的对话面板和工作区就同时绑定在这套界面上，各自的展开状态随后由界面同步。
        syncSessionUIBinding()
        _ = agent?.recordSelectedSession(selected)
        onSessionSelected?(selected)
        // 展开态是「这个会话里用户点开了哪些轮」，换会话就不再适用。
        expandedActivityTurnIDs.removeAll()
        collapsedActivityTurnIDs.removeAll()
        // reload 会保留当前轮尚未落库的内容；换会话先清空，不能按相同 turnID 串轮。
        lastChatContent = nil
        chatMessages.removeAll()
        // 卡片是面板全局的一张：先撤掉上一个会话的，再贴新会话正在等的那张（如果有）。
        if isViewLoaded {
            dismissDecisionCard()
            // 一并清除已分配高度和过程阅读位置，避免相同 turn/start 跨会话继承。
            chatPanelView.listView.setMessages([])
        }
        // 换会话要回到最新一条。
        bindUIState()
        if allowsUIUpdates {
            reloadFromSession(forceScrollToBottom: true, reason: .browsing)
        }
        if let session = currentSession {
            if allowsUIUpdates {
                applySessionChatPanel(session.chatPanel, animated: true)
            }
        }
        if isViewLoaded {
            showPendingDecisionCard(for: sessionId)
        }
        if isViewLoaded {
            reloadSessionSidebarItems()
        }
        uiDelegate?.appAgent(didSwitchSessionFrom: old, to: sessionId)
        workspace?.chatViewController(self, didSwitchSessionTo: sessionId)
    }

    /// 宿主主动展开 / 收起输入栏（收起态即那颗悬浮球胶囊）。
    ///
    /// 输入栏还没做过第一次布局时（视图未加载，或已加载但尚未布局）先记到 `startsInputBarCollapsed`，
    /// 由首帧布局按它落位；否则首帧布局会按默认的展开态覆盖掉这次请求。已布局过则即时切换。
    /// 供「常驻悬浮入口」形态下从收起态显式展开成完整面板（如分享回流唤起）用。
    public func setInputBarCollapsed(_ collapsed: Bool, animated: Bool) {
        guard hasLaidOutInputBar else {
            startsInputBarCollapsed = collapsed
            return
        }
        if collapsed {
            collapseInputBar(animated: animated)
        } else {
            expandInputBar(animated: animated)
        }
    }

    // MARK: - Subviews

    public let inputBar = AppAgentInputBar()
    let voiceInputOverlayView = AppAgentVoiceInputOverlayView()
    /// 会话内容（对话面板 + 工作区）的容器，在 inputBar 之下；收起成小球时只有面板淡出，工作区不动。
    let sessionContainer = AppAgentSessionContainerView()
    let chatPanelContainer = AppAgentChatPanelContainerView()
    let chatPanelCoordinator = AppAgentChatPanelCoordinator()
    /// 加号面板：和输入栏同级、盖在输入栏之上，自带 BODragScroll 拖拽容器。
    let attachmentPanelCoordinator = AppAgentAttachmentPanelCoordinator()

    /// 决策请求的登记处。进程内一份（`.shared`），等待挂在它那里，面板只负责展示；
    /// 面板释放后请求继续等，下一个面板 attach 时接着展示。测试可注入独立实例。
    var decisionCardController: AppAgentDecisionCardController = .shared
    private(set) var decisionCardControllerAttached = false
    /// 独立诊断页面在加载视图前关闭注册，不能抢走宿主会话的授权请求。
    var registersDecisionCardController = true
    let sessionSidebarView = AppAgentSessionSidebarView()

    /// ChatPanel 的固定内容视图；拖拽容器与状态由 coordinator 统一持有。
    var chatPanelView: AppAgentChatPanelView { chatPanelCoordinator.panelView }

    // MARK: - Data

    var chatMessages: [ChatMessage] = []
    #if APPAGENT_LONG_CHAT_BENCHMARK
    let streamingTextFrame = AppAgentStreamingTextFrame(interval: AppAgentChatBenchmarkHooks.refreshInterval)
    #else
    let streamingTextFrame = AppAgentStreamingTextFrame()
    #endif
    var lastChatContent: ChatContentVersion?
    /// 用户手动展开过过程区的轮次号集合。列表每轮结束都会 `reloadFromSession`
    /// 重建，只有把这个状态记在 VC 层、再传给 assembler，才能让用户点开的过程区
    /// 在重建后保持展开。切换会话时清空。
    var expandedActivityTurnIDs: Set<Int> = []
    /// 显式收起与“没点过”不同：运行中阶段刷新也必须尊重收起选择。
    var collapsedActivityTurnIDs: Set<Int> = []
    /// 还在等用户拍板的请求，按 session 排队。
    ///
    /// 卡片是面板全局的一张（`AppAgentChatPanelView.decisionCard`），但请求属于某个
    /// 会话：不属于当前会话的先记着，等用户切回去再贴出来——AGENTS.md 承诺的
    /// 「不影响别的 session / 切回来卡片还在等」。同一会话并发来的第二个请求排在
    /// 后面，不能覆盖掉前一个（那会把它的 continuation 永远挂住）。
    var pendingDecisions: [String: [AppAgentPendingDecision]] = [:]
    var chatActionTask: Task<Void, Never>?
    var currentStreamTask: Task<Void, Never>?
    /// 过程区刷新节流：思考 token 每个都会发通知，整行重建与测高至多每 `runActivityRefreshInterval` 一次。
    var lastRunActivityRefresh: TimeInterval = 0
    var isRunActivityRefreshScheduled = false
    /// 当前消费者的身份。已排队的旧事件也必须验证此标识。
    var streamConsumerToken: UUID?

    /// Identity represented by the currently displayed stop button.
    var inputBarRunID: UUID?
    /// 当前归档 UI 操作的 generation；agent 换绑立即失效，不取消已进入存储的写入。
    var archiveOperationToken: UUID?
    var observedKeyboardHeight: CGFloat = 0
    /// 从加号面板切到键盘：面板留在原位托着输入栏，等键盘完全展开再淡出。
    /// 值是这次等待的身份，超时回调只认自己那一次。
    var attachmentPanelKeyboardHandoff: UUID?
    var hasLaidOutInputBar = false
    var isDraggingExpandedInputBar = false
    var isDraggingCollapsedInputBar = false
    var expandedResizeTracking: AppAgentExpandedInputBarResizeTracking?
    /// 展开 resize 期间，当前位置以零速度抬手是否会收起；仅在结果翻转时触发反馈。
    var expandedResizeWouldCollapseAtZeroVelocity: Bool?
    var collapsedMoveTracking: AppAgentCollapsedInputBarMoveTracking?
    /// 长按小球呼出的快捷操作；只在那次长按期间存在。
    let quickActionsMenu = AppAgentQuickActionsMenu()
    var quickActionsView: AppAgentQuickActionsView? {
        quickActionsMenu.view
    }
    var storedExpandedInputBarWidth: CGFloat?
    var storedCollapsedInputBarPlacement: CGPoint?
    var expandedResizeStableWidth: CGFloat?
    var expandedResizeStableStartTime: TimeInterval?
    var keyboardObserver: AppAgentKeyboardObserver?

    /// 消息发送是否走本地固定回复（仅供 UI 调试脱离真实模型时用）。
    /// 生产默认 false：走真实 session → agent → 模型，保证配置 key 后能真正收发消息。
    /// 需要脱离模型联调 UI 时，宿主可将其显式置为 true（`agent` 绑定时仍会按是否有 agent 自动纠正）。
    public var usesFixedDebugReply = false

    /// 首帧是否以**收起态**（那颗悬浮球胶囊）落位，而不是默认的展开态。
    ///
    /// 宿主把 overlay 当作「常驻悬浮入口」时置 true：窗口一挂上就是一颗可拖拽的收起胶囊，
    /// 点它或点 menu 才展开成完整输入栏 + 面板。只在**第一次布局**时被读；之后收/展由手势与
    /// delegate 决定，改这个值不会二次生效。
    public var startsInputBarCollapsed = false

    /// 宿主底部预留高度（pt）：宿主在屏幕底部有自己的控件（如 tab 栏、工具条）会盖住这一段，
    /// 展开态输入栏与未保存拖拽位置的小球让出这段高度。
    ///
    /// 值来自 `uiDelegate.appAgentHostReservedBottomHeight()`：设置 delegate 时取一次，
    /// 之后宿主页面切换导致底部遮挡变化时调用 `invalidateHostReservedBottomHeight()` 重新取。
    /// SDK 不感知任何具体页面概念。配套页面展开（`navigationAccessory.isActive`）期间输入栏不让出这段高度，
    /// 收起后恢复，见 `effectiveHostReservedBottomHeight`。
    ///
    /// 此值叠加在系统底部安全区之上。
    /// 展开态输入栏在各档位保持同一位置。键盘和附件另行决定输入栏的底边。
    public internal(set) var hostReservedBottomHeight: CGFloat = 0 {
        didSet {
            guard hostReservedBottomHeight != oldValue else {
                return
            }
            relayoutForHostReservedBottomChange()
        }
    }

    /// 宿主底部遮挡变了（页面切换、底栏显隐）时调用：SDK 向 `uiDelegate` 重新取预留高度，
    /// 值有变化才重排输入栏，宿主不必自己判等。没有 delegate 时按 0 处理。
    public func invalidateHostReservedBottomHeight() {
        let height = uiDelegate?.appAgentHostReservedBottomHeight() ?? 0
        hostReservedBottomHeight = height.isFinite ? max(0, height) : 0
    }

    /// 宿主挂在对话面板顶栏（会话设置按钮左侧）的配套页面开关，例如展开 / 收起宿主为当前会话生成的页面。
    /// 状态由宿主维护：切会话或页面展开 / 收起后重新赋值；nil 隐藏按钮。点按回调见 `onNavigationAccessoryTapped`。
    /// `isActive` 为 true 表示配套页面正盖在宿主页面上，此时输入栏不做宿主底部预留。
    public var navigationAccessory: AppAgentNavigationAccessory? {
        didSet {
            chatPanelView.navigationBar.accessory = navigationAccessory
            if navigationAccessory?.isActive != oldValue?.isActive {
                relayoutForHostReservedBottomChange()
            }
        }
    }

    /// 用户点了 `navigationAccessory` 按钮。SDK 不改按钮状态，由宿主切换页面后再更新 `navigationAccessory`。
    public var onNavigationAccessoryTapped: (() -> Void)?

    private(set) var workspaceAccessory: AppAgentNavigationAccessory?

    func setWorkspaceAccessory(_ accessory: AppAgentNavigationAccessory?,
                               layoutDuration: TimeInterval = AppAgentViewController.hostReservedBottomChangeDuration) {
        let previousLift = effectiveHostReservedBottomHeight
        workspaceAccessory = accessory
        chatPanelView.listView.refreshWorkspaceButtons()
        if effectiveHostReservedBottomHeight != previousLift {
            relayoutForHostReservedBottomChange(duration: layoutDuration)
        }
    }

    var onWorkspaceTapped: (() -> Void)?

    /// App 配置的快捷入口，数组顺序按离手指从近到远排列，均位于 AppAgent 设置之前。
    /// 注册不加载图标；菜单打开后固定当次快照，修改数组仅影响下次展示。赋值 [] 清空。
    public var quickActions: [AppAgentQuickAction] = []

    /// 是否在快捷操作最远端固定加入 AppAgent 设置入口；宿主关掉后由它自己决定设置入口放不放、放哪里。
    var includesSettingsQuickAction = true

    /// inputBar 布局偏好的持久化存储；frame 策略本身在 AppAgentInputBarFramePolicy。
    let inputBarLayoutStore: AppAgentInputBarLayoutStoring = AppAgentUserDefaultsInputBarLayoutStore()

    /// 语音输入协调器：一次语音输入的唯一状态主人；AppAgentViewController 只做接线。
    lazy var voiceInputCoordinator = AppAgentVoiceInputCoordinator(
        feedback: AppAgentVoiceInputHapticFeedback(generator: makeVoiceRecognitionHapticGenerator())
    )

    /// 展开 resize 跨越最终状态分界线时使用的触觉发生器。
    lazy var expandedResizeDecisionHapticGenerator = makeExpandedResizeDecisionHapticGenerator()

    /// 加号面板「图片 / 文件」背后的系统选择器，选完放回输入栏。
    lazy var attachmentPicker = makeAttachmentPicker()

    /// 打开选择器时所在的会话；异步读完回来时会话变了就丢弃，不放进别的会话。
    var attachmentPickSessionId: String?

    /// 加号面板里勾选的照片 → 对应的附件 id，按勾选顺序。附件还在读图时值为 nil。
    /// 面板的勾和编号都从这里来；附件被点叉移除或发送后清空时，对应的勾自动消失。
    var recentPhotoSelections: [(photoID: String, attachmentID: String?)] = []

    var effectiveKeyboardHeight: CGFloat {
        shouldInputBarAvoidKeyboard ? observedKeyboardHeight : 0
    }

    /// 交接期间输入栏跟随正在升起的键盘，附件面板仍停在原位。
    var inputBarBottomAvoidanceHeight: CGFloat {
        if attachmentPanelKeyboardHandoff != nil, effectiveKeyboardHeight > 0 {
            return effectiveKeyboardHeight
        }
        return attachmentPanelCoordinator.avoidsInputBar
            ? attachmentPanelCoordinator.inputBarAvoidanceHeight
            : effectiveKeyboardHeight
    }

    var shouldInputBarAvoidKeyboard: Bool {
        (inputBar.inputSource == .keyboard && inputBar.textView.isFirstResponder)
            || chatPanelView.decisionCard.isEditingCustomAnswer
    }

    /// 是否允许展开态 resize 自定义宽度：开启后左侧触边仍可向右扩展，并可持久化新的首选展开宽度。
    static let allowsExpandedResizeWidthCustomization = false

    /// 启用展开宽度更新后，手指在某个宽度附近停留超过该时长，才可将该宽度记为用户偏好。
    static let expandedResizeHoldDuration: TimeInterval = 0

    /// 启用展开宽度更新后，宽度变化不超过该值时，认为仍停留在同一个目标宽度附近。
    static let expandedResizeWidthStabilityThreshold: CGFloat = 4

    // MARK: - Lifecycle

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        loadPersistedInputBarLayout()
        setupInputBar()
        setupChatPanel()
        setupAttachmentPanel()
        setupSessionSidebar()
        setupVoiceInputOverlay()
        setupKeyboardObservers()
        NotificationCenter.default.addObserver(
            self, selector: #selector(thinkingDisplayChanged),
            name: AppAgentSettingsStore.thinkingDisplayDidChange, object: nil
        )

        bindUIState()
        reloadFromSession(forceScrollToBottom: true, reason: .browsing)
        registerDecisionCardController()
    }

    @objc private nonisolated func thinkingDisplayChanged() {
        Task { @MainActor [weak self] in
            self?.refreshChatIfNeeded()
        }
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshChatIfNeeded()
    }

    deinit {
        activationValidity?.wrappedValue = false
        // 不结清在等的授权/澄清请求：它们挂在 presenter 上继续等用户，presenter 只弱引用面板，
        // 面板没了它们自动回到「没人展示」，下一个面板 attach 时再贴出来。→ docs/Decisions.md
        chatActionTask?.cancel()
        currentStreamTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// 面板不再展示正在跑的那一轮（切会话、换绑 agent）。
    func detachStreamConsumer() {
        streamingTextFrame.cancel()
        chatActionTask?.cancel()
        chatActionTask = nil
        currentStreamTask?.cancel()
        currentStreamTask = nil
        streamConsumerToken = nil
    }

    /// 把「等用户拍板」的呈现权拿到 AppAgent 自己手上：卡片在对话面板内弹，
    /// 宿主 app 不需要实现任何异步回调。
    private func registerDecisionCardController() {
        guard registersDecisionCardController, canShowDecisionCard else {
            return
        }
        decisionCardControllerAttached = true
        decisionCardController.attach(
            self,
            showCard: { [weak self] request, sessionId, requestId, complete in
                guard let self, self.canShowDecisionCard else {
                    return false
                }
                return self.enqueueDecision(request, sessionId: sessionId,
                                            requestId: requestId, complete: complete)
            },
            dismiss: { [weak self] requestId in
                // 请求方放弃等待（run 被取消）：把这一条从队列里摘掉，卡片跟着换下一张。
                self?.cancelDecision(requestId: requestId)
            }
        )
    }

    func activateUIBinding() {
        guard allowsUIUpdates else {
            return
        }
        if Self.bindingOwner !== self {
            Self.bindingOwner?.deactivateUIBinding()
            Self.bindingOwner = self
        }
        activationValidity?.wrappedValue = false
        let validity = Locked(wrappedValue: true)
        activationValidity = validity
        agent?.activateSessionHandler = { [weak self, weak agent, validity] sessionId in
            guard validity.wrappedValue,
                  let selected = agent?.session(id: sessionId), selected.delegationDepth == 0,
                  agent?.sessionManager.isActive(selected) == true else {
                return false
            }
            if ToolExecutionAccess.uiInvocation != nil, Thread.isMainThread {
                return MainActor.assumeIsolated {
                    guard validity.wrappedValue, let self, self.canRenderSession,
                          self.agent?.session(id: sessionId) === selected else { return false }
                    self.switchSession(to: sessionId)
                    return self.currentSession === selected
                }
            }
            Task { @MainActor [weak self] in
                guard validity.wrappedValue, let self, self.canRenderSession,
                      self.agent?.session(id: sessionId) === selected else {
                    return
                }
                self.switchSession(to: sessionId)
            }
            return true
        }
        bindUIState()
        updateDecisionCardEligibility()
    }

    func deactivateUIBinding() {
        detachStreamConsumer()
        activationValidity?.wrappedValue = false
        activationValidity = nil
        if Self.bindingOwner === self {
            Self.bindingOwner = nil
            agent?.activateSessionHandler = nil
            currentSession?.uiState.onChange = nil
        }
        decisionCardController.detach(self)
        decisionCardControllerAttached = false
        pendingDecisions.removeAll()
        dismissDecisionCard()
    }

    func updateDecisionCardEligibility() {
        if canShowDecisionCard {
            if !decisionCardControllerAttached {
                registerDecisionCardController()
            }
            if let sessionId = currentSessionId {
                showPendingDecisionCard(for: sessionId)
            }
        } else if decisionCardControllerAttached {
            decisionCardController.detach(self)
            decisionCardControllerAttached = false
            pendingDecisions.removeAll()
            dismissDecisionCard()
        }
    }

#if DEBUG
    /// 调试用：展开面板 → 真的发一次决策请求（走完整责任链）→ 若 `autoTapOptionId`
    /// 非空则在 `after` 秒后模拟点击该按钮。给 demo 的 `-show-decision-card` 截图验观感用。
    public func debugShowDecisionCard(_ request: DecisionRequest,
                                     on session: AISession,
                                     autoTapOptionId: String? = nil,
                                     after seconds: TimeInterval = 2) {
        chatPanelCoordinator.move(to: .half, animated: false)
        view.setNeedsLayout()
        view.layoutIfNeeded()

        Task { @MainActor in
            let outcome = await session.requestDecision(request)
            NSLog("DECISIONCARD| outcome=%@", String(describing: outcome))
        }

        guard let optionId = autoTapOptionId else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            let card = self.chatPanelView.decisionCard
            NSLog("DECISIONCARD| visible=%@ frame=%@ superBounds=%@",
                  card.isHidden ? "false" : "true",
                  NSCoder.string(for: card.frame),
                  NSCoder.string(for: card.superview?.bounds ?? .zero))
            card.debugTapOption(id: optionId)
        }
    }
#endif

    // MARK: - Manual Frame Layout

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutAttachmentPanel()
        layoutInputBar(reason: .layout)
        layoutChatPanel()
        sessionSidebarView.bo_setFrame(view.bounds)
        voiceInputOverlayView.bo_setFrame(view.bounds)
        view.bringSubviewToFront(voiceInputOverlayView)
        // 收下请求时视图可能还没布局好（面板刚创建、刚 attach 就接到挂着的请求）：布局好了补贴。
        if chatPanelView.decisionCard.isHidden, let sessionId = currentSessionId,
           pendingDecisions[sessionId]?.isEmpty == false {
            showPendingDecisionCard(for: sessionId)
        }
    }
}

#endif
