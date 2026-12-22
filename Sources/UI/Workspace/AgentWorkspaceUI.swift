//
//  AgentWorkspaceUI.swift
//  AppAgent — 每个 AgentUI 持有的工作区 UI
//
//  工作区数据属于会话（`AISession.workspace`），这里只负责把**当前会话**的那份显示出来：
//  每个 AgentUI 延迟创建并保留一个容器、一个页面，每个插槽名一个视图；切会话只换数据。
//  容器放在对话界面的会话容器里（`AppAgentSessionContainerView`，对话面板之下），不进宿主的界面层级；
//  整体收球时工作区停止展示与交互。会话开关决定下次展开时是否恢复。
//  后台会话改自己的数据不触发任何界面变化，等它成为当前会话时才按数据刷新。
//
//  纯 H5 零配置可用。可选宿主扩展经 `AgentUI.workspace.configure(host:)` 提供。
//  对话面板事件由 SDK 内部直接送到这里；数据与工具执行不依赖 UI 是否存在。
//

#if canImport(UIKit)
import BOUIKit
import UIKit

/// 不持有 UI 的观察 token；不可变包装允许在非隔离 deinit 中安全移除 Foundation 观察者。
private final class WorkspaceNotificationObservation: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

/// 不可变的释放快照，只转交 MainActor。弱 UI 桥不延长 AgentUI 生命周期；释放资源不依赖显式 tearDown。
private final class WorkspaceRetiredResources: @unchecked Sendable {
    private let container: AppAgentWorkspaceContainerVC?
    private let page: AppAgentWorkspacePageVC?
    private let slots: [any AppAgentWorkspaceSlotView]

    init(container: AppAgentWorkspaceContainerVC?, page: AppAgentWorkspacePageVC?,
         slots: [any AppAgentWorkspaceSlotView]) {
        self.container = container
        self.page = page
        self.slots = slots
    }

    @MainActor func dispose() {
        container?.hidePage()
        page?.releaseResources()
        for slot in slots {
            slot.dispose()
        }
        container?.detach()
    }
}

@MainActor
public final class AgentWorkspaceUI: NSObject {

    /// 仅用于前台诊断与 UI 门禁的弱桥接，不持有会话数据。AgentUI 在 show/hide 时维护。
    /// 单前台 UI 的切换由 AgentUI 管理；这里只撤销旧页面的实际交互。
    static weak var active: AgentWorkspaceUI? {
        didSet {
            if oldValue !== active {
                oldValue?.render()
                active?.render()
            }
        }
    }

    private var container: AppAgentWorkspaceContainerVC?
    private var page: AppAgentWorkspacePageVC?
    private weak var host: AppAgentWorkspaceHost?
    private weak var chatViewController: AppAgentViewController?
    private var workspaceObserver: WorkspaceNotificationObservation?
    private var toolInstallationTask: Task<Void, Never>?
    private weak var toolsInstalledFor: AIAgent?

    /// nil 表示宿主还未配置扩展。
    private var configuredExtensionsEnabled: Bool?
    private var isRendering = false
    private var isTornDown = false
    private var openingHostPageBindingID: UUID?
    private weak var toggleMovementSnapshot: UIView?

    private static let revealDuration: TimeInterval = 0.34

    private struct ToggleOrigin {
        let frame: CGRect
        let snapshot: UIView
        var reveal: AppAgentWorkspaceContainerVC.Reveal?
    }

    /// SDK 工作区自身的 UI 开关，默认开启。关闭只释放展示资源，不阻止 Session 数据读写。
    public var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else {
                return
            }
            if isEnabled {
                render()
            } else {
                shutDown()
            }
        }
    }

    /// 配置的插槽描述，仅是工具元数据，不创建宿主视图或复制 Session 数据。
    public private(set) var workspaceSlots: [AppAgentWorkspaceSlot] = []

    public var slotNames: [String] {
        workspaceSlots.map(\.name)
    }

    /// 宿主旧开关只控制扩展；没有宿主或扩展关闭时仍可显示纯 H5。
    var extensionsAreEnabled: Bool {
        host?.workspaceIsEnabled() == true
    }

    /// 每个插槽名一个视图，第一次需要时向宿主要，切会话只 bind 新数据。
    private var slotViews: [String: any AppAgentWorkspaceSlotView] = [:]

    private var isObserving = false

    private static let accessibilityName = "工作区页面"

    init(chatViewController: AppAgentViewController) {
        self.chatViewController = chatViewController
        super.init()
        // Core 的 workspace 工具只经这个 hook 拿前台实况（Core 不引用 UI，唯一回接点）。
        AppAgentWorkspaceTool.liveReporter = { session in
            AgentWorkspaceUI.active?.liveReport(session: session)
        }
        AppAgentWorkspaceTool.verifyInteractions = { session, steps in
            guard let ui = AgentWorkspaceUI.active, session.isEditingDisplayedWorkspace,
                  ui.hasVisibleSessionContent(session: session), ui.isShowing(pageId: session.id),
                  let page = ui.page, page.isBound(to: session), let layout = page.workspaceLayoutPayload() else {
                throw AppAgentWorkspaceH5Error.invalid("Verification needs this session’s visible H5 layout. Use workspace(op: switch_view, target: workspace, trigger: now), then retry verify.")
            }
            let snapshot = session.workspace
            if steps.first?["action"]?.stringValue == "measure" {
                let selectors = steps.compactMap {
                    $0["target"]?.stringValue
                }
                let result = try await page.measureLayout(selectors, session: session)
                guard session.workspace == snapshot, session.isEditingDisplayedWorkspace,
                      ui.page === page, ui.isShowing(pageId: session.id) else {
                    throw AppAgentWorkspaceH5Error.invalid("Workspace changed during measurement")
                }
                return result
            }
            let scripts = page.host?.workspaceDocumentScripts() ?? []
            let report = try await AppAgentWorkspaceVerifier.run(workspace: snapshot, layout: layout,
                                                                 steps: steps, scripts: scripts,
                                                                 remoteImages: page.host?.workspaceAllowsRemoteImages == true) { name in
                page.host?.workspaceCanPerformPageAction(name) == true
            }
            guard session.workspace == snapshot else {
                throw AppAgentWorkspaceH5Error.invalid("Workspace changed during verification; rerun on the latest page")
            }
            return report
        }
        AppAgentWorkspaceTool.switchView = { target, session, fullscreen in
            guard session.isEditingDisplayedWorkspace, let ui = AgentUI.foreground else {
                throw AppAgentViewSwitchError.notForeground
            }
            try ui.switchView(to: target, for: session, fullscreen: fullscreen)
        }
        // screenshot target=workspace 同理：只截正在前台的那个会话的工作区。
        ScreenshotTool.workspaceCapturer = { caller, owner, width, wait in
            await AgentWorkspaceUI.active?.captureImage(caller: caller, session: owner, width: width, wait: wait)
        }
        chatViewController.workspace = self
        chatViewController.onWorkspaceTapped = { [weak self] in
            self?.toggleFromAccessory()
        }
        startObservingIfNeeded()
    }

    // MARK: - 装配

    /// 注册可选宿主扩展：`ui.workspace.configure(host: myHost)`；nil 移除扩展，H5 仍可用。
    /// 宿主由调用方保留。重复调用可刷新插槽描述或扩展开关。
    /// 本方法不创建容器、页面、图片、WKWebView 或插槽视图；实际展示留到下一次 UI 刷新。
    /// 已绑定 agent 的工具描述异步更新；启动/换 agent 时 AgentUI 应 await installTools(for:)。
    public func configure(host: AppAgentWorkspaceHost?) {
        guard !isTornDown else {
            return
        }
        let hostChanged = self.host !== host
        let enabled = host?.workspaceIsEnabled() == true
        let slots = AppAgentWorkspaceTool.validatedSlots(host?.workspaceSlots ?? [])
        if hostChanged || configuredExtensionsEnabled != enabled || workspaceSlots != slots {
            toolsInstalledFor = nil
        }
        if hostChanged || (configuredExtensionsEnabled == true && !enabled) {
            container?.hidePage()
            page?.releaseResources()
            disposeSlotViews()
        }
        configuredExtensionsEnabled = enabled
        self.host = host
        page?.host = host
        workspaceSlots = slots
        for name in Array(slotViews.keys) where !slotNames.contains(String(name.prefix { $0 != "/" })) {
            if let instance = name.split(separator: "/").last, let slot = slotViews[name],
               page?.mountedView(String(instance))?.view === slot.view {
                page?.detachSlotView()
            }
            slotViews.removeValue(forKey: name)?.dispose()
        }
        // 不在注册调用栈里改导航属性（其布局回调可能重新进入 render）。
        // 排队到下一次 MainActor 刷新，只有正在前台且会话要求显示时才创建展示资源。
        Task { @MainActor [weak self, weak agent = chatViewController?.agent] in
            guard let self, !self.isTornDown else {
                return
            }
            if let agent {
                await self.installTools(for: agent)
            }
            self.render()
        }
    }

    /// AgentUI 启动/换绑时调用，等待默认工具注册完成后更新本 agent 的描述和既有会话。
    /// 注册不读取 active UI；工具保存不可变插槽描述，后台会话照常执行。
    func installTools(for agent: AIAgent) async {
        let previous = toolInstallationTask
        let task = Task { @MainActor [weak self, weak agent] in
            await previous?.value
            guard let agent else {
                return
            }
            await agent.ensureReady()

            // 启动尚未 configure 时不覆盖注册工具；显式 configure(nil) 才移除插槽扩展。
            guard let self, !self.isTornDown, !Task.isCancelled, self.configuredExtensionsEnabled != nil,
                  self.chatViewController?.agent === agent else {
                return
            }

            // 串行队列内去重，连续两次 configure 也只遍历一次会话。每次配置仍正常刷新 UI。
            if self.toolsInstalledFor === agent, agent.workspaceToolOverride?.slots == self.workspaceSlots {
                return
            }

            // 优先保留本 agent 已绑定的手册，再读原会话工具，最后只读注册工具兜底。
            var source = agent.workspaceToolOverride
            if source?.hostGuide == nil && source?.hostTopics.isEmpty != false {
                source = agent.allSessions.lazy.compactMap { $0.tool(AppAgentWorkspaceTool.self) }
                    .first { $0.hostGuide != nil || !$0.hostTopics.isEmpty }
            }
            if source == nil {
                let registeredTools = await agent.toolCentral.resolveTools()
                guard !self.isTornDown, !Task.isCancelled, self.chatViewController?.agent === agent else {
                    return
                }
                source = registeredTools["workspace"] as? AppAgentWorkspaceTool
            }

            // 完整不可变快照限定到 agent，禁止回写可能共享的 ToolCentral.default。
            agent.workspaceToolOverride = AppAgentWorkspaceTool(slots: self.workspaceSlots, hostGuide: source?.hostGuide,
                                                               hostTopics: source?.hostTopics ?? [:])

            // 在首次挂起前记录本次配置，重装期间的新配置仍可使它失效。
            self.toolsInstalledFor = agent
            for session in agent.allSessions {
                // Core 必须替换此无状态工具，不能按同名保留旧 slots 描述。
                await session.reinstallTools(replacing: ["workspace"])
            }
        }
        toolInstallationTask = task
        await task.value
    }

    // MARK: - 给宿主和工具用的前台信息

    /// 收球后保留当前会话已经展示的页面。新页面的展示时机由输入栏状态或显式全屏请求决定。
    func shouldPresent(allowingNewPage: Bool) -> Bool {
        guard !isTornDown, isEnabled, let session = currentSession() else {
            return false
        }
        let data = session.displayedWorkspace
        guard data.isShown, hasDisplayableContent(data) else {
            return false
        }
        return allowingNewPage || (isWorkspaceOnScreen && container?.currentChild?.belongs(to: session) == true)
    }

    /// Host preflight for an action that may wait for its scene. Includes the floating ball
    /// and a temporarily inactive scene. Authorization and the final UI commit are separate.
    public func hasHostUIBinding(sessionId: String) -> Bool {
        operationBinding(sessionId: sessionId) != nil
    }

    /// Synchronous readiness for host callers committing UI in the same main-actor segment.
    public func canAffectHostUI(sessionId: String) -> Bool {
        operationBinding(sessionId: sessionId)?.isCurrent == true
    }

    private func operationBinding(sessionId: String) -> SessionUIOperationBinding? {
        guard Self.active === self, let session = currentSession(), session.id == sessionId,
              chatViewController?.uiOwner?.workspace === self else { return nil }
        return SessionUIOperationBinding.capture(session)
    }

    private func hasVisibleSessionContent(sessionId: String) -> Bool {
        guard UIApplication.shared.applicationState == .active, let binding = workspaceBinding(sessionId: sessionId) else {
            return false
        }
        return binding.isChatPanelVisible || (binding.isWorkspaceVisible && isWorkspaceOnScreen)
    }

    func hasVisibleSessionContent(session: AISession) -> Bool {
        currentSession() === session && hasVisibleSessionContent(sessionId: session.id)
    }

    /// 某会话正在前台显示的这个插槽的视图；拿到即表示可以改界面。宿主的工具经这里拿到自己放进去的视图。
    public func slotView(named name: String, forSession sessionId: String) -> (any AppAgentWorkspaceSlotView)? {
        guard let session = currentSession(), session.isEditingDisplayedWorkspace, isEnabled, extensionsAreEnabled,
              hasVisibleSessionContent(sessionId: sessionId), isShowing(pageId: sessionId),
              let container, let page,
              page.isBound(to: currentSession()),
              page.mountedView(name) != nil else {
            return nil
        }
        container.view.layoutIfNeeded()
        page.view.layoutIfNeeded()
        return page.mountedView(name)
    }

    /// 提前创建插槽。仅首次创建时允许隐藏预绘，不绑定数据或移动已挂载的视图。
    public func prepareSlotView(named name: String, forSession sessionId: String) throws -> (any AppAgentWorkspaceSlotView)? {
        guard isEnabled, canAffectHostUI(sessionId: sessionId) else {
            return nil
        }
        let isNew = slotViews[name] == nil
        let slot = try sharedSlotView(named: name)
        if isNew, slot.preloadsInWindow, slot.view.isHidden, slot.view.superview == nil,
           let host = chatViewController?.viewIfLoaded, host.window != nil, !host.bounds.isEmpty {
            slot.view.frame = host.bounds
            host.insertSubview(slot.view, at: 0)
        }
        return slot
    }

    /// 当前显示页面的运行情况（触摸分配、加载失败、脚本报错）；该会话的页面不在前台时为 nil。
    func liveReport(sessionId: String) -> JSONValue? {
        guard hasVisibleSessionContent(sessionId: sessionId), isShowing(pageId: sessionId),
              let page, page.isBound(to: currentSession()) else {
            return nil
        }
        var report: [String: JSONValue] = ["touch": page.touchStatus()]
        if let failure = page.loadFailure {
            report["loadFailure"] = .string(failure)
        }
        report["scriptErrors"] = .array(page.scriptErrors.map(JSONValue.string))
        return .object(report)
    }

    /// 诊断还必须匹配 Session 实例，避免不同 agent 恰巧使用同一个 id 时串数据。
    func liveReport(session: AISession) -> JSONValue? {
        guard hasVisibleSessionContent(session: session) else {
            return nil
        }
        return liveReport(sessionId: session.id)
    }

    private func captureImage(caller: AISession, session: AISession, width: CGFloat, wait: Bool) async -> UIImage? {
        guard currentSession() === session, let container, let page = container.currentChild else {
            return nil
        }
        let run = session.selectedWorkspaceRunID
        return await page.captureImage(for: session, maxPixelWidth: width, wait: wait, isStillPresented: {
            guard Self.active === self, !self.isRendering,
                  let controller = self.chatViewController, controller.allowsUIUpdates else {
                return false
            }
            return self.currentSession() === session && controller.uiBinding.isWorkspaceVisible
                && UIApplication.shared.applicationState == .active && session.selectedWorkspaceRunID == run
                && (caller !== session || session.isEditingDisplayedWorkspace)
                && self.container === container && container.viewIfLoaded?.isHidden == false
                && container.currentChild === page
        })
    }

    private func isShowing(pageId: String) -> Bool {
        Self.active === self && page?.pageId == pageId && shouldPresent(allowingNewPage: false)
    }

    /// 当前显示的 AgentUI 持有这个会话时返回绑定。App 暂时失活仍保留页面。
    /// 状态由对话界面统一给出（`AppAgentViewController.uiBinding`），这里不另记一份。
    private func workspaceBinding(sessionId: String) -> SessionUIBinding? {
        guard Self.active === self, let controller = chatViewController, controller.allowsUIUpdates,
              !sessionId.isEmpty, currentSession()?.id == sessionId else {
            return nil
        }
        let binding = controller.uiBinding
        guard binding.isUIVisible else {
            return nil
        }
        return binding
    }

    private var isWorkspaceOnScreen: Bool {
        container?.currentChild != nil && container?.viewIfLoaded?.isHidden == false
    }

    // MARK: - 对话面板事件（SDK 内部由 AppAgentViewController 直接调用）

    func chatViewController(_ sender: AppAgentViewController, didSwitchSessionTo sessionId: String?) {
        guard sender === chatViewController else {
            return
        }
        render()
    }

    func chatViewController(_ sender: AppAgentViewController, didChangeUIState state: AppAgentUIState) {
        guard sender === chatViewController else {
            return
        }
        page?.updateOverlayLayout(state)
        switch state.reason {
        case .chatPanelHeightPan:
            followChatPanelToggle()
            return
        case .attachmentPanel, .collapsedMoveResolution:
            return
        default:
            break
        }
        // 界面显隐、旋转等变化统一按当前状态重新对齐。
        render()
    }

    var isBrowsingWorkspace: Bool {
        guard isWorkspaceOnScreen, let controller = chatViewController else {
            return false
        }
        return controller.isChatPanelYieldingToWorkspace || controller.inputBar.isCollapsed
            || controller.chatPanelCoordinator.currentDetent == .peek
    }

    func prepareProgressForBrowsing() {
        container?.currentChild?.prepareProgressForBrowsing()
    }

    func refreshProgress(coalescing: Bool = false) {
        container?.currentChild?.refreshProgress(coalescing: coalescing)
    }

    func progress(for session: AISession, runID pageID: UUID) -> ToolActivitySummary? {
        guard let controller = chatViewController, controller.currentSession === session,
              controller.canRenderSession, controller.chatPanelView.displayedDecisionID == nil,
              let runID = session.executor.activeRunID,
              let record = session.workspaceProgressRecord(runID: runID, pageID: pageID) else {
            return nil
        }
        if session.uiState.pendingDecision != nil {
            return .init(title: ActivityCopy.text("等待确认"))
        }
        var timeline = AppAgentActivityTimeline(startedAt: record.startedAt)
        if let activity = session.uiState.runActivity, activity.runID == runID,
           activity.turnID == record.turnID, activity.startedAt == record.startedAt {
            timeline = AppAgentActivityTimeline(activity: activity, latestToolsOnly: true)
        }
        ChatMessageAssembler.apply(record, to: &timeline)
        timeline.prepareSummaries(controller.uiOwner?.toolActivitySummaries)
        guard session.executor.activeRunID == runID else {
            return nil
        }
        return timeline.runningSummary(actionsOnly: pageID != runID)
    }

    func chatViewControllerDidHidePanel(_ sender: AppAgentViewController) {
        guard sender === chatViewController else {
            return
        }
        container?.hidePage()
    }

    /// App active 状态变了（对话界面统一观察后转过来）：失活暂停交互，恢复时对齐会话的最新数据。
    func activityDidChange() {
        render()
    }

    // MARK: - 插槽视图

    func sharedSlotView(named name: String, type: String? = nil) throws -> any AppAgentWorkspaceSlotView {
        let type = type ?? name
        let key = type == name ? name : type + "/" + name
        guard extensionsAreEnabled, slotNames.contains(type), let host else {
            throw AppAgentWorkspaceH5Error.invalid("no enabled workspace extension provides slot \(name)")
        }
        if let made = slotViews[key] {
            return made
        }
        let made = try host.makeWorkspaceSlotView(named: type)
        slotViews[key] = made
        return made
    }

    private func disposeSlotViews() {
        page?.detachSlotView()
        for slot in slotViews.values {
            slot.dispose()
        }
        slotViews = [:]
    }

    // MARK: - 显示

    private func currentSession() -> AISession? {
        guard let controller = chatViewController, let session = controller.currentSession,
              controller.agent?.sessionManager.isActive(session) == true else {
            return nil
        }
        return session
    }

    /// 让界面和数据对齐：显示当前会话的工作区（如果它要显示）。
    @discardableResult
    private func render(requestedBy request: SessionUIOperationBinding? = nil, from origin: ToggleOrigin? = nil) -> Bool {
        guard !isTornDown, !isRendering else {
            return false
        }
        if let request, (!request.isCurrent || Task.isCancelled) {
            return false
        }
        isRendering = true
        var toggleOrigin = origin
        defer {
            updateAccessory(toggleOrigin: toggleOrigin)
            chatViewController?.reportWorkspaceExpansionIfChanged()
            isRendering = false
        }
        // 整套界面显示时，按当前会话的工作区状态对齐页面。
        let session = currentSession()
        let activeBinding = session.flatMap {
            workspaceBinding(sessionId: $0.id)
        }
        if let request, (!request.isCurrent || Task.isCancelled) {
            return false
        }
        guard let session, let activeBinding, activeBinding.isWorkspaceExpanded else {
            if toggleOrigin == nil, container?.currentChild != nil, let controller = chatViewController {
                toggleOrigin = captureToggleOrigin(controller.chatPanelView.navigationBar.workspaceButton, in: controller.view)
            }
            container?.hidePage(animatingToggleBackdrop: true)
            chatViewController?.setWorkspaceFocus(nil, animated: false)
            return false
        }
        guard activeBinding.isReadyForUI, UIApplication.shared.applicationState == .active else {
            if let mounted = container?.currentChild, mounted.belongs(to: session) {
                mounted.suspendInteraction()
            } else {
                container?.hidePage()
            }
            return false
        }
        let presented = show(session: session, requestedBy: request)
        if !presented, request?.isCurrent != false, currentSession() === session,
           chatViewController?.workspaceFocus == .fullscreen {
            // 插槽刷新失败后页面已撤下，单独的小球不能继续让会话获得前台权限。
            chatViewController?.setWorkspaceFocus(nil, animated: false)
        }
        return presented
    }

    private func show(session: AISession, requestedBy binding: SessionUIOperationBinding?) -> Bool {
        let container = makeContainerIfNeeded()
        let page = makePageIfNeeded()
        guard container.attach(to: chatViewController) else {
            container.hidePage()
            return false
        }
        do {
            try page.render(session: session)
        } catch {
            Logger.info("AgentWorkspaceUI", "page \(session.id) failed: \(error.localizedDescription)")
            page.deactivate()
            container.hidePage()
            return false
        }
        guard workspaceBinding(sessionId: session.id)?.isWorkspaceVisible == true,
              currentSession() === session, UIApplication.shared.applicationState == .active,
              binding.map({
                  $0.isCurrent && !Task.isCancelled
              }) != false else {
            page.deactivate()
            container.hidePage()
            return false
        }
        container.showPage(page)
        container.view.layoutIfNeeded()
        page.view.layoutIfNeeded()
        page.setWorkspaceActive(true)
        return true
    }

    func showForBrowsing(_ binding: SessionUIOperationBinding, fullscreen: Bool) throws {
        let session = binding.session
        guard isEnabled else {
            throw AppAgentViewSwitchError.unavailable
        }
        guard hasDisplayableContent(session.displayedWorkspace) else {
            throw AppAgentViewSwitchError.noContent
        }
        if !session.displayedWorkspace.isShown {
            try session.updateWorkspace { data in
                data.isShown = true
            }
        }

        // 从小球直接进入全屏时，先允许当前工作区挂载，避免先展开再收球。
        guard Self.active === self, binding.isCurrent, !Task.isCancelled, let controller = chatViewController else {
            throw AppAgentViewSwitchError.notForeground
        }
        if fullscreen {
            controller.setWorkspaceFocus(.fullscreen, animated: false)
        } else if controller.uiOwner?.displayState == .collapsed {
            controller.uiOwner?.setDisplayState(.expanded, animated: false)
        }
        guard binding.isCurrent, !Task.isCancelled else {
            throw AppAgentViewSwitchError.notForeground
        }
        let presented = render(requestedBy: binding)

        // 插槽和宿主回调可能在渲染中切换会话。旧请求不能收起新会话的输入栏。
        guard Self.active === self, binding.isCurrent, !Task.isCancelled else {
            render()
            throw AppAgentViewSwitchError.notForeground
        }
        guard presented else {
            controller.setWorkspaceFocus(nil, animated: false)
            throw AppAgentViewSwitchError.unavailable
        }
    }

    private func hasDisplayableContent(_ data: SessionWorkspace) -> Bool {
        (data.h5.isShown && !(data.h5.files["index.html"] ?? "").isEmpty)
            || displayableSlotName(in: data) != nil
    }

    func displayableSlotName(in data: SessionWorkspace) -> String? {
        guard extensionsAreEnabled, let name = data.visibleSlots.first(where: { slotNames.contains(data.slotTypes[$0] ?? $0) }) else {
            return nil
        }
        return name
    }

    private func makeContainerIfNeeded() -> AppAgentWorkspaceContainerVC {
        if let container {
            return container
        }
        let made = AppAgentWorkspaceContainerVC()
        container = made
        return made
    }

    var inputBarLift: CGFloat {
        page?.inputBarLift ?? 0
    }

    func inputBarLiftDidChange() {
        guard let chatViewController, chatViewController.workspaceAccessory?.isActive == true else {
            return
        }
        chatViewController.relayoutForHostReservedBottomChange()
    }

    private func makePageIfNeeded() -> AppAgentWorkspacePageVC {
        if let page {
            return page
        }
        let made = AppAgentWorkspacePageVC(toggleButton: chatViewController?.chatPanelView.navigationBar.workspaceButton)
        made.workspace = self
        made.host = host

        if let state = chatViewController?.uiState {
            made.updateOverlayLayout(state)
        }
        page = made
        return made
    }

    /// 功能关闭：收起并释放页面和插槽视图，把容器从会话容器里移除。会话里的数据不动。
    private func shutDown() {
        container?.hidePage()
        chatViewController?.setWorkspaceFocus(nil, animated: false)
        page?.releaseResources()
        disposeSlotViews()
        container?.detach()
        updateAccessory()
        chatViewController?.reportWorkspaceExpansionIfChanged()
    }

    /// AgentUI 永久卸载时在 MainActor 调用；普通 hide 保留懒创建的页面与插槽缓存。
    func tearDown() {
        guard !isTornDown else {
            return
        }
        isTornDown = true
        if Self.active === self {
            Self.active = nil
        }
        shutDown()
        toolInstallationTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        workspaceObserver = nil
        isObserving = false
        if chatViewController?.workspace === self {
            chatViewController?.workspace = nil
            chatViewController?.onWorkspaceTapped = nil
        }
        chatViewController = nil
    }

    // MARK: - 用户操作（不经工具门禁）

    /// 页面的浮动收起按钮，或页面按钮调了宿主动作：把当前会话工作区的「显示」改成关。
    private func collapseFromPage(from origin: ToggleOrigin? = nil) {
        _ = try? currentSession()?.updateWorkspace { workspace in
            workspace.isShown = false
        }
        render(from: origin)
    }

    /// Runs one native page open per foreground binding. The host returns true when the destination is visible.
    public func withHostPageOpening(
        for session: AISession,
        open: (_ isCurrent: @escaping @MainActor () -> Bool) async throws -> Bool
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard let binding = SessionUIOperationBinding.capture(session), binding.isCurrent,
              canAffectHostUI(sessionId: session.id) else {
            throw AppAgentWorkspaceH5Error.invalid("请切回此会话后再打开页面。")
        }
        guard openingHostPageBindingID != binding.id else {
            throw AppAgentWorkspaceH5Error.invalid("正在打开页面，请稍候。")
        }
        openingHostPageBindingID = binding.id
        defer {
            if openingHostPageBindingID == binding.id {
                openingHostPageBindingID = nil
            }
        }
        let opened = try await open {
            binding.isCurrent
        }
        if opened, binding.isCurrent, let controller = chatViewController {
            collapseForHostPage(session: session, controller: controller)
        }
        return opened
    }

    /// 给已经打开的原生页面让出工作区和对话界面。
    @discardableResult
    public func revealHostInterface(for session: AISession) -> Bool {
        guard hasVisibleSessionContent(session: session), let controller = chatViewController,
              let binding = SessionUIOperationBinding.capture(session), binding.isCurrent, !Task.isCancelled else {
            Logger.info("HostUIHandoff", "handoff skipped outside requesting foreground session")
            return false
        }
        collapseForHostPage(session: session, controller: controller)
        return true
    }

    private func collapseForHostPage(session: AISession, controller: AppAgentViewController) {
        session.setWorkspaceVisibilityPreference(false)
        session.setChatPanel(.collapsed)
        AIAgentTurnRecord.$executingRunID.withValue(nil) {
            _ = try? session.updateWorkspace { $0.isShown = false }
        }
        guard let binding = SessionUIOperationBinding.capture(session), binding.isCurrent else {
            return
        }
        render(requestedBy: binding)
        guard binding.isCurrent, !Task.isCancelled else {
            return
        }
        controller.viewIfLoaded?.endEditing(true)
        guard binding.isCurrent, !Task.isCancelled else {
            return
        }
        controller.applySessionChatPanel(.collapsed, animated: false)
        Logger.info("HostUIHandoff", "workspace hidden and chat collapsed")
    }

    /// 同步工作区收放按钮的位置、回复的选中态以及宿主底部预留高度。
    private func updateAccessory(toggleOrigin: ToggleOrigin? = nil) {
        guard let chatViewController, chatViewController.isViewLoaded else {
            return
        }
        let accessory: AppAgentNavigationAccessory?
        if !isTornDown, isEnabled, let session = currentSession(), hasDisplayableContent(session.displayedWorkspace) {
            accessory = AppAgentNavigationAccessory(
                isActive: session.displayedWorkspace.isShown && isShowing(pageId: session.id) && page?.isBound(to: session) == true,
                accessibilityName: Self.accessibilityName
            )
        } else {
            accessory = nil
        }
        // Commit the host inset and layout before resolving the button's destination.
        let layoutDuration = toggleOrigin?.reveal == nil
            ? AppAgentViewController.hostReservedBottomChangeDuration : Self.revealDuration
        chatViewController.setWorkspaceAccessory(accessory, layoutDuration: layoutDuration)
        updateTogglePlacement(from: toggleOrigin)
    }

    private func captureToggleOrigin(_ button: AppAgentPageToggleButton, in root: UIView) -> ToggleOrigin? {
        guard button.window != nil, !button.isHidden, !UIAccessibility.isReduceMotionEnabled,
              let snapshot = button.snapshotView(afterScreenUpdates: false) else {
            return nil
        }
        let frame: CGRect
        if let visibleButton = button.layer.presentation(), let visibleRoot = root.layer.presentation() {
            frame = visibleRoot.convert(visibleButton.bounds, from: visibleButton)
        } else {
            frame = root.convert(button.bounds, from: button)
        }
        return ToggleOrigin(frame: frame, snapshot: snapshot)
    }

    private var isPlacingToggle = false

    /// 实时高度只驱动已可用、已收起的工作区。持久状态和浮动入口仍由 render 管理。
    func followChatPanelToggle() {
        guard !isRendering, chatViewController?.workspaceAccessory?.isActive == false else {
            return
        }
        updateTogglePlacement(followingChatPanel: true)
    }

    private func updateTogglePlacement(from capturedOrigin: ToggleOrigin? = nil, followingChatPanel: Bool = false) {
        guard !isPlacingToggle, let controller = chatViewController, controller.isViewLoaded else {
            return
        }
        isPlacingToggle = true
        defer {
            isPlacingToggle = false
        }

        let navigationBar = controller.chatPanelView.navigationBar
        let inputBar = controller.inputBar
        let button = navigationBar.workspaceButton
        let root = controller.view!
        let progress = controller.chatPanelCoordinator.inputBarHandoffProgress
        let canDockInInput = inputBar.bounds.width >= AppAgentInputBarMetrics.minimumExpandedWidth
        let destination: UIView?
        let floatingPage: AppAgentWorkspacePageVC?
        if !isTornDown, isEnabled, let session = currentSession(),
           workspaceBinding(sessionId: session.id) != nil, hasDisplayableContent(session.displayedWorkspace) {
            floatingPage = isWorkspaceOnScreen && page?.isBound(to: session) == true ? page : nil
            if let floatingPage {
                destination = floatingPage.view
            } else if inputBar.isCollapsed {
                destination = nil
            } else {
                if progress == 1 {
                    destination = canDockInInput ? inputBar : nil
                } else if progress > 0, canDockInInput, !UIAccessibility.isReduceMotionEnabled {
                    destination = root
                } else {
                    destination = navigationBar
                }
            }
        } else {
            floatingPage = nil
            destination = nil
        }
        let crossing = destination === root
        if button.superview === destination {
            if crossing {
                positionToggleDuringHandoff(button, progress: progress, navigationBar: navigationBar, inputBar: inputBar, root: root)
            }
            return
        }

        let wasCrossing = button.superview === root
        let shouldAnimate = !followingChatPanel && !crossing && !wasCrossing && destination != nil
        if let snapshot = toggleMovementSnapshot {
            container?.cancelReveal()
            snapshot.removeFromSuperview()
            toggleMovementSnapshot = nil
        }
        button.alpha = 1
        let origin = shouldAnimate || capturedOrigin?.reveal != nil
            ? capturedOrigin ?? captureToggleOrigin(button, in: root) : nil
        if crossing {
            inputBar.reservesWorkspaceToggleSlot = true
        }
        if button.superview === inputBar {
            inputBar.workspaceToggleButton = nil
        } else {
            button.removeFromSuperview()
        }

        button.setStyle(floatingPage == nil ? .bar : .floating)
        button.accessibilityName = Self.accessibilityName
        button.isHidden = false
        button.isUserInteractionEnabled = !crossing
        button.accessibilityElementsHidden = crossing
        button.setExpanded(floatingPage != nil, animated: false)
        if let floatingPage {
            floatingPage.attachToggleButton()
        } else if destination === inputBar {
            inputBar.workspaceToggleButton = button
        } else if destination === navigationBar {
            navigationBar.addSubview(button)
            navigationBar.setNeedsLayout()
            navigationBar.layoutIfNeeded()
        } else if crossing {
            root.insertSubview(button, aboveSubview: inputBar)
            positionToggleDuringHandoff(button, progress: progress, navigationBar: navigationBar, inputBar: inputBar, root: root)
        }
        if !crossing {
            inputBar.reservesWorkspaceToggleSlot = false
        }
        guard let origin, !button.isHidden else {
            return
        }
        let targetView: UIView = destination == nil ? inputBar : button
        let target = root.convert(targetView.bounds, from: targetView)
        guard origin.reveal != nil || !origin.frame.isApproximatelyEqual(to: target) else {
            return
        }
        animateToggle(origin, toward: target, button: button, in: root)
    }

    private func animateToggle(_ origin: ToggleOrigin, toward target: CGRect, button: AppAgentPageToggleButton, in root: UIView) {
        let snapshot = origin.snapshot
        snapshot.frame = origin.frame
        snapshot.isUserInteractionEnabled = false
        root.addSubview(snapshot)
        toggleMovementSnapshot = snapshot
        button.alpha = 0

        CATransaction.begin()
        CATransaction.setAnimationDuration(origin.reveal == nil ? 0.24 : Self.revealDuration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        let cleanup = origin.reveal.flatMap { reveal in
            container?.animateReveal(reveal, from: origin.frame, to: target, in: root)
        }
        CATransaction.setCompletionBlock { [weak self, weak button, weak snapshot] in
            Task { @MainActor in
                cleanup?()
                if let snapshot, self?.toggleMovementSnapshot === snapshot {
                    self?.toggleMovementSnapshot = nil
                    button?.alpha = 1
                }
                snapshot?.removeFromSuperview()
            }
        }

        let movement = CABasicAnimation(keyPath: "position")
        movement.fromValue = snapshot.center
        movement.toValue = CGPoint(x: target.midX, y: target.midY)
        movement.duration = CATransaction.animationDuration()
        movement.timingFunction = CATransaction.animationTimingFunction()
        snapshot.center = CGPoint(x: target.midX, y: target.midY)
        snapshot.layer.add(movement, forKey: "workspaceTogglePosition")
        CATransaction.commit()
    }

    private func positionToggleDuringHandoff(
        _ button: AppAgentPageToggleButton, progress: CGFloat,
        navigationBar: AppAgentChatPanelNavigationBar, inputBar: AppAgentInputBar, root: UIView
    ) {
        let header = navigationBar.convert(navigationBar.workspaceToggleFrame, to: root)
        let dock = inputBar.convert(inputBar.workspaceToggleFrame, to: root)
        button.bo_setFrame(AppAgentChatPanelContentLayout.interpolate(from: header, to: dock, progress: progress),
                           tolerance: 0.001)
    }

    func buttonState(for message: ChatMessage) -> (enabled: Bool, selected: Bool) {
        guard let session = currentSession(), let turnID = message.turnID, let runID = message.workspaceRunID,
              isEnabled, let record = session.turnRecord(turnID: turnID), record.runID == runID,
              let ref = record.workspaceReference, let content = session.workspaceVersion(ref), hasDisplayableContent(content) else {
            return (false, false)
        }
        let selected = session.selectedWorkspaceRunID == runID
        return (true, selected)
    }

    func selectWorkspaceAnswer(for message: ChatMessage) {
        let state = buttonState(for: message)
        guard state.enabled, !state.selected, let session = currentSession(), hasVisibleSessionContent(session: session),
              let turnID = message.turnID, let runID = message.workspaceRunID,
              session.selectWorkspaceVersion(turnID: turnID, runID: runID) else {
            return
        }
        render()
    }

    private func toggleFromAccessory() {
        guard isEnabled, let controller = chatViewController else {
            return
        }
        let button = controller.chatPanelView.navigationBar.workspaceButton
        var origin = captureToggleOrigin(button, in: controller.view)
        if isWorkspaceOnScreen {
            if origin != nil, let snapshot = container?.captureClosingSnapshot() {
                origin?.reveal = .closing(snapshot)
            }
            collapseFromPage(from: origin)
            return
        }
        origin?.reveal = .opening
        _ = try? currentSession()?.updateWorkspace { workspace in
            workspace.isShown = true
        }
        render(from: origin)
    }

    // MARK: - 生命周期

    private func startObservingIfNeeded() {
        guard !isObserving else {
            return
        }
        isObserving = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleMemoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        let token = center.addObserver(forName: AISession.workspaceDidChangeNotification, object: nil, queue: nil) { [weak self] note in
            guard let session = note.object as? AISession else {
                return
            }
            Task { @MainActor [weak self, weak session] in
                guard let session else {
                    return
                }
                AIAgentTurnRecord.$executingRunID.withValue(nil) {
                    self?.workspaceDidChange(session: session)
                }
            }
        }
        workspaceObserver = WorkspaceNotificationObservation(token)
    }

    /// 只有当前会话的数据变化才刷新界面；后台会话的改动等切过去时再生效。
    private func workspaceDidChange(session: AISession) {
        guard currentSession() === session else {
            return
        }
        render()
    }

    @objc private func handleMemoryWarning() {
        guard container?.currentChild == nil || UIApplication.shared.applicationState == .background else {
            return
        }
        container?.hidePage()
        page?.releaseResources()
        disposeSlotViews()
    }

    deinit {
        toolInstallationTask?.cancel()
        let retired = WorkspaceRetiredResources(container: container, page: page, slots: Array(slotViews.values))
        NotificationCenter.default.removeObserver(self)
        Task { @MainActor in
            retired.dispose()
        }
    }
}

#endif
