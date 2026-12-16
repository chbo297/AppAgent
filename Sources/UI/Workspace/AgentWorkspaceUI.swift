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

    /// 上一次报给对话界面的工作区展开状态；变了才让对话界面同步会话的绑定状态。
    private var reportedExpanded = false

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
            let report = try await AppAgentWorkspaceVerifier.run(workspace: snapshot, layout: layout, steps: steps)
            guard session.workspace == snapshot else {
                throw AppAgentWorkspaceH5Error.invalid("Workspace changed during verification; rerun on the latest page")
            }
            return report
        }
        AppAgentWorkspaceTool.switchView = { target, session in
            guard session.isEditingDisplayedWorkspace, let ui = AgentUI.foreground else {
                throw AppAgentViewSwitchError.notForeground
            }
            try ui.switchView(to: target, for: session)
        }
        // screenshot target=workspace 同理：只截正在前台的那个会话的工作区。
        ScreenshotTool.prepareWorkspaceCapture = { session in
            AgentWorkspaceUI.active?.prepareCapture(session: session)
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
        for name in Array(slotViews.keys) where !slotNames.contains(name) {
            if page?.slotName == name {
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
            var hostGuide = agent.workspaceToolOverride?.hostGuide ?? agent.allSessions.lazy.compactMap { session in
                session.tool(AppAgentWorkspaceTool.self)?.hostGuide
            }.first
            if hostGuide == nil {
                let registeredTools = await agent.toolCentral.resolveTools()
                guard !self.isTornDown, !Task.isCancelled, self.chatViewController?.agent === agent else {
                    return
                }
                hostGuide = (registeredTools["workspace"] as? AppAgentWorkspaceTool)?.hostGuide
            }

            // 完整不可变快照限定到 agent，禁止回写可能共享的 ToolCentral.default。
            agent.workspaceToolOverride = AppAgentWorkspaceTool(slots: self.workspaceSlots, hostGuide: hostGuide)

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

    /// 当前会话的工作区处于展开状态：会话要显示工作区、有可显示的内容、工作区功能开着。
    /// 只看会话数据和开关，不看对话面板是否收成小球；界面隐藏时表示下次显示时的样子。
    /// 用户点收起按钮、顶栏开关或模型 `workspace hide` 才会变成 false。
    var isExpanded: Bool {
        guard !isTornDown, isEnabled, let session = currentSession() else {
            return false
        }
        return session.displayedWorkspace.isShown && hasDisplayableContent(session.displayedWorkspace)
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
        guard UIApplication.shared.applicationState == .active, let binding = presentationBinding(sessionId: sessionId) else {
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
              page.slotName == name else {
            return nil
        }
        container.view.layoutIfNeeded()
        page.view.layoutIfNeeded()
        return page.slotView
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

    private func prepareCapture(session: AISession) -> ScreenshotTool.WorkspaceCapture? {
        guard let page else {
            return nil
        }
        return page.prepareCapture { [weak self, weak page] in
            guard let self, let page, self.presentationBinding(sessionId: session.id)?.isWorkspaceVisible == true else {
                return false
            }
            return !self.isRendering && self.page === page && self.container?.currentChild === page
                && self.isWorkspaceOnScreen && self.currentSession() === session
                && UIApplication.shared.applicationState == .active && session.isEditingDisplayedWorkspace
                && page.isBound(to: session)
        }
    }

    private func isShowing(pageId: String) -> Bool {
        Self.active === self && isExpanded && isWorkspaceOnScreen && page?.pageId == pageId
    }

    /// 当前显示的 AgentUI 持有这个会话时返回绑定。App 暂时失活仍保留页面。
    /// 状态由对话界面统一给出（`AppAgentViewController.uiBinding`），这里不另记一份。
    private func presentationBinding(sessionId: String) -> SessionUIBinding? {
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
        if state.reason == .chatPanelHeightPan {
            return
        }
        // 界面显隐、旋转等变化统一按当前状态重新对齐。
        render()
    }

    var isBrowsingWorkspace: Bool {
        chatViewController?.chatPanelContainer.isHidden == true && isWorkspaceOnScreen
    }

    func scheduleProgressRefresh() {
        page?.scheduleProgressRefresh()
    }

    func progress(for session: AISession, runID: UUID) -> AppAgentWorkspaceProgress? {
        guard chatViewController?.currentSession === session, session.selectedWorkspaceRunID == runID,
              let record = session.turnRecord(turnID: session.currentTurnID),
              record.runID == runID, !record.isFinished else {
            return nil
        }
        var activity = AppAgentActivityTimeline(startedAt: record.startedAt)
        if let live = session.uiState.runActivity, live.runID == runID,
           live.turnID == record.turnID, live.startedAt == record.startedAt {
            activity = AppAgentActivityTimeline(activity: live)
        }
        ChatMessageAssembler.apply(record, to: &activity)
        return AppAgentWorkspaceProgress(activity: activity, text: session.uiState.streamingText)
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

    func sharedSlotView(named name: String) throws -> any AppAgentWorkspaceSlotView {
        guard extensionsAreEnabled, slotNames.contains(name), let host else {
            throw AppAgentWorkspaceH5Error.invalid("no enabled workspace extension provides slot \(name)")
        }
        if let made = slotViews[name] {
            return made
        }
        let made = try host.makeWorkspaceSlotView(named: name)
        slotViews[name] = made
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
    private func render(requestedBy request: SessionUIOperationBinding? = nil) -> Bool {
        guard !isTornDown, !isRendering else {
            return false
        }
        if let request, !request.isCurrent || Task.isCancelled {
            return false
        }
        isRendering = true
        defer {
            updateAccessory()
            reportExpansionIfChanged()
            isRendering = false
        }
        // 整体展示状态与会话开关共同决定工作区是否可见。
        let expanded = isExpanded
        let selected = currentSession()
        let presentation = selected.flatMap { presentationBinding(sessionId: $0.id) }
        if let request, !request.isCurrent || Task.isCancelled {
            return false
        }
        guard expanded, let session = selected, let binding = presentation, binding.isWorkspaceExpanded else {
            container?.hidePage()
            if chatViewController?.chatPanelContainer.isHidden == true {
                chatViewController?.restoreChatPanelIfHidden()
                chatViewController?.notifyUIStateChangeIfNeeded(reason: .workspace)
            }
            return false
        }
        guard binding.isReadyForUI, UIApplication.shared.applicationState == .active else {
            if let mounted = container?.currentChild, mounted.isBound(to: session) {
                mounted.suspendInteraction()
            } else {
                container?.hidePage()
            }
            return false
        }
        return show(session: session, requestedBy: request)
    }

    /// 展开状态变了就让对话界面同步会话的绑定状态（`AISession.uiBinding`）并报给宿主。
    private func reportExpansionIfChanged() {
        let expanded = isExpanded
        guard expanded != reportedExpanded else {
            return
        }
        reportedExpanded = expanded
        chatViewController?.workspaceExpansionDidChange()
    }

    private func show(session: AISession, requestedBy request: SessionUIOperationBinding?) -> Bool {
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
        guard presentationBinding(sessionId: session.id)?.isWorkspaceVisible == true, isExpanded,
              currentSession() === session, UIApplication.shared.applicationState == .active,
              request.map({ $0.isCurrent && !Task.isCancelled }) != false else {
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

    func showForBrowsing(_ binding: SessionUIOperationBinding) throws {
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

        guard Self.active === self, binding.isCurrent, !Task.isCancelled else {
            throw AppAgentViewSwitchError.notForeground
        }
        if chatViewController?.uiOwner?.displayState == .collapsed {
            chatViewController?.uiOwner?.setDisplayState(.expanded, animated: false)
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
            throw AppAgentViewSwitchError.unavailable
        }
    }

    private func hasDisplayableContent(_ data: SessionWorkspace) -> Bool {
        (data.h5.isShown && !(data.h5.files["index.html"] ?? "").isEmpty)
            || displayableSlotName(in: data) != nil
    }

    func displayableSlotName(in data: SessionWorkspace) -> String? {
        guard extensionsAreEnabled, let name = data.shownSlot, slotNames.contains(name) else {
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

    private func makePageIfNeeded() -> AppAgentWorkspacePageVC {
        if let page {
            return page
        }
        let made = AppAgentWorkspacePageVC()
        made.workspace = self
        made.host = host

        made.onCollapse = { [weak self] in
            self?.collapseFromPage()
        }
        if let state = chatViewController?.uiState {
            made.updateOverlayLayout(state)
        }
        page = made
        return made
    }

    /// 功能关闭：收起并释放页面和插槽视图，把容器从会话容器里移除。会话里的数据不动。
    private func shutDown() {
        container?.hidePage()
        page?.releaseResources()
        disposeSlotViews()
        container?.detach()
        updateAccessory()
        reportExpansionIfChanged()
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
    private func collapseFromPage() {
        _ = try? currentSession()?.updateWorkspace { workspace in
            workspace.isShown = false
        }
        render()
    }

    /// 宿主受理了会打开页面的动作，给原生页面让出工作区和对话界面。
    @discardableResult
    public func revealHostInterface(for session: AISession) -> Bool {
        guard hasVisibleSessionContent(session: session), let controller = chatViewController,
              let binding = SessionUIOperationBinding.capture(session), binding.isCurrent, !Task.isCancelled else {
            Logger.info("HostUIHandoff", "handoff skipped outside requesting foreground session")
            return false
        }
        session.setWorkspaceVisibilityPreference(false)
        AIAgentTurnRecord.$executingRunID.withValue(nil) {
            _ = try? session.updateWorkspace { $0.isShown = false }
        }
        session.setChatPanel(.collapsed)
        render(requestedBy: binding)
        guard binding.isCurrent, !Task.isCancelled else { return false }
        controller.viewIfLoaded?.endEditing(true)
        guard binding.isCurrent, !Task.isCancelled else { return false }
        controller.applySessionChatPanel(.collapsed, animated: false)
        Logger.info("HostUIHandoff", "workspace hidden and chat collapsed")
        return true
    }

    /// 顶栏开关：当前会话的工作区有内容时才出现，亮暗表示是否显示。
    func updateAccessory() {
        guard let chatViewController, chatViewController.isViewLoaded else {
            return
        }
        guard !isTornDown, isEnabled, let session = currentSession(), hasDisplayableContent(session.displayedWorkspace) else {
            chatViewController.workspaceAccessory = nil
            return
        }
        chatViewController.workspaceAccessory = AppAgentNavigationAccessory(
            isActive: session.displayedWorkspace.isShown && isShowing(pageId: session.id) && page?.isBound(to: session) == true,
            accessibilityName: Self.accessibilityName
        )
    }

    func buttonState(for message: ChatMessage) -> (enabled: Bool, selected: Bool) {
        guard let session = currentSession(), let turnID = message.turnID, let runID = message.workspaceRunID,
              isEnabled, let record = session.turnRecord(turnID: turnID), record.runID == runID,
              let content = record.workspacePresentation, hasDisplayableContent(content) else {
            return (false, false)
        }
        let selected = session.selectedWorkspaceRunID == runID && session.displayedWorkspace.isShown
            && isShowing(pageId: session.id) && page?.isBound(to: session) == true
        return (true, selected)
    }

    func togglePresentation(for message: ChatMessage) {
        let state = buttonState(for: message)
        guard state.enabled, let session = currentSession(), hasVisibleSessionContent(session: session),
              let turnID = message.turnID, let runID = message.workspaceRunID,
              session.toggleWorkspacePresentation(turnID: turnID, runID: runID, isSelected: state.selected) else {
            return
        }
        render()
    }

    private func toggleFromAccessory() {
        guard isEnabled else {
            return
        }
        _ = try? currentSession()?.updateWorkspace { workspace in
            workspace.isShown.toggle()
        }
        render()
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
