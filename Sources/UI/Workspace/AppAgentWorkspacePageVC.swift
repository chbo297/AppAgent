//
//  AppAgentWorkspacePageVC.swift
//  AppAgent — 工作区页面：H5 在上，需要时下面垫宿主的插槽视图
//
//  只由 `AgentWorkspaceUI` 延迟创建和驱动，宿主不直接接触。
//

#if canImport(UIKit)
import UIKit
import WebKit

private final class AppAgentWorkspaceWebView: AppAgentWorkspaceGlassWebView {
    var touchPolicy = AppAgentWorkspaceUIPolicy()
    var touchPolicyActive = false
    var slotClip = CGRect.zero
    var firstRejectedAt: TimeInterval?
    var occlusions: [CGRect] = []

    /// 最近一次被接受的上报来自哪种模式：auto（脚本自动测量）或 manual（页面 setTouchRegions）。
    var touchMode = "none"
    private var lastLoggedTouch: TimeInterval = -1

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let passes = touchPolicyActive && hasSlot && slotClip.contains(point)
            && touchPolicy.resolve(.touch(point: point, size: bounds.size, occlusions: occlusions)) == .slot

        // 每次触摸只记一条，进诊断包的运行日志：拖不动插槽视图时先看触摸给了谁。
        if hasSlot, let event, event.type == .touches, event.timestamp != lastLoggedTouch {
            lastLoggedTouch = event.timestamp
            Logger.info("AppAgentWorkspace", "touch (\(Int(point.x)),\(Int(point.y))) -> \(passes ? "slot" : "web"), "
                + "policyActive=\(touchPolicyActive) regions=\(touchPolicy.regions.count) polygons=\(touchPolicy.polygons.count) "
                + "blocks=\(touchPolicy.blocks.count)")
        }
        if passes {
            // UIKit 在 touch began 时确定接收者；后续区域更新不改派已开始的手势。
            // canvas 仍接住未被插槽视图命中的事件，不会继续落到宿主页面。
            return nil
        }
        return super.hitTest(point, with: event)
    }

    func invalidateTouchPolicy() {
        invalidateGlassInteraction()
        touchPolicy.invalidate(size: bounds.size)
        touchPolicyActive = false
    }
}

private final class AppAgentWorkspaceBridgeHandler: NSObject, WKScriptMessageHandler {
    weak var owner: AppAgentWorkspacePageVC?

    init(owner: AppAgentWorkspacePageVC) {
        self.owner = owner
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        owner?.receiveBridgeMessage(message)
    }
}

/// 工作区页面：每个 AgentUI 保留一个，哪个会话在前台就按哪个会话的数据显示。
/// 上层 H5、下层宿主的插槽视图，两层按数据各自显示或隐藏。只由 `AgentWorkspaceUI` 驱动。
final class AppAgentWorkspacePageVC: UIViewController, WKNavigationDelegate {

    /// 页面绑定的数据所有者；隐藏不解除，文档被替换或释放后不再接收旧来源。
    private var session: AISession?
    private var boundWorkspaceRunID: UUID?
    private var boundWorkspaceID: UUID?
    private var pageData: [String: String] = [:]
    private var pageGeneration = UUID().uuidString
    var pageId: String? {
        session?.id
    }

    func belongs(to session: AISession) -> Bool {
        self.session === session
    }

    func isBound(to session: AISession?) -> Bool {
        guard let session else {
            return false
        }
        return belongs(to: session) && boundWorkspaceRunID == session.selectedWorkspaceRunID
    }

    weak var host: AppAgentWorkspaceHost?
    weak var workspace: AgentWorkspaceUI?

    /// 插槽视图：有插槽显示时才挂在本页，页面隐藏时摘下（每个 AgentUI 每个插槽名一个视图）。
    private(set) var slotView: (any AppAgentWorkspaceSlotView)?

    /// 挂着的插槽名。
    private(set) var slotName: String?

    /// 插槽视图当前绑定的页面；和 `pageId` 不同时要重新 bind。
    private var lastSlotDescriptor: AppAgentWorkspaceSlot?
    private var slotChannel: AppAgentWorkspaceSlotChannel?
    private var slotTypes: [String: String] = [:]
    private var extraSlots: [String: (view: any AppAgentWorkspaceSlotView, channel: AppAgentWorkspaceSlotChannel)] = [:]
    private var sharedFields: [String: String] = [:]
    private var slotData: [String: String] = [:]
    private let nativeLayout = WorkspaceCanvasLayout()

    func mountedView(_ id: String) -> (any AppAgentWorkspaceSlotView)? {
        id == slotName ? slotView : extraSlots[id]?.view
    }

    private func channel(_ id: String) -> AppAgentWorkspaceSlotChannel? {
        id == slotName ? slotChannel : extraSlots[id]?.channel
    }

    private func descriptor(_ id: String) -> AppAgentWorkspaceSlot? {
        workspace?.workspaceSlots.first { $0.name == (slotTypes[id] ?? id) }
    }

    private var endpoints: [String: Any] {
        var result = [String: Any]()
        for id in Array(extraSlots.keys) + [slotName].compactMap({$0}) {
            guard let descriptor = descriptor(id), let channel = channel(id) else { continue }
            result[id] = ["commands": descriptor.commands, "events": descriptor.events, "binding": channel.id] as [String: Any]
        }
        return result
    }
    private var slotSession: AISession?
    private var boundSlotContent: [String: String] = [:]
    private var boundSlotState: [String: String] = [:]
    // Shared views can be rebound or reloaded before an in-flight capture resumes.
    private var captureRevision = 0

    private let toggleButton: AppAgentPageToggleButton
    private let ownsToggleButton: Bool
    private let toggleBackdrop = UIVisualEffectView(effect: nil)
    let canvas = UIView()
    private var webView: AppAgentWorkspaceWebView?
    private var schemeHandler: AppAgentWorkspaceSchemeHandler?
    private var bridgeHandler: AppAgentWorkspaceBridgeHandler?
    private var content: AppAgentWorkspaceH5Content?
    private var renderedSource: RenderSource?

    /// 页面眼里的状态：页面自己写的先记在这里，回写的数据再到达时不重复通知页面。
    private var pageState: [String: String] = [:]
    private var activationRevision = 0
    private var isWorkspaceActive = false
    private var hasPainted = false
    private(set) var isPageReady = false {
        didSet {
            if !isPageReady {
                inputBarLift = 0
            }
        }
    }
    private(set) var inputBarLift: CGFloat = 0 {
        didSet {
            if oldValue != inputBarLift {
                workspace?.inputBarLiftDidChange()
            }
        }
    }

    /// 正在执行的页面动作；同一时间只跑一个。token 区分新旧动作，超时或宿主返回时只认当前这个。
    private var actionInFlight = false
    private var actionToken = 0
    private var cancelConfirmation: (() -> Void)?
    private var keyboardFrame: CGRect = .null
    private var lastSafeAreaInsets = UIEdgeInsets.zero

    /// 最近一次告诉插槽视图的安全区；换了插槽视图时清空，保证新视图至少收到一次。
    private var slotSafeAreaInsets: UIEdgeInsets?
    private let slotContainer = UIView()
    private var slotLayout: WorkspaceSlotLayout?
    private var slotRevision = 0
    private var sheetPosition: AppAgentWorkspaceSheetPosition?
    private var sheetReported = false
    private var reportedSheets: [ObjectIdentifier: AppAgentWorkspaceSheetPosition?] = [:]

    /// 最近一次加载的结果和页面脚本报的错，给模型 `read` 看。
    private(set) var loadFailure: String?
    private(set) var scriptErrors: [String] = []

    init(toggleButton: AppAgentPageToggleButton? = nil) {
        self.toggleButton = toggleButton ?? AppAgentPageToggleButton(style: .floating, showsBackground: false)
        ownsToggleButton = toggleButton == nil
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        canvas.backgroundColor = .systemBackground
        canvas.clipsToBounds = true
        canvas.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(canvas)
        view.addSubview(progressView)

        if ownsToggleButton {
            toggleButton.setExpanded(true, animated: false)
            toggleButton.accessibilityName = "工作区页面"
            view.addSubview(toggleButton)
            attachToggleBackdrop(animated: false)
        }

        // 画布铺满整页：H5 背景和插槽视图都可以画到状态栏、刘海和输入栏下面；
        // 安全区（系统边缘）交给 H5 和插槽各自避让。
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: view.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                               name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
    }

    private var overlayState: AppAgentUIState?
    private let progressView = AppAgentWorkspaceProgressView()
    private var isProgressRefreshScheduled = false

    func refreshProgress(coalescing: Bool = false) {
        // Keep the last frame while suspended. Re-read the active binding on resume.
        guard isWorkspaceActive else {
            return
        }
        guard workspace?.isBrowsingWorkspace == true else {
            progressView.display(nil)
            return
        }
        if coalescing, !progressView.isHidden {
            guard !isProgressRefreshScheduled else {
                return
            }
            isProgressRefreshScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.isProgressRefreshScheduled = false
                self?.refreshProgress()
            }
            return
        }
        prepareProgressForBrowsing()
    }

    func prepareProgressForBrowsing() {
        guard isWorkspaceActive, let session, let boundWorkspaceRunID else {
            progressView.display(nil)
            return
        }
        progressView.display(workspace?.progress(for: session, runID: boundWorkspaceRunID))
    }

    private func layoutProgress() {
        guard !progressView.isHidden else {
            return
        }
        var obstacles = (overlayState?.areas ?? []).filter {
            $0.opacity > 0.1
        }.map {
            view.convert($0.frame, from: view.window)
        }
        if toggleButton.superview === view, !toggleButton.isHidden {
            obstacles.append(view.convert(toggleButton.touchBounds, from: toggleButton))
        }
        progressView.place(in: view.safeAreaLayoutGuide.layoutFrame, avoiding: obstacles)
    }

    func updateOverlayLayout(_ state: AppAgentUIState) {
        let modeChanged = overlayState?.isInputBarCollapsed != state.isInputBarCollapsed
        if isWorkspaceActive, modeChanged || state.reason == .workspace || state.reason == .chatPanelHeightPan {
            refreshProgress()
        }
        guard modeChanged || overlayState?.areas != state.areas else {
            return
        }
        overlayState = state
        layoutProgress()
        if isWorkspaceActive {
            syncLayoutToWebView()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if toggleButton.superview === view {
            toggleButton.layoutFloatingPosition()
        }
        layoutProgress()
        layoutSlotView()
        guard let webView else {
            return
        }
        // 旋转、分屏、横屏左右刘海、输入栏长高都会走到这里：尺寸或安全区一变就重报布局（含 insets）。
        if webView.bounds.size != webView.touchPolicy.nativeSize || lastSafeAreaInsets != view.safeAreaInsets {
            lastSafeAreaInsets = view.safeAreaInsets
            invalidateLayout()
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    func attachToggleButton() {
        view.addSubview(toggleButton)
        toggleButton.bounds.size = toggleButton.intrinsicContentSize
        bindTogglePosition()
        attachToggleBackdrop(animated: view.window != nil)
        invalidateLayout()
    }

    private func attachToggleBackdrop(animated: Bool) {
        toggleBackdrop.isUserInteractionEnabled = false
        toggleBackdrop.clipsToBounds = true
        toggleBackdrop.frame = toggleButton.frame
        let radius = AppAgentPageToggleButton.visualSize / 2
        toggleBackdrop.layer.cornerRadius = radius
        toggleBackdrop.contentView.layer.cornerRadius = radius
        toggleBackdrop.contentView.layer.borderWidth = 1 / max(UIScreen.main.scale, 1)
        updateToggleBackdropBorder()

        toggleBackdrop.effect = nil
        toggleBackdrop.contentView.alpha = 0
        view.insertSubview(toggleBackdrop, belowSubview: toggleButton)
        toggleButton.onFloatingMove = { [weak self] center in
            self?.toggleBackdrop.center = center
            self?.layoutProgress()
        }
        setToggleBackdropVisible(true, animated: animated)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateToggleBackdropBorder()
    }

    private func updateToggleBackdropBorder() {
        toggleBackdrop.contentView.layer.borderColor = AppAgentAppearance.inputBarBorder
            .resolvedColor(with: traitCollection).cgColor
    }

    /// Move only the decoration above the departing page so it can fade after the page is removed.
    func fadeOutToggleBackdrop(above departingView: UIView) {
        guard toggleBackdrop.superview === view, view.window != nil, !UIAccessibility.isReduceMotionEnabled,
              let host = departingView.superview else {
            return
        }
        let frame = host.convert(toggleBackdrop.bounds, from: toggleBackdrop)
        host.insertSubview(toggleBackdrop, aboveSubview: departingView)
        toggleBackdrop.frame = frame
        setToggleBackdropVisible(false, animated: true) { [weak backdrop = toggleBackdrop, weak host] finished in
            if finished, let host, backdrop?.superview === host {
                backdrop?.removeFromSuperview()
            }
        }
    }

    private func setToggleBackdropVisible(_ visible: Bool, animated: Bool, completion: ((Bool) -> Void)? = nil) {
        let fadeDuration: TimeInterval = visible ? 0.16 : 0.24
        let duration = animated && !UIAccessibility.isReduceMotionEnabled ? fadeDuration : 0
        let updateBackdrop = {
            self.toggleBackdrop.effect = visible ? UIBlurEffect(style: .systemThinMaterial) : nil
            self.toggleBackdrop.contentView.alpha = visible ? 1 : 0
        }
        UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                       animations: updateBackdrop, completion: completion)
    }

    private func bindTogglePosition() {
        guard let session else {
            return
        }
        toggleButton.bindFloatingPosition(session.workspaceWindowContents().0.togglePosition) { [weak session] position in
            try session?.updateWorkspace { workspace in
                workspace.togglePosition = position
            }
        }
    }

    /// 插槽视图不用约束，跟随 canvas 显式写 frame：有的宿主视图只在 `setFrame:` 里重建绘制面。
    /// Auto Layout 走 setBounds/setCenter 不会触发，视图会停在创建时的尺寸。
    private func layoutSlotView() {
        if nativeLayout.isConfigured {
            nativeLayout.layout()
            reportNativeSheet()
            return
        }
        webView?.frame = canvas.bounds
        for slot in extraSlots.values { slot.view.view.frame = canvas.bounds }
        guard let slotView else { return }
        canvas.layoutIfNeeded()
        let layout = slotLayout ?? .full(canvas.bounds)
        let target = layout.frame
        let clip = layout.clip.intersection(canvas.bounds)
        canvas.backgroundColor = slotView.preloadsInWindow && slotLayout == nil ? .clear : .systemBackground
        webView?.slotClip = clip
        slotContainer.isHidden = clip.isEmpty
        guard !clip.isEmpty else {

            // Keep the drawing surface intact, but tell the host the entire viewport is clipped.
            let height = slotView.view.bounds.height
            let covered = UIEdgeInsets(top: height, left: 0, bottom: 0, right: 0)
            if height > 0, slotSafeAreaInsets != covered {
                slotSafeAreaInsets = covered
                slotView.safeAreaDidChange(covered)
            }
            return
        }

        // Keep canvas coordinates in the clipping container. The host owns its visibility.
        slotContainer.frame = clip
        slotContainer.bounds = clip
        let changed = slotView.view.frame != target
        if changed {
            slotView.view.frame = target
        }

        // 先给新尺寸再给安全区：宿主按安全区调视野时拿到的已经是旋转 / 改尺寸后的视图大小。
        let safe = canvas.bounds.inset(by: view.safeAreaInsets)
        let insets = UIEdgeInsets(
            top: min(target.height, max(clip.minY, safe.minY) - target.minY),
            left: min(target.width, max(clip.minX, safe.minX) - target.minX),
            bottom: min(target.height, target.maxY - min(clip.maxY, safe.maxY)),
            right: min(target.width, target.maxX - min(clip.maxX, safe.maxX))
        )
        if changed || slotSafeAreaInsets != insets {
            slotSafeAreaInsets = insets
            slotView.safeAreaDidChange(insets)
            if sheetReported {
                deliverSheetPosition(changedByUser: false)
            }
        }
    }

    /// 当前 Session 是唯一数据源。隐藏或后台写入不依赖本页面；重新绑定时读最新数据。
    func render(session: AISession) throws {
        loadViewIfNeeded()
        defer {
            refreshProgress()
        }
        let (data, runID, workspaceID, generation) = session.workspaceWindowContents()
        let pageChanged = session !== self.session || boundWorkspaceID != workspaceID
        let bindingChanged = pageChanged || boundWorkspaceRunID != runID || pageGeneration != generation.uuidString
        if bindingChanged {
            captureRevision &+= 1
            activationRevision &+= 1
            pageGeneration = generation.uuidString
            cancelConfirmation?()
            actionToken &+= 1
            actionInFlight = false
            detachSlotView()
            if pageChanged { releaseWebView() }
            self.session = session
            boundWorkspaceID = workspaceID
            boundWorkspaceRunID = runID
        }
        if toggleButton.superview === view, pageChanged || toggleButton.floatingPosition != data.togglePosition {
            bindTogglePosition()
        }
        let shownSlot = workspace?.displayableSlotName(in: data)
        let previousSlot = slotChannel?.id
        let source = RenderSource(workspace: data, fallbackTitle: session.title, hasSlot: shownSlot != nil)

        // 会话数据改的时候已整体校验过；只是状态变了（页面 setState、插槽回写）时文件没动，
        // 沿用上次的内容，不重新整份校验和复制。
        let next: AppAgentWorkspaceH5Content
        if let content, source == renderedSource {
            next = content
        } else {
            next = try AppAgentWorkspaceH5Content(workspace: data, fallbackTitle: session.title, hasSlot: shownSlot != nil)
        }
        if nativeLayout.isConfigured && data.layout.isEmpty { nativeLayout.reset() }
        if slotTypes != data.slotTypes { detachSlotView() }
        slotTypes = data.slotTypes
        let inputsChanged = sharedFields != data.shared || slotData != data.data
        if let name = shownSlot {
            try attachSlotView(named: name, inputsChanged: inputsChanged, content: data.slots[name]?.content ?? [:], state: data.slots[name]?.state ?? [:])
        } else if slotView != nil {
            detachSlotView()
        }
        let extras = data.visibleSlots.filter { $0 != shownSlot && descriptor($0) != nil && shownSlot != nil }
        let oldIDs = Set(extraSlots.keys)
        for id in oldIDs.subtracting(extras) { detachExtra(id) }
        for id in extras {
            guard let workspace else { continue }
            if extraSlots[id] == nil {
                let slot = try workspace.sharedSlotView(named: id, type: slotTypes[id])
                let channel = AppAgentWorkspaceSlotChannel()
                channel.receive = { [weak self] name, payload, event in
                    self?.publishSlotEvent(name, payload: payload, modelEvent: event, from: id)
                }
                captureRevision &+= 1
                extraSlots[id] = (slot, channel)
                canvas.insertSubview(slot.view, at: 0)
            }
            guard let mount = extraSlots[id] else { continue }
            do {
                try mount.view.bind(WorkspaceSlotContext(id: id, session: session, channel: mount.channel))
            } catch {
                detachExtra(id)
                throw error
            }
            if !oldIDs.contains(id) {
                (mount.view as? any AppAgentWorkspaceInteractiveSlot)?.connect(mount.channel)
                mount.view.workspaceActivityDidChange(isActive: isWorkspaceActive)
            }
        }
        sharedFields = data.shared
        slotData = data.data
        defer { configureLayout(data) }
        let showsH5 = data.h5.isShown && !next.html.isEmpty
        if !showsH5 {
            if webView != nil {
                (slotView as? any AppAgentWorkspaceSheetSlot)?.workspaceSheetLayoutWillChange()
            }
            releaseWebView()
            if data.layout.isEmpty {
                layoutSlotView()
                (slotView as? any AppAgentWorkspaceSheetSlot)?.workspaceSheetDidChange(nil)
            } else if content != nil {
                sheetReported = false
            }
            content = nil
            return
        }
        if pageChanged || webView == nil || !next.rendersSameDocument(as: content) {
            (slotView as? any AppAgentWorkspaceSheetSlot)?.workspaceSheetLayoutWillChange()
            sheetReported = false
            try loadWebView(next, workspace: data)
        } else {
            content = next
            if bindingChanged || inputsChanged || data.h5.state != pageState || data.boundData(for: "aa_h5") != pageData {
                pushState(data)
            }
        }
        if previousSlot != slotChannel?.id || oldIDs != Set(extras) || lastSlotDescriptor != boundDescriptor {
            lastSlotDescriptor = boundDescriptor
            syncLayoutToWebView()
        }
        renderedSource = source
    }

    /// 决定页面内容的那几项输入；和上次相同就沿用 `content`。
    private struct RenderSource: Equatable {
        let title: String
        let fallbackTitle: String
        let hasSlot: Bool
        let files: [String: String]

        init(workspace: SessionWorkspace, fallbackTitle: String, hasSlot: Bool) {
            title = workspace.title
            self.fallbackTitle = fallbackTitle
            self.hasSlot = hasSlot
            files = workspace.h5.files
        }
    }

    private func loadWebView(_ next: AppAgentWorkspaceH5Content, workspace: SessionWorkspace) throws {
        let state = workspace.h5.state
        pageData = workspace.boundData(for: "aa_h5")
        Logger.debug("Workspace", "pageMetrics phase=load uptimeMs=\(Int(ProcessInfo.processInfo.systemUptime * 1000))")
        releaseWebView()
        captureRevision &+= 1
        content = next
        pageState = state
        loadFailure = nil
        scriptErrors = []
        let handler = AppAgentWorkspaceSchemeHandler(content: next, remoteImages: host?.workspaceAllowsRemoteImages == true)
        let bridge = AppAgentWorkspaceBridgeHandler(owner: self)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(handler, forURLScheme: AppAgentWorkspaceSchemeHandler.scheme)
        let images = AppAgentWorkspaceImageSchemeHandler { [weak self] name in
            guard let host = self?.host, host.workspaceIsEnabled() else {
                return nil
            }
            return await host.workspacePNG(named: name)
        }
        configuration.setURLSchemeHandler(images, forURLScheme: AppAgentWorkspaceImageSchemeHandler.scheme)
        configuration.userContentController.add(bridge, name: AppAgentWorkspaceBridgeScript.messageHandlerName)
        configuration.userContentController.addUserScript(WKUserScript(
            source: try AppAgentWorkspaceBridgeScript.source(documentID: handler.documentID, state: state, data: pageData, generation: pageGeneration, shared: workspace.shared),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        if let host, host.workspaceIsEnabled() {
            for script in host.workspaceDocumentScripts() {
                configuration.userContentController.addUserScript(WKUserScript(
                    source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true
                ))
            }
        }
        let webView = AppAgentWorkspaceWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.backgroundColor = .clear
        webView.isOpaque = false
        webView.scrollView.backgroundColor = .clear

        // 保持滚动视图默认的安全区调整：WKWebView 只在这种模式下把自身 safeAreaInsets
        // 交给页面的 env(safe-area-inset-*)；页面声明了 viewport-fit=cover，视口仍是整页、不加滚动偏移。

        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.hasSlot = next.hasSlot
        webView.isUserInteractionEnabled = isWorkspaceActive
        canvas.addSubview(webView)
        webView.frame = canvas.bounds
        self.webView = webView
        if boundDescriptor?.supportsDOMAnchor == true {
            slotLayout = .pending
        }
        layoutSlotView()
        schemeHandler = handler
        bridgeHandler = bridge
        webView.load(URLRequest(url: handler.documentURL))
    }

    private func pushState(_ workspace: SessionWorkspace) {
        guard isPageReady, let webView else { return }
        let state = workspace.h5.state
        var arguments: [String: Any] = ["state": state, "token": pageGeneration, "fields": workspace.shared]
        let changed = workspace.boundData(for: "aa_h5") != pageData
        if changed { arguments["values"] = workspace.boundData(for: "aa_h5") }
        let values = changed ? "values" : "undefined"
        webView.callAsyncJavaScript("window.__appAgentWorkspaceState(state, \(values), token, fields)",
                                    arguments: arguments, in: nil, in: .page, completionHandler: nil)
        pageState = state
        pageData = workspace.boundData(for: "aa_h5")
    }

    /// Bind on page or dictionary changes; unrelated H5 updates leave the slot alone.
    private func attachSlotView(named name: String, inputsChanged: Bool, content: [String: String], state: [String: String]) throws {
        guard let session, let workspace else {
            throw AppAgentWorkspaceH5Error.invalid("the slot layer needs a host view, but no workspace host is installed")
        }
        if slotName != name {
            detachSlotView()
        }
        let isNewMount = slotView == nil
        let slot = try slotView ?? workspace.sharedSlotView(named: name, type: slotTypes[name])
        if inputsChanged || slotSession !== session || boundSlotContent != content || boundSlotState != state {
            captureRevision &+= 1
            if let slotSession, slotSession !== session {
                slotChannel?.receive = nil
                slot.unbind()
            }
            let needsChannel = slotSession !== session || slotChannel == nil
            slotSession = nil
            do {
                if needsChannel {
                    let channel = AppAgentWorkspaceSlotChannel()
                    slotChannel = channel
                    channel.receive = { [weak self] event, payload, modelEvent in
                        self?.publishSlotEvent(event, payload: payload, modelEvent: modelEvent, from: name)
                    }
                }
                guard let channel = slotChannel else { throw SessionWorkspaceError("No slot binding") }
                try slot.bind(WorkspaceSlotContext(id: name, session: session, channel: channel))
            } catch {
                slotChannel?.receive = nil
                slotChannel = nil
                slot.unbind()
                throw error
            }
            slotSession = session
            if needsChannel, let channel = slotChannel {
                (slot as? any AppAgentWorkspaceInteractiveSlot)?.connect(channel)
            }
            boundSlotContent = content
            boundSlotState = state
        }
        if session.displayedWorkspace.layout.isEmpty && slot.view.superview !== slotContainer {
            slot.view.translatesAutoresizingMaskIntoConstraints = true
            slot.view.autoresizingMask = []
            slotContainer.clipsToBounds = true
            canvas.insertSubview(slotContainer, at: 0)
            slotContainer.addSubview(slot.view)
        }
        slotView = slot
        slotName = name
        let supportsAnchor = boundDescriptor?.supportsDOMAnchor == true
        if let webView, isNewMount || lastSlotDescriptor?.supportsDOMAnchor != supportsAnchor {

            // A host may change its layout capability without replacing the document or binding.
            captureRevision &+= 1
            slotLayout = supportsAnchor ? .pending : nil
            webView.invalidateTouchPolicy()
        }
        if isNewMount, isWorkspaceActive {
            slot.workspaceActivityDidChange(isActive: true)
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    /// 摘下插槽视图：宿主存好当前页面的状态。没挂着就什么都不做。
    private func detachExtra(_ id: String) {
        guard let mount = extraSlots.removeValue(forKey: id) else { return }
        captureRevision &+= 1
        reportedSheets.removeValue(forKey: ObjectIdentifier(mount.view.view))
        mount.channel.receive = nil
        mount.view.workspaceActivityDidChange(isActive: false)
        slotSession?.withWorkspaceBinding(boundWorkspaceRunID) { mount.view.unbind() }
        mount.view.view.removeFromSuperview()
    }

    func detachSlotView() {
        nativeLayout.reset()
        for id in Array(extraSlots.keys) { detachExtra(id) }
        guard let slot = slotView else {
            return
        }
        captureRevision &+= 1
        slotChannel?.receive = nil
        slotChannel = nil
        slotView = nil
        slotName = nil
        slotSafeAreaInsets = nil
        if let slotSession {
            slotSession.withWorkspaceBinding(boundWorkspaceRunID) {
                if isWorkspaceActive {
                    slot.workspaceActivityDidChange(isActive: false)
                }
                slot.unbind()
            }
        }
        slotSession = nil
        boundSlotContent = [:]
        boundSlotState = [:]
        canvas.backgroundColor = .systemBackground
        slot.view.removeFromSuperview()
        slotContainer.removeFromSuperview()
        resetSlotLayout()
    }

    func setWorkspaceActive(_ active: Bool) {
        guard active != isWorkspaceActive else {
            return
        }
        activationRevision &+= 1
        cancelConfirmation?()
        captureRevision &+= 1
        isWorkspaceActive = active
        slotView?.workspaceActivityDidChange(isActive: active)
        if active && nativeLayout.isConfigured {
            sheetReported = false
            reportNativeSheet()
        }
        for mount in extraSlots.values { mount.view.workspaceActivityDidChange(isActive: active) }
        refreshProgress()
        webView?.isUserInteractionEnabled = active
        invalidateLayout()
    }

    /// 暂时失活，暂停文档交互并保存插槽的现场；页面和插槽继续挂载。
    func suspendInteraction() {
        guard isWorkspaceActive else {
            return
        }
        setWorkspaceActive(false)
        if let slotSession, let slotView {
            for mount in extraSlots.values {
                _ = slotSession.withWorkspaceBinding(boundWorkspaceRunID) { mount.view.saveInteractionState() }
            }
            let saved = slotSession.withWorkspaceBinding(boundWorkspaceRunID) {
                slotView.saveInteractionState()
            }
            if let saved {
                boundSlotState = saved
            }
        }
    }

    /// 页面撤下：摘下插槽视图、停用交互；WebView 留着，同一页面回来时不用重载。
    func deactivate() {
        setWorkspaceActive(false)
        progressView.display(nil)
        viewIfLoaded?.endEditing(true)
        inputBarLift = 0
        webView?.resetGlass()
        detachSlotView()
    }

    /// 释放全部资源（功能关闭、内存告警）。下次显示从会话数据重建。
    func releaseResources() {
        deactivate()
        if toggleBackdrop.superview !== viewIfLoaded {
            toggleBackdrop.removeFromSuperview()
        }
        releaseWebView()
        content = nil
        session = nil
    }

    func receiveBridgeMessage(_ message: WKScriptMessage) {
        guard let webView, message.webView === webView,
              message.frameInfo.isMainFrame,
              isDocumentURL(message.frameInfo.request.url),
              let body = message.body as? [String: Any],
              body["documentID"] as? String == schemeHandler?.documentID,
              let type = body["type"] as? String else {
            return
        }
        // A retained document may still have a request in transit during a rebind.
        guard isBound(to: session), type == "ready" || body["generation"] as? String == pageGeneration else {
            if let id = Self.integer(body["callID"]) {
                deliverInvokeResult(callID: id, output: .error("Workspace binding changed"))
            }
            return
        }
        if type == "setShared" || type == "setCachedData" {
            guard let callID = Self.integer(body["callID"]) else { return }
            guard let session, !session.isHistoryReadOnly else {
                deliverInvokeResult(callID: callID, output: .error("Workspace is read-only"))
                return
            }
            do {
                let updated = try session.withWorkspaceBinding(boundWorkspaceRunID) {
                    try session.updateWorkspace { window in
                        try AppAgentWorkspaceBridgeScript.applyWrite(type, body: body, to: &window)
                    }
                }
                // The page may await a write and immediately read the resulting projection.
                if updated.shared != sharedFields || updated.boundData(for: "aa_h5") != pageData {
                    pushState(updated)
                }
                deliverInvokeResult(callID: callID, output: .json(.bool(true)))
            } catch {
                deliverInvokeResult(callID: callID, output: .error(error.localizedDescription))
            }
            return
        }
        if type == "setState" {
            receiveState(key: body["key"], value: body["value"])
            return
        }
        if type == "error" {
            if let text = body["message"] as? String, scriptErrors.count < 20 {
                scriptErrors.append(String(text.prefix(500)))
            }
            return
        }
        if type == "painted" {
            hasPainted = true
            return
        }
        if type == "ready" {
            Logger.debug("Workspace", "pageMetrics phase=domReady uptimeMs=\(Int(ProcessInfo.processInfo.systemUptime * 1000))")
            if isPageReady, let session {
                pushState(session.displayedWorkspace)
                syncLayoutToWebView()
            }
            return
        }
        if (type == "switchView" || type == "setDisplayState"), let callID = Self.integer(body["callID"]) {
            var response: [String: Any] = ["ok": true]
            do {
                guard isWorkspaceActive, isPageReady, canHandleBridgeMessage(), webView.window != nil,
                      let session, let owner = AgentUI.foreground, owner.session === session, owner.isVisible else {
                    throw AppAgentViewSwitchError.notForeground
                }
                if type == "setDisplayState" {
                    if let raw = body["state"] as? String, let state = AgentUI.DisplayState(rawValue: raw) {
                        owner.setDisplayState(state, animated: false)
                        response["state"] = owner.displayState.rawValue
                    } else {
                        response = ["ok": false, "code": "invalid_state"]
                    }
                } else {
                    guard let raw = body["target"] as? String, let target = AppAgentViewTarget(rawValue: raw) else {
                        throw AppAgentViewSwitchError.unavailable
                    }
                    try owner.switchView(to: target, for: session, fullscreen: body["fullscreen"] as? Bool == true)
                }
            } catch {
                response = ["ok": false, "code": (error as? AppAgentViewSwitchError)?.rawValue ?? "unavailable"]
            }
            webView.callAsyncJavaScript("window.__appAgentInvokeResult(id, result)", arguments: [
                "id": callID, "result": response
            ], in: nil, in: .page, completionHandler: nil)
            return
        }
        if type == "slotCommand", let callID = Self.integer(body["callID"]) {
            performSlotCommand(body, callID: callID)
            return
        }
        // 这里只接收当前页面和插槽绑定的布局，不执行宿主动作。
        if type == "slotLayout", isWorkspaceActive, isPageReady {
            guard boundDescriptor?.supportsDOMAnchor == true,
                  body["slot"] as? String == slotName, let binding = slotChannel?.id,
                  body["binding"] as? String == binding, Self.integer(body["epoch"]) == webView.touchPolicy.epoch,
                  let revision = Self.integer(body["revision"]), revision > slotRevision else {
                return
            }
            slotRevision = revision
            let next = WorkspaceSlotLayout.resolve(body, in: canvas.bounds)
            if (slotLayout ?? .full(canvas.bounds)) != next {
                captureRevision &+= 1
                slotLayout = next.mode == .full ? nil : next
                layoutSlotView()
            }
            return
        }
        if type == "pageBottom", isWorkspaceActive, isPageReady,
           let lift = webView.inputBarLift(from: body, epoch: webView.touchPolicy.epoch) {
            inputBarLift = lift
            return
        }
        if type == "glass", isWorkspaceActive, isPageReady {
            webView.updateGlass(body, epoch: webView.touchPolicy.epoch)
            return
        }
        guard isWorkspaceActive, isPageReady, canHandleBridgeMessage() else {
            // 页面在等 invoke 的结果，不回就一直占着「同一时间只跑一个」；send 不等结果，直接丢掉。
            if type == "invoke" || type == "requestChanges", let callID = Self.integer(body["callID"]) {
                deliverInvokeResult(callID: callID, output: .error("workspace is not active"))
            }
            return
        }
        if type == "sheetPosition" {
            receiveSheetPosition(body)
            return
        }
        if type == "requestChanges" {
            requestChanges(body)
            return
        }
        if type == "invoke" || type == "send" {
            handlePageAction(body, waitsForResult: type == "invoke")
            return
        }
        guard type == "setTouchRegions",
              webView.hasSlot,
              let epoch = Self.integer(body["epoch"]),
              let revision = Self.integer(body["revision"]),
              let viewport = body["viewport"] as? [String: NSNumber],
              let width = viewport["width"]?.doubleValue,
              let height = viewport["height"]?.doubleValue,
              let regions = AppAgentWorkspaceUIPolicy.decodeRegions(body) else {
            webView.touchPolicyActive = false
            return
        }
        let (rects, blocks, polygons) = regions
        guard webView.touchPolicy.accept(
            epoch: epoch,
            revision: revision,
            viewport: CGSize(width: width, height: height),
            rects: rects,
            polygons: polygons,
            blocks: blocks
        ) else {
            if webView.firstRejectedAt == nil {
                webView.firstRejectedAt = ProcessInfo.processInfo.systemUptime
            }
            let reason = webView.touchPolicy.rejection ?? "unknown"
            Logger.info("AppAgentWorkspace", "touch regions rejected: reason=\(reason) epoch=\(epoch) revision=\(revision) "
                + "viewport=\(width)x\(height) native=\(Int(webView.bounds.width))x\(Int(webView.bounds.height))")
            webView.touchPolicyActive = false
            return
        }
        if let first = webView.firstRejectedAt {
            let ms = Int((ProcessInfo.processInfo.systemUptime - first) * 1000)
            Logger.info("AppAgentWorkspace", "touch regions recovered after \(ms)ms")
            webView.firstRejectedAt = nil
        }
        if !rects.isEmpty || !polygons.isEmpty {
            Logger.info("AppAgentWorkspace", "touch regions accepted: regions=\(rects.count) "
                + "polygons=\(polygons.count) blocks=\(blocks.count)")
        }
        webView.touchMode = body["mode"] as? String == "manual" ? "manual" : "auto"
        webView.touchPolicyActive = isWorkspaceActive && isPageReady
    }

    /// 给 workspace status 用：模型据此核对手势穿透是否真的生效。
    func touchStatus() -> JSONValue {
        guard let webView else {
            return .null
        }
        let policy = webView.touchPolicy
        let layout = slotLayout ?? .full(canvas.bounds)
        let passing = webView.touchPolicyActive && webView.hasSlot && !webView.slotClip.isEmpty
            && (!policy.regions.isEmpty || !policy.polygons.isEmpty)
        return .object([
            "slot": .bool(webView.hasSlot),
            "slotLayout": webView.hasSlot ? layout.status : .null,
            "mode": .string(webView.touchMode),
            "passesToSlot": .bool(passing),
            "regions": .number(Double(policy.regions.count)),
            "polygons": .number(Double(policy.polygons.count)),
            "blocks": .number(Double(policy.blocks.count))
        ])
    }

    func measureLayout(_ selectors: [String], session: AISession) async throws -> JSONValue {
        guard let webView, isWorkspaceActive, isBound(to: session), hasPainted, isPageReady else {
            throw AppAgentWorkspaceH5Error.invalid("Visible page not ready for measurement")
        }
        let revision = captureRevision
        let epoch = webView.touchPolicy.epoch
        let result = try await webView.measureLayout(selectors, epoch: epoch)
        guard isWorkspaceActive, isBound(to: session), webView === self.webView,
              revision == captureRevision, epoch == webView.touchPolicy.epoch else {
            throw AppAgentWorkspaceH5Error.invalid("Page changed. Retry measure.")
        }
        return result
    }

    // MARK: - 截图

    typealias WebSnapshot = @MainActor (
        WKWebView, WKSnapshotConfiguration, @escaping @MainActor (UIImage?) -> Void
    ) -> Void

    /// Keep actual canvas order, including controls between slots and sheets.
    private struct CaptureLayer: Equatable {
        let root: UIView
        let content: UIView
        let frame: CGRect
        let clip: CGRect
    }

    private func captureLayers(_ slots: [any AppAgentWorkspaceSlotView]) -> [CaptureLayer] {
        let views = slots.map(\.view) + [webView].compactMap { $0 }
        return canvas.subviews.compactMap { root in
            let content = views.first { $0.isDescendant(of: root) } ?? root
            var clip = canvas.convert(canvas.bounds, to: view)
            var parent: UIView? = content
            while let current = parent, current !== canvas {
                if current.isHidden { return nil }
                if current.clipsToBounds { clip = clip.intersection(current.convert(current.bounds, to: view)) }
                parent = current.superview
            }
            return CaptureLayer(root: root, content: content, frame: content.convert(content.bounds, to: view), clip: clip)
        }
    }

    /// Start all captures in one main-actor turn. Ordinary UIKit slots draw directly at composition.
    func captureImage(
        for session: AISession, maxPixelWidth: CGFloat, wait: Bool = true,
        isStillPresented: @MainActor () -> Bool,
        takeWebSnapshot: WebSnapshot = { webView, configuration, finish in
            if let image = (webView as? AppAgentWorkspaceGlassWebView)?.glassDocumentImage(configuration) {
                finish(image)
                return
            }
            webView.takeSnapshot(with: configuration) { image, error in
                finish(error == nil ? image : nil)
            }
        }
    ) async -> UIImage? {
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        if wait {
            // 等到页面绑定后固定取图目标。之后换页、换绑都丢弃结果。
            while !isBound(to: session) || (webView != nil && (!isPageReady || !hasPainted || slotLayout?.mode == .pending)) {
                guard isStillPresented(), isWorkspaceActive, !Task.isCancelled,
                      ProcessInfo.processInfo.systemUptime < deadline else {
                    return nil
                }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
        guard let bounds = viewIfLoaded?.bounds, bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        var slots = extraSlots.values.map(\.view)
        if let slotView { slots.append(slotView) }
        let layers = captureLayers(slots)
        let sources = slots.filter { slot in layers.contains { $0.content === slot.view } }
        let webLayer = layers.first { $0.content === webView }
        let capturedWebView = webLayer == nil ? nil : webView
        let revision = captureRevision
        let webFrame = webLayer?.frame ?? bounds

        func isCurrent() -> Bool {
            guard !Task.isCancelled, isWorkspaceActive, captureRevision == revision, isBound(to: session),
                  viewIfLoaded?.bounds == bounds, viewIfLoaded?.isHidden == false, isStillPresented() else {
                return false
            }
            return (capturedWebView == nil || !wait || isPageReady) && captureLayers(slots) == layers
        }

        let nativeScale = view.window?.screen.scale ?? UIScreen.main.scale
        let scale = ScreenshotTool.renderScale(width: bounds.width, native: nativeScale, maxPixelWidth: maxPixelWidth)

        var slotResult: Result<[UIView: UIImage], Error> = .success([:])

        func captureSlot() {
            slotResult = Result {
                var images: [UIView: UIImage] = [:]
                for source in sources { images[source.view] = try source.snapshotImage() }
                return images
            }
        }

        var webImage: UIImage?
        let slotImages: [UIView: UIImage]
        while true {
            guard isCurrent(), !wait || ProcessInfo.processInfo.systemUptime < deadline else {
                return nil
            }
            if wait && sources.contains(where: { !$0.isSnapshotReady }) {
                try? await Task.sleep(nanoseconds: 16_000_000)
                continue
            }
            if let capturedWebView {
                let configuration = WKSnapshotConfiguration()
                configuration.afterScreenUpdates = wait
                if scale < nativeScale, webFrame.width > 0 {
                    let snapshotWidth = max(1, webFrame.width * scale / nativeScale)
                    configuration.snapshotWidth = NSNumber(value: Double(snapshotWidth))
                }
                webImage = await withCheckedContinuation { continuation in
                    takeWebSnapshot(capturedWebView, configuration) { image in
                        continuation.resume(returning: image)
                    }
                    captureSlot()
                }
                guard webImage != nil else {
                    return nil
                }
            } else {
                captureSlot()
            }

            // WebKit 返回前，页面操作可能又触发了插槽更新。只重取仍属于同一目标的视图。
            guard isCurrent(), case .success(let capturedSlot) = slotResult else {
                return nil
            }
            if wait && sources.contains(where: { !$0.isSnapshotReady }) {
                continue
            }
            slotImages = capturedSlot
            break
        }

        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
            (view.backgroundColor ?? .systemBackground).setFill()
            UIRectFill(bounds)
            let context = renderer.cgContext
            for layer in layers {
                context.saveGState()
                defer { context.restoreGState() }
                context.clip(to: layer.clip)
                let frame = layer.frame
                if layer.content !== layer.root, layer.root !== slotContainer, let panel = layer.content.superview {
                    let rect = panel.convert(panel.bounds, to: view)
                    let path = UIBezierPath(roundedRect: rect, byRoundingCorners: [.topLeft, .topRight],
                                            cornerRadii: CGSize(width: panel.layer.cornerRadius, height: panel.layer.cornerRadius))
                    path.addClip()
                    UIColor.systemBackground.withAlphaComponent(0.9).setFill()
                    path.fill()
                }
                if layer.content === capturedWebView {
                    capturedWebView?.drawGlassFallback(in: frame)
                    webImage?.draw(in: frame)

                    // A Metal slot still supplies its own pixels. Only the glass footprint needs UIKit.
                    if sources.allSatisfy({
                        $0.allowsLiveGlassCapture
                    }) {
                        _ = capturedWebView?.drawLiveGlass(from: canvas, in: frame)
                    }
                } else if let image = slotImages[layer.content] {
                    image.draw(in: frame)
                } else {
                    context.translateBy(x: frame.minX, y: frame.minY)
                    layer.content.layer.render(in: context)
                }
            }
            if toggleBackdrop.superview === view {

                // 离屏截图没有可采样的毛玻璃背景，使用半透明底色并保留按钮透明边缘。
                let background = UIBezierPath(roundedRect: toggleBackdrop.frame, cornerRadius: toggleBackdrop.layer.cornerRadius)
                UIColor.secondarySystemBackground.withAlphaComponent(0.85).setFill()
                background.fill()
            }
            if toggleButton.superview === view {
                renderer.cgContext.saveGState()
                renderer.cgContext.translateBy(x: toggleButton.frame.minX, y: toggleButton.frame.minY)
                toggleButton.layer.render(in: renderer.cgContext)
                renderer.cgContext.restoreGState()
            }
        }
        return isCurrent() ? image : nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, isDocumentURL(webView.url) else {
            return
        }
        isPageReady = true
        Logger.debug("Workspace", "pageMetrics phase=navigationFinished uptimeMs=\(Int(ProcessInfo.processInfo.systemUptime * 1000))")
        if let session {
            pushState(session.displayedWorkspace)
        }
        invalidateLayout()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // 只转交用户点击的网页链接。外部页面不得取代本地文档或继承其宿主桥。
        if webView === self.webView, navigationAction.navigationType == .linkActivated,
           navigationAction.sourceFrame.isMainFrame, navigationAction.targetFrame?.isMainFrame != false,
           isDocumentURL(webView.url), let url = navigationAction.request.url,
           AppAgentWebBrowser.accepts(url) {
            decisionHandler(.cancel)
            AppAgentWebBrowser.open(url, from: self)
            return
        }
        let allowed = webView === self.webView
            && navigationAction.targetFrame?.isMainFrame == true
            && isDocumentURL(navigationAction.request.url)
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else {
            return
        }
        captureRevision &+= 1
        hasPainted = false
        isPageReady = false
        self.webView?.resetGlass()
        self.webView?.invalidateTouchPolicy()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else {
            return
        }
        captureRevision &+= 1
        hasPainted = false
        isPageReady = false
        self.webView?.resetGlass()
        self.webView?.invalidateTouchPolicy()

        // 保留 WebView 接住触摸，防止进程退出后整页突然穿透到插槽视图。
        // 下次展示由会话数据重建，不在后台自动拉起页面。
        content = nil
        loadFailure = "page process terminated"
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else {
            return
        }
        loadFailure = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else {
            return
        }
        loadFailure = error.localizedDescription
    }

    private func isDocumentURL(_ url: URL?) -> Bool {
        guard let url, let documentURL = schemeHandler?.documentURL,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        components.fragment = nil
        return components.url == documentURL
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue <= 9_007_199_254_740_991,
              number.doubleValue.rounded(.towardZero) == number.doubleValue else {
            return nil
        }
        return number.intValue
    }

    /// 要求该会话仍在前台、会话内容可见。
    private func canHandleBridgeMessage() -> Bool {
        guard let session else {
            return false
        }
        return isBound(to: session) && workspace?.isEnabled == true && workspace?.hasVisibleSessionContent(session: session) == true
    }

    private func reportNativeSheet(changedByUser: Bool = false) {
        guard nativeLayout.isConfigured else { return }
        var mounted = extraSlots.values.map(\.view)
        if let slotView { mounted.append(slotView) }
        if !sheetReported { reportedSheets.removeAll() }
        sheetReported = true
        for case let slot as any AppAgentWorkspaceSheetSlot in mounted {
            let id = ObjectIdentifier(slot.view)
            slot.safeAreaDidChange(slot.view.safeAreaInsets)
            let position = nativeLayout.sheetPosition(over: slot.view)
            if let last = reportedSheets[id], last == position { continue }
            reportedSheets.updateValue(position, forKey: id)
            slot.workspaceSheetDidChange(position.map {
                .init(detent: $0.detent, top: $0.top, collapsedTop: $0.collapsedTop,
                      changedByUser: changedByUser, allowsFollowing: $0.allowsFollowing)
            })
        }
    }

    private func receiveSheetPosition(_ body: [String: Any]) {
        guard !nativeLayout.isConfigured else { return }
        guard slotView is any AppAgentWorkspaceSheetSlot,
              body["binding"] as? String == slotChannel?.id,
              let webView, Self.integer(body["epoch"]) == webView.touchPolicy.epoch else {
            return
        }
        if body["detent"] is NSNull {
            sheetPosition = nil
            sheetReported = true
            deliverSheetPosition(changedByUser: false)
            return
        }
        guard let name = body["detent"] as? String,
              let detent = AppAgentWorkspaceSheetPosition.Detent(rawValue: name),
              let top = (body["top"] as? NSNumber)?.doubleValue,
              let collapsed = (body["collapsedTop"] as? NSNumber)?.doubleValue,
              top.isFinite, collapsed.isFinite, top >= 0, collapsed >= top,
              collapsed <= Double(canvas.bounds.height) + 1 else {
            return
        }
        let changed = body["changedByUser"] as? Bool ?? false
        sheetPosition = .init(detent: detent, top: CGFloat(top), collapsedTop: CGFloat(collapsed), changedByUser: changed,
                              allowsFollowing: body["allowsFollowing"] as? Bool ?? true)
        sheetReported = true
        deliverSheetPosition(changedByUser: changed)
    }

    private func deliverSheetPosition(changedByUser: Bool) {
        guard let slot = slotView as? any AppAgentWorkspaceSheetSlot, nativeLayout.isConfigured || !slotContainer.isHidden else {
            return
        }
        guard let position = sheetPosition else {
            slot.workspaceSheetDidChange(nil)
            return
        }
        let frame = slot.view.frame
        func local(_ top: CGFloat) -> CGFloat {
            min(frame.height, max(0, top - frame.minY))
        }
        slot.workspaceSheetDidChange(.init(detent: position.detent, top: local(position.top),
                                           collapsedTop: local(position.collapsedTop), changedByUser: changedByUser,
                                           allowsFollowing: position.allowsFollowing))
    }

    private var boundDescriptor: AppAgentWorkspaceSlot? {
        slotName.flatMap(descriptor)
    }

    private func performSlotCommand(_ body: [String: Any], callID: Int) {
        if session?.isHistoryReadOnly == true {
            deliverInvokeResult(callID: callID, output: .error("workspace history is read-only"))
            return
        }
        guard isWorkspaceActive, isPageReady, canHandleBridgeMessage(), host?.workspaceIsEnabled() == true,
              let slot = body["slot"] as? String, let binding = body["binding"] as? String, binding == channel(slot)?.id,
              let name = body["command"] as? String, let descriptor = descriptor(slot), descriptor.commands[name] != nil,
              let endpoint = mountedView(slot) as? any AppAgentWorkspaceInteractiveSlot,
              let args = body["args"] as? [String: Any], JSONSerialization.isValidJSONObject(args),
              let data = try? JSONSerialization.data(withJSONObject: args) else {
            deliverInvokeResult(callID: callID, output: .error("slot command unavailable or invalid arguments"))
            return
        }
        let limit = descriptor.argumentByteLimit(for: name)
        guard data.count <= limit else {
            deliverInvokeResult(callID: callID, output: .error("slot arguments exceed \(limit / 1024) KiB; reduce the payload before retrying"))
            return
        }
        guard let arguments = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            deliverInvokeResult(callID: callID, output: .error("invalid slot command arguments"))
            return
        }
        let document = webView
        let output: Tool.Output
        do {
            output = .json(try endpoint.handleCommand(name, arguments: arguments))
        } catch {
            output = .error(error.localizedDescription)
        }
        if document === webView {
            deliverInvokeResult(callID: callID, output: binding == channel(slot)?.id ? output : .error("slot detached"))
        }
    }

    private func publishSlotEvent(_ name: String, payload: JSONValue, modelEvent: HostEvent?, from slotName: String) {
        guard isWorkspaceActive, canHandleBridgeMessage(), host?.workspaceIsEnabled() == true,
              let session = slotSession, self.session === session, let binding = channel(slotName)?.id,
              descriptor(slotName)?.events[name] != nil,
              let data = try? JSONEncoder().encode(payload), data.count <= 16_384 else {
            return
        }
        if isPageReady, let document = schemeHandler?.documentID,
           let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) {
            webView?.callAsyncJavaScript("window.__appAgentSlotEvent(doc, binding, slot, name, payload)", arguments: [
                "doc": document, "binding": binding, "slot": slotName, "name": name, "payload": value
            ], in: nil, in: .page, completionHandler: nil)
        }
        NotificationCenter.default.post(name: AISession.workspaceSlotEventNotification, object: session,
                                        userInfo: ["slot": slotName, "name": name, "payload": payload])
        if let modelEvent {
            Task {
                await session.hostStateReporter.post(modelEvent)
            }
        }
    }

    /// 等待宿主回执的上限。超时后迟到的回执不能再切换界面。
    private static let pageActionTimeout: UInt64 = 12_000_000_000

    // Web content can post messages directly. Only the native confirmation may run a proposal.
    private func requestChanges(_ body: [String: Any]) {
        guard let callID = Self.integer(body["callID"]) else {
            return
        }
        guard !actionInFlight, let host = host as? any AppAgentWorkspaceChangeHost,
              host.workspaceIsEnabled(), let owner = session, !owner.isHistoryReadOnly,
              !SessionToolAccess.isReadOnly(owner), let document = schemeHandler?.documentID,
              let name = body["tool"] as? String, let args = body["args"] as? [String: Any],
              JSONSerialization.isValidJSONObject(args),
              let data = try? JSONSerialization.data(withJSONObject: args), data.count <= 16_384,
              let params = try? JSONDecoder().decode(JSONValue.self, from: data),
              presentedViewController == nil, viewIfLoaded?.window != nil else {
            deliverInvokeResult(callID: callID, output: .error("change request unavailable"))
            return
        }
        let revision = activationRevision
        let proposal: AppAgentWorkspaceChange
        do {
            proposal = try host.prepareWorkspaceChange(name, params: params, session: owner)
        } catch {
            deliverInvokeResult(callID: callID, output: .error(error.localizedDescription))
            return
        }
        actionInFlight = true
        actionToken &+= 1
        let token = actionToken
        let current: AppAgentWorkspaceChange.IsCurrent = { [weak self, weak host, weak owner] in
            guard let self, let owner, let host else {
                return false
            }
            return !Task.isCancelled && self.actionInFlight && self.actionToken == token
                && self.activationRevision == revision && self.isWorkspaceActive && self.isPageReady
                && self.session === owner && self.host === host && self.schemeHandler?.documentID == document
                && self.canHandleBridgeMessage() && host.workspaceIsEnabled() && !owner.isHistoryReadOnly
                && !SessionToolAccess.isReadOnly(owner)
        }
        let finish: @MainActor (Tool.Output) -> Void = { [weak self] output in
            guard let self, self.actionToken == token, self.actionInFlight else {
                return
            }
            self.actionInFlight = false
            self.cancelConfirmation = nil
            if self.schemeHandler?.documentID == document {
                self.deliverInvokeResult(callID: callID, output: output)
            }
        }
        let alert = UIAlertController(title: proposal.title, message: proposal.details, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            finish(.error("cancelled"))
        })
        alert.addAction(UIAlertAction(title: "确认执行", style: .destructive) { [weak self] _ in
            guard let self, current(), self.cancelConfirmation != nil else {
                finish(.error("expired"))
                return
            }
            self.cancelConfirmation = nil
            Task { @MainActor in
                guard current() else {
                    finish(.error("expired"))
                    return
                }
                finish(await proposal.apply(current))
            }
        })
        cancelConfirmation = { [weak alert] in
            alert?.dismiss(animated: false)
            finish(.error("expired"))
        }
        present(alert, animated: true)
    }

    /// invoke 等回执；send 不回 JS。需要让出界面的动作也等宿主受理，避免失败时露出宿主首页。
    private func handlePageAction(_ body: [String: Any], waitsForResult: Bool) {
        let callID = waitsForResult ? Self.integer(body["callID"]) : nil
        if waitsForResult, callID == nil {
            return
        }
        let kind = waitsForResult ? "invoke" : "send"
        func reject(_ message: String) {
            Logger.info("AppAgentWorkspace", "page \(kind) rejected: \(message)")
            if let callID {
                deliverInvokeResult(callID: callID, output: .error(message))
            }
        }

        guard let actionSession = session else {
            reject("workspace session is gone")
            return
        }
        guard !actionSession.isHistoryReadOnly else {
            reject("workspace history is read-only")
            return
        }
        guard let name = body["tool"] as? String, let host,
              host.workspaceIsEnabled(), host.workspaceCanPerformPageAction(name) else {
            reject("\(kind) tool is not allowed on this page")
            return
        }
        guard let args = body["args"] as? [String: Any],
              JSONSerialization.isValidJSONObject(args),
              let data = try? JSONSerialization.data(withJSONObject: args), data.count <= 16_384,
              let params = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            reject("\(kind) args must be a JSON object up to 16 KiB")
            return
        }
        let callLabel = callID.map(String.init) ?? "-"
        Logger.info("AppAgentWorkspace", "page \(kind) \(name) call=\(callLabel)")
        let documentID = schemeHandler?.documentID
        let revision = activationRevision
        let revealsHost = host.workspacePageActionHidesWorkspace(name)
        let usesHostOpening = host.workspacePageActionUsesHostOpening(name)
        let tracksReceipt = waitsForResult || revealsHost
        if tracksReceipt && actionInFlight {
            reject("another page action is running")
            return
        }
        if tracksReceipt {
            actionInFlight = true
            actionToken &+= 1
        }
        let token = actionToken
        var timeoutTask: Task<Void, Never>?
        func complete(_ output: Tool.Output) {
            if tracksReceipt {
                guard actionInFlight, token == actionToken else {
                    return
                }
                actionInFlight = false
                timeoutTask?.cancel()
                timeoutTask = nil
            }
            guard documentID == schemeHandler?.documentID else {
                return
            }
            if let callID {
                deliverInvokeResult(callID: callID, output: output)
            }
            let canUpdateWorkspaceUI = activationRevision == revision && isWorkspaceActive
                && self.session === actionSession && self.host === host && canHandleBridgeMessage()
            if case .error(let message) = output {
                Logger.warning("AppAgentWorkspace", "page \(kind) \(name) failed: \(Logger.redactDiagnostic(message).prefix(256))")
                if revealsHost, callID == nil, canUpdateWorkspaceUI, viewIfLoaded?.window != nil,
                   presentedViewController == nil {
                    let alert = UIAlertController(title: "未能打开页面", message: message, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "好", style: .default))
                    present(alert, animated: true)
                }
                return
            }
            Logger.info("AppAgentWorkspace", "page \(kind) \(name) accepted by host")
            if revealsHost, !usesHostOpening, canUpdateWorkspaceUI, host.workspacePageActionShouldRevealHostInterface(name, result: output) {
                workspace?.revealHostInterface(for: actionSession)
            }
        }
        let actionTask = Task { @MainActor [self, actionSession] in
            guard activationRevision == revision, isWorkspaceActive,
                  self.session === actionSession, self.host === host, documentID == schemeHandler?.documentID,
                  canHandleBridgeMessage(), host.workspaceIsEnabled(), host.workspaceCanPerformPageAction(name) else {
                complete(.error("workspace is no longer active"))
                return
            }
            let output = await actionSession.withWorkspacePageAction(boundWorkspaceRunID, document: { [weak self, weak actionSession] in
                guard let self, let actionSession, self.session === actionSession,
                      self.isWorkspaceActive, self.activationRevision == revision,
                      self.schemeHandler?.documentID == documentID else { return nil }
                return self.schemeHandler?.actionIdentity
            }) {
                await host.workspacePerformPageAction(name, params: params, session: actionSession)
            }
            complete(output)
        }
        if tracksReceipt, !usesHostOpening {
            timeoutTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: Self.pageActionTimeout)
                } catch {
                    return
                }
                actionTask.cancel()
                complete(.error("no host response within 12 s"))
            }
        }
    }

    private func deliverInvokeResult(callID: Int, output: Tool.Output) {
        let result: JSONValue
        switch output {
        case .json(let value):
            result = .object(["ok": .bool(true), "result": value])
        case .text(let text):
            result = .object(["ok": .bool(true), "result": .string(text)])
        case .file(let file):
            result = .object(["ok": .bool(true), "result": .string(file.name)])
        case .image(let image):
            result = .object(["ok": .bool(true), "result": .string(image.caption)])
        case .error(let message):
            result = .object(["ok": .bool(false), "error": .string(message)])
        @unknown default:
            result = .object(["ok": .bool(true), "result": .string(output.stringValue)])
        }
        guard let webView,
              let data = try? JSONEncoder().encode(result),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        webView.evaluateJavaScript("window.__appAgentInvokeResult(\(callID), \(json));", completionHandler: nil)
    }

    /// 页面写入先提交到绑定 Session；页面缓存只反映通过校验的状态。
    private func receiveState(key: Any?, value: Any?) {
        guard let session,
              let key = key as? String, !key.isEmpty, key.utf8.count <= 256 else {
            return
        }
        let text = value as? String
        guard text != nil || value is NSNull else {
            return
        }
        do {
            try session.withWorkspaceBinding(boundWorkspaceRunID) {
                try session.updateH5State([key: text])
            }
            pageState[key] = text
            if pageState != session.displayedWorkspace.h5.state {
                pushState(session.displayedWorkspace)
            }
        } catch {
            Logger.warning("AppAgentWorkspace", "page state rejected: \(error.localizedDescription)")
            pushState(session.displayedWorkspace)
        }
    }

    @objc private func keyboardChanged(_ notification: Notification) {
        keyboardFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .null
        invalidateLayout()
    }

    private func invalidateLayout() {
        guard let webView else {
            return
        }
        if slotLayout?.mode == .anchor, webView.bounds.size != webView.touchPolicy.nativeSize {
            slotLayout = .pending
            captureRevision &+= 1
            layoutSlotView()
        }
        webView.invalidateTouchPolicy()
        if let window = webView.window, !keyboardFrame.isNull {
            let frame = window.convert(keyboardFrame, from: window.screen.coordinateSpace)
            webView.occlusions = [webView.convert(frame, from: window)]
        } else {
            webView.occlusions = []
        }
        syncLayoutToWebView()
    }

    private func syncLayoutToWebView() {
        guard isPageReady, let webView else {
            return
        }
        guard let payload = workspaceLayoutPayload(),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        webView.evaluateJavaScript("window.__appAgentWorkspaceLayout(\(json));", completionHandler: nil)
    }

    func workspaceLayoutPayload() -> [String: Any]? {
        guard let webView, webView.bounds.width > 0, webView.bounds.height > 0 else {
            return nil
        }
        // WebView 铺满本页，安全区与本页相同；直接读本页，布局回调里不必等子视图先更新。
        let insets = view.safeAreaInsets
        var overlays = overlayState?.workspaceOverlays(in: webView) ?? []
        if toggleButton.superview === view, !toggleButton.isHidden {
            let rect = webView.convert(toggleButton.touchBounds, from: toggleButton).intersection(webView.bounds)
            if !rect.isNull, !rect.isEmpty {
                overlays.append([
                    "kind": "workspaceToggle",
                    "rect": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
                ])
            }
        }
        return [
            "endpoints": endpoints,
            "version": 6,
            "inputMode": overlayState?.isInputBarCollapsed == true ? "ball" : "expanded",
            "overlays": overlays,
            "epoch": webView.touchPolicy.epoch,
            "active": isWorkspaceActive,
            "hasSlot": webView.hasSlot,
            "prefersViewportSheet": (slotView as? any AppAgentWorkspaceSheetSlot)?.prefersViewportSheet ?? false,
            "slot": slotName ?? "",
            "supportsDOMAnchor": boundDescriptor?.supportsDOMAnchor == true,
            "binding": slotChannel?.id ?? "",
            "commands": boundDescriptor?.commands ?? [:],
            "events": boundDescriptor?.events ?? [:],
            "width": webView.bounds.width,
            "height": webView.bounds.height,
            "insets": [
                "top": insets.top,
                "right": insets.right,
                "bottom": insets.bottom,
                "left": insets.left
            ]
        ]
    }

    private func resetSlotLayout() {
        slotLayout = nil
        slotRevision = 0
        sheetPosition = nil
        reportedSheets.removeAll()
        sheetReported = false
        webView?.slotClip = .zero
    }

    private func configureLayout(_ data: SessionWorkspace) {
        var views = extraSlots.mapValues { $0.view.view }
        if let slotName, let slotView { views[slotName] = slotView.view }
        if let webView { views["aa_h5"] = webView }
        if !data.layout.isEmpty {
            slotContainer.isHidden = false
            if let slotView, slotView.view.superview === slotContainer {
                canvas.insertSubview(slotView.view, at: 0)
                slotContainer.removeFromSuperview()
            }
            webView?.slotClip = canvas.bounds
        }
        let generation = pageGeneration
        nativeLayout.onSheetTarget = { [weak self] user in
            guard let self, self.pageGeneration == generation else { return }
            self.reportNativeSheet(changedByUser: user)
        }
        nativeLayout.configure(canvas: canvas, data: data, views: views, save: { [weak self] name, detent in
            guard let self, self.pageGeneration == generation, let session = self.session, !session.isHistoryReadOnly else { return }
            _ = try? session.withWorkspaceBinding(self.boundWorkspaceRunID) {
                try session.updateWorkspace { $0.local[name, default: [:]]["detent"] = String(detent) }
            }
        }, action: { [weak self] item in
            guard let self, self.pageGeneration == generation, self.isWorkspaceActive,
                  self.canHandleBridgeMessage(), self.session?.isHistoryReadOnly == false,
                  self.host?.workspaceIsEnabled() == true else { return }
            let parts = item.action.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2, self.descriptor(parts[0])?.commands[parts[1]] != nil,
                  let slot = self.mountedView(parts[0]) as? any AppAgentWorkspaceInteractiveSlot else { return }
            do { _ = try slot.handleCommand(parts[1], arguments: item.arguments ?? [:]) }
            catch { Logger.warning("Workspace", error.localizedDescription) }
        })
        if data.layout.isEmpty {
            if let webView, webView.superview !== canvas { canvas.addSubview(webView) }
            layoutSlotView()
        } else {
            if webView != nil && data.layout.contains(where: { $0.slot == "aa_h5" && $0.type == .sheet }) {
                webView?.slotClip = .zero
            }
            reportNativeSheet()
        }
    }

    private func releaseWebView() {
        cancelConfirmation?()
        actionToken &+= 1
        actionInFlight = false
        guard let webView else {
            return
        }
        captureRevision &+= 1
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: AppAgentWorkspaceBridgeScript.messageHandlerName)
        webView.configuration.userContentController.removeAllUserScripts()
        bridgeHandler?.owner = nil
        bridgeHandler = nil
        schemeHandler?.invalidate()
        schemeHandler = nil
        webView.removeFromSuperview()
        self.webView = nil
        resetSlotLayout()
        hasPainted = false
        isPageReady = false
    }

}

#endif
