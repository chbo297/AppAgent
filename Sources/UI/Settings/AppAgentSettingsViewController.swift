//
//  AppAgentSettingsViewController.swift
//  AppAgentUI
//
//  页面协调服务切换、目录加载及两种保存方式。连接草稿与模型选择由编辑器管理。
//

#if canImport(UIKit)
import UIKit

public final class AppAgentSettingsViewController: UIViewController {

    /// 保存或确认清除成功后回调，此时已写入本地存储。
    /// 清除传入空配置；调用方必须同样应用到运行时，不能按 isUsable 过滤。
    public var onSave: ((AppAgentEndpointSettings) -> Void)?

    /// 展示前开启。加载成功后，用户的选择和优先级变更立即写入并通过 onSave 通知宿主。
    public var appliesChangesImmediately = false

    // MARK: - 编辑状态

    private var editor: AppAgentModelEditor
    private var openRecentEndpoint = false
    private var autoLoadPending = false
    private var connectionExpanded = true
    private var loadingCatalog = false
    private var statusMessage: String?
    private var suggesting = false
    private var importOptions: ImportOptions?

    private var readOnlyCredentials: Bool {
        importOptions != nil || editor.authorizationName != nil
    }

    private var showsModels: Bool {
        !appliesChangesImmediately || (editor.canUseCatalog && !editor.models.rows.isEmpty)
    }

    private var showsLoadError: Bool {
        !showsModels && !progress.running && statusMessage?.isEmpty == false
    }

    private struct ImportOptions {
        let preferredID: String?
        let previous: AppAgentModelCandidate?
        var started = false
        var userSelected = false

        func suggestions(in catalog: [AppAgentModelCandidate]) -> [AppAgentModelCandidate] {
            if let previous, catalog.contains(previous) {
                return [previous]
            }
            guard let preferredID, !preferredID.isEmpty else {
                return []
            }
            var protocols = Set<APIProtocol>()
            return catalog.filter {
                $0.modelId == preferredID && protocols.insert($0.apiProtocol).inserted
            }
        }
    }

    // MARK: - 页面控件

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let servicePicker = AppAgentModelServicePicker()
    private lazy var form = AppAgentModelConnectionForm(live: appliesChangesImmediately)
    private lazy var listHeader = AppAgentModelListHeader(
        live: appliesChangesImmediately, importing: importOptions != nil, size: traitCollection.preferredContentSizeCategory
    )
    private var isHighlightingModel = false
    private var pendingProbeRefresh: Task<Void, Never>?

    private enum Section: Int, CaseIterable {
        case endpoint, models, clear
    }

    // MARK: - 页面任务和 Agent 订阅

    private var progress = AppAgentModelListHeader.Progress()
    private var pageTask: Task<Void, Never>?

    var probeTask: Task<Void, Never>? {
        if let pageTask {
            return pageTask
        }
        guard appliesChangesImmediately, editor.canUseCatalog, probes?.activeEndpoint == editor.draft.endpointID else {
            return nil
        }
        return probes?.task
    }

    // 独立构造的页面维持原有的页面级生命周期。宿主指定 Agent 后只借用它的管理器。
    private var localProbes: AppAgentModelProbeManager?
    private weak var probes: AppAgentModelProbeManager?
    private let observationID = UUID()
    private var boundToAgent = false

    /// 展示前绑定。重新打开时使用同一个 Agent 即可接续该接口的测速。
    public func useModelProbes(of agent: AIAgent) {
        precondition(!isViewLoaded)
        boundToAgent = true
        probes = agent.modelProbes
    }

    // 可替换存储与网络操作，测试不接触实际凭据。
    var saveConfiguration: (AppAgentEndpointSettings) -> Bool = AppAgentSettingsStore.save
    var clearConfiguration: () -> Bool = AppAgentSettingsStore.clear

    var pageProbe = AppAgentModelPageProbe()
    var liveProbeLimit: Int?
    var probeLiveModel: AppAgentModelProbeManager.Probe?

    // MARK: - 入口与生命周期

    public convenience init() {
        self.init(endpoints: AppAgentSettingsStore.savedEndpoints())
        openRecentEndpoint = true
    }

    public convenience init(settings: AppAgentEndpointSettings) {
        self.init(endpoints: [settings])
    }

    /// 导入宿主已获授权的接口。首次显示才获取列表，连接信息只读，取消不写入存储。
    /// 已选模型由宿主显式提供。没有已选项时，先尝试目录中的上次组合，否则只测推荐 ID。
    /// 首个通过文本和工具验证的组合仅在草稿中预选。用户操作优先，保存成功后才调用 onSave。
    public convenience init(importing settings: AppAgentEndpointSettings, preferredModelID: String? = nil,
                            previousModel: AppAgentModelCandidate? = nil) {
        self.init(settings: settings)
        importOptions = ImportOptions(preferredID: preferredModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
                                      previous: previousModel)
    }

    /// 快捷授权直接进入通用自定义接口表单。凭据由宿主管理，只读展示，首次显示自动加载。
    public convenience init(authorizedCustomEndpoint settings: AppAgentEndpointSettings, displayName: String) {
        self.init(settings: settings)
        editor.authorize(name: displayName, otherEndpoints: AppAgentSettingsStore.savedEndpoints())
        autoLoadPending = true
        appliesChangesImmediately = true
    }

    init(endpoints: [AppAgentEndpointSettings]) {
        editor = AppAgentModelEditor(endpoints: endpoints)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        title = "模型配置"
        view.backgroundColor = AppAgentAppearance.overlayBackground

        if appliesChangesImmediately {
            if !boundToAgent {
                localProbes = AppAgentModelProbeManager()
                probes = localProbes
            }
            editor.openRecent(active: probes?.activeEndpoint, pending: probes?.pendingSetup,
                              preferRecent: openRecentEndpoint, importing: importOptions != nil)
            restoreLiveProbes()
            connectionExpanded = editor.loaded == nil
            let tap = UITapGestureRecognizer(target: self, action: #selector(endFieldEditing))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
        }
        configureNavigation()
        configureConnection()
        configureModelsHeader()
        configureTable()
        updateModelActions()
    }

    private func configureNavigation() {
        if appliesChangesImmediately {
            let close = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(didTapCancel))
            close.accessibilityLabel = "关闭"
            navigationItem.leftBarButtonItem = close
            if !readOnlyCredentials, editor.hasSavedCredentials {
                let clear = UIAction(title: "清除所有模型配置", image: UIImage(systemName: "trash"),
                                     attributes: .destructive) { [weak self] _ in
                    guard let self else {
                        return
                    }
                    self.view.endEditing(true)
                    self.present(self.makeClearConfirmation(), animated: true)
                }
                let menu = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: [clear]))
                menu.accessibilityLabel = "更多操作"
                navigationItem.rightBarButtonItem = menu
            }
        } else {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                title: "取消", style: .plain, target: self, action: #selector(didTapCancel)
            )
            navigationItem.rightBarButtonItem = UIBarButtonItem(
                title: "保存", style: .done, target: self, action: #selector(didTapSave)
            )
        }

        // 仅当宿主注册了多个语音引擎时保留选择入口。
        if AppAgentVoiceRecognitionCentral.default.engines.count > 1 {
            let voice = UIBarButtonItem(image: UIImage(systemName: "mic"), style: .plain,
                                        target: self, action: #selector(openVoiceSettings))
            voice.accessibilityLabel = "语音识别"
            navigationItem.rightBarButtonItems = (navigationItem.rightBarButtonItems ?? []) + [voice]
        }
    }

    private func configureConnection() {
        configureField(form.baseURLField, placeholder: "https://example.com/v1", secure: false)
        form.baseURLField.clearButtonMode = .whileEditing
        form.baseURLField.addTarget(self, action: #selector(baseURLChanged), for: .editingChanged)
        form.baseURLField.addTarget(self, action: #selector(commitEndpointEdit), for: .editingDidEnd)

        configureField(form.apiKeyField, placeholder: "输入 API Key", secure: true)
        form.apiKeyField.addTarget(self, action: #selector(apiKeyChanged), for: .editingChanged)
        form.probeButton.addTarget(self, action: #selector(didTapProbe), for: .touchUpInside)
        form.onToggle = { [weak self] in
            self?.toggleConnection()
        }
        form.refreshButton.addTarget(self, action: #selector(didTapProbe), for: .touchUpInside)
        displayConnection()
    }

    private func configureTable() {
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.keyboardDismissMode = appliesChangesImmediately ? .onDrag : .interactive
        tableView.dataSource = self
        tableView.delegate = self
        tableView.allowsSelectionDuringEditing = true
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        tableView.sectionHeaderTopPadding = 0
        servicePicker.onSelect = { [weak self] choice in
            self?.selectService(choice)
        }
        servicePicker.setCustomEndpoints(editor.customEndpoints.filter {
            !appliesChangesImmediately || $0.hasUsableAPIKey
        })
        servicePicker.onSelectEndpoint = { [weak self] id in
            self?.selectService(.custom, endpointID: id)
        }
        if importOptions == nil {
            tableView.tableHeaderView = servicePicker
        }
        if appliesChangesImmediately {
            tableView.tintColor = AppAgentModelServicePicker.blue
            tableView.separatorColor = AppAgentAppearance.inputBarBorder
        }

        // 常驻编辑态：拖拽把手始终可见，勾选仍走点击。
        tableView.isEditing = true
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        ])
        servicePicker.render(editor.service)
    }

    private func updateLoadButton() {
        guard appliesChangesImmediately else {
            return
        }
        let ready = editor.draft.hasUsableBaseURL && editor.draft.hasUsableAPIKey
        form.probeButton.isEnabled = ready && !progress.running
        form.probeButton.setNeedsUpdateConfiguration()
    }

    @objc private func openVoiceSettings() {
        navigationController?.pushViewController(AppAgentVoiceRecognitionSettingsViewController(), animated: true)
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 快捷授权命中缓存时仍需把宿主提供的原选择应用一次，沿用首次拉取目录后的回调。
        if editor.authorizationName != nil, !autoLoadPending, editor.canUseCatalog,
           editor.applied == nil, !editor.models.selectedRows.isEmpty {
            applySelection()
        }
        guard (autoLoadPending && editor.authorizationName != nil) || importOptions?.started == false else {
            return
        }
        autoLoadPending = false
        importOptions?.started = true
        runProbe(refetchList: true)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard tableView.tableHeaderView === servicePicker else {
            return
        }
        let width = tableView.bounds.width
        let size = servicePicker.systemLayoutSizeFitting(
            CGSize(width: width, height: 0), withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        if servicePicker.frame.size != size {
            servicePicker.frame.size = size
            tableView.tableHeaderView = servicePicker
        }
    }

    private func selectService(_ selected: AppAgentModelService, endpointID: String? = nil) {
        guard let target = editor.destination(selected, endpointID: endpointID) else {
            return
        }
        view.endEditing(true)
        if editor.models.matches != nil || appliesChangesImmediately {
            sortModelRows(byLatency: true)
        }

        // 取消页面发起的目录请求，解除对旧服务测速的订阅。
        cancelProbe()
        updateProbeControls(false)
        editor.select(target)
        resetModelSearch()
        displayConnection()
        if appliesChangesImmediately {
            statusMessage = nil
            restoreLiveProbes()
            connectionExpanded = !editor.canUseCatalog || editor.models.rows.isEmpty
            updateModelActions()
        }
        servicePicker.render(selected)
        tableView.reloadData()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        form.concealAPIKey()
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            invalidateProbe()
        }
    }

    deinit {
        pageTask?.cancel()
        pendingProbeRefresh?.cancel()
        let id = observationID
        Task { @MainActor [weak probes] in
            probes?.detach(id)
        }
    }

    // MARK: - 连接表单

    private func configureField(_ field: UITextField, placeholder: String, secure: Bool) {
        field.placeholder = placeholder
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = AppAgentAppearance.primaryText
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.isSecureTextEntry = secure
        field.returnKeyType = .done
        field.delegate = self
    }

    private func displayConnection() {
        form.display(address: editor.draft.baseURL, editableKey: readOnlyCredentials ? nil : editor.draft.apiKey)
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    @objc private func endFieldEditing() {
        view.endEditing(true)
    }

    private func toggleConnection() {
        view.endEditing(true)
        if connectionExpanded && !editor.canUseCatalog && importOptions == nil {
            // 收起未加载的输入时恢复原凭据，避免把草稿用于下一次测速。
            guard editor.loaded != nil else {
                return
            }
            invalidateProbe(reloadRows: false)
            editor.revertConnection()
            displayConnection()
            statusMessage = nil
            restoreLiveProbes()
        }
        // 展开和收起仅改变连接表单，保留当前模型、搜索条件和进行中的测速。
        setConnectionExpanded(!connectionExpanded)
    }

    private func setConnectionExpanded(_ expanded: Bool) {
        connectionExpanded = expanded
        form.concealAPIKey()
        tableView.reloadData()
        view.setNeedsLayout()
    }

    private var connectionSummary: String {
        let settings = editor.settings
        if editor.applied == settings && !settings.enabledModels.isEmpty {
            return "已启用 \(settings.enabledModels.count) 个模型"
        }
        return "已加载 \(editor.models.rows.count) 个模型"
    }

    private var needsConnectionHeader: Bool {
        !connectionExpanded || editor.loaded != nil || importOptions != nil ||
            (editor.service == .custom && !servicePicker.endpointsButton.isHidden)
    }

    @discardableResult
    private func applySelection() -> Bool {
        guard appliesChangesImmediately, editor.canUseCatalog else {
            return false
        }
        let settings = editor.settings
        guard settings.isUsable || (settings.enabledModels.isEmpty && editor.applied?.endpointID == settings.endpointID) else {
            return false
        }
        if settings == editor.applied {
            return true
        }
        guard saveConfiguration(settings) else {
            showAlert("配置未生效", "无法保存模型配置，请重试。")
            return false
        }
        editor.didSave(settings)
        probes?.prioritize(settings, saved: true)
        form.updateSummary(connectionSummary)
        servicePicker.setCustomEndpoints(editor.customEndpoints)
        onSave?(settings)
        return true
    }

    // MARK: - 修改凭据、保存与清除

    @objc private func baseURLChanged() {
        let value = form.baseURLField.text ?? ""
        guard value != editor.draft.baseURL else {
            return
        }
        editor.editBaseURL(value)
        resetModelSearch()
        connectionChanged()
    }

    @objc private func commitEndpointEdit() {
        if editor.commitAddress() {
            form.apiKeyField.text = ""
            form.concealAPIKey()
            updateLoadButton()
        }
    }

    @objc private func apiKeyChanged() {
        let value = form.apiKeyField.text ?? ""
        guard value != editor.draft.apiKey else {
            return
        }
        let wasEmpty = editor.draft.apiKey.isEmpty
        editor.editAPIKey(value)
        if value.isEmpty || wasEmpty {
            form.concealAPIKey()
        }
        connectionChanged()
    }

    private func connectionChanged() {
        if let loaded = editor.loaded {
            probes?.stop(loaded.endpointID)
        }
        if appliesChangesImmediately {
            statusMessage = nil
        }
        invalidateProbe()
    }

    @objc private func didTapCancel() {
        invalidateProbe()
        dismiss(animated: true)
    }

    @objc private func didTapSave() {
        commitEndpointEdit()
        let settings = editor.settings
        guard settings.hasUsableBaseURL else {
            showAlert("接口地址无效", "请填写 HTTP(S) 接口根地址，不含账号、查询参数或片段。")
            return
        }
        guard settings.hasUsableAPIKey else {
            showAlert("信息不完整", "请填写 API Key。")
            return
        }
        guard settings.hasUsableModels else {
            showAlert("模型配置无效", "请至少勾选一个模型，且每个模型 id 都不能为空。")
            return
        }
        guard settings.isUsable else {
            showAlert("模型配置无效", "上下文和输出 token 上限必须大于零。")
            return
        }
        let measured = editor.models.selectedRows.compactMap { row -> AppAgentModelAvailability? in
            guard case .available(let result) = row.probe else {
                return nil
            }
            return result
        }
        invalidateProbe()
        guard saveConfiguration(settings) else {
            showAlert("保存失败", "无法保存模型配置，请重试。")
            return
        }
        if let probes, !measured.isEmpty {
            _ = probes.restore(settings)
            for result in measured {
                probes.record(result, settings: settings)
            }
        }
        onSave?(settings)
        dismiss(animated: true)
    }

    func makeClearConfirmation() -> UIAlertController {
        let alert = UIAlertController(
            title: "清除所有模型配置？",
            message: "将删除所有服务的 API Key、接口地址和模型配置，并停止正在进行的回复。聊天记录和显示偏好会保留。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "清除", style: .destructive) { [weak self] _ in
            self?.clearModelConfiguration()
        })
        return alert
    }

    /// Called only after the user confirms the destructive action.
    func clearModelConfiguration() {
        view.endEditing(true)
        invalidateProbe(reloadRows: false)
        guard clearConfiguration() else {
            refreshModels()
            showAlert("清除失败", "无法清除已保存的模型配置，请重试。")
            return
        }
        probes?.reset()
        let settings = AppAgentEndpointSettings()
        editor.clear()
        servicePicker.setCustomEndpoints([])
        servicePicker.render(editor.service)
        resetModelSearch()
        form.display(address: "", editableKey: "")
        tableView.reloadData()
        onSave?(settings)
        dismiss(animated: true)
    }

    // MARK: - 模型筛选与优先级

    private func configureModelsHeader() {
        listHeader.imageFilter.addTarget(self, action: #selector(toggleImageFilter), for: .touchUpInside)
        listHeader.testListButton.addTarget(self, action: #selector(didTapRetest), for: .touchUpInside)
        listHeader.testSelectedButton.addTarget(self, action: #selector(didTapTestSelected), for: .touchUpInside)
        configureField(listHeader.search, placeholder: "搜索模型名称或协议", secure: false)
        listHeader.search.addTarget(self, action: #selector(modelSearchChanged), for: .editingChanged)
        listHeader.search.addTarget(self, action: #selector(revealModelSearch), for: .editingDidBegin)
        listHeader.search.addTarget(self, action: #selector(endModelSearchEditing), for: .editingDidEnd)
    }

    private func updateModelActions() {
        if appliesChangesImmediately {
            updateLoadButton()
            form.refreshButton.isEnabled = !progress.running
        } else if importOptions != nil {
            navigationItem.rightBarButtonItem?.isEnabled = editor.models.rows.contains(where: \.enabled)
        }
        listHeader.render(editor.models, message: statusMessage, loaded: editor.canUseCatalog, progress: progress)
    }

    @objc private func toggleImageFilter() {
        listHeader.imageFilter.isSelected.toggle()
        modelSearchChanged()
    }

    private func resetModelSearch() {
        listHeader.imageFilter.isSelected = false
        listHeader.search.text = nil
        rebuildMatches()
    }

    @objc private func revealModelSearch() {
        tableView.layoutIfNeeded()
        let header = tableView.rectForHeader(inSection: Section.models.rawValue)
        let top = header.minY - tableView.adjustedContentInset.top
        if listHeader.search.isFirstResponder {
            // 结果变少时仍为输入框留出滚动空间，避免输入期间随列表高度跳动。
            let extra = max(0, top + tableView.bounds.height - tableView.contentSize.height)
            if abs(tableView.contentInset.bottom - extra) > 0.5 {
                tableView.contentInset.bottom = extra
            }
        }
        let limit = tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height
        tableView.setContentOffset(CGPoint(x: 0, y: max(-tableView.adjustedContentInset.top, min(top, limit))), animated: false)
    }

    @objc private func endModelSearchEditing() {
        tableView.contentInset.bottom = 0
    }

    @objc private func modelSearchChanged() {
        guard listHeader.search.markedTextRange == nil else {
            return
        }
        cancelRowReorderIfNeeded()
        let wasFiltering = editor.models.matches != nil
        rebuildMatches()
        if wasFiltering && editor.models.matches == nil {
            sortModelRows(byLatency: true)
        }
        refreshModels()
        revealModelSearch()
    }

    private func rebuildMatches() {
        editor.models.filter(listHeader.search.text ?? "", keepingOrder: appliesChangesImmediately,
                             imagesOnly: listHeader.imageFilter.isSelected)
    }

    private func refreshModels() {
        updateModelActions()
        let section = Section.models.rawValue
        guard listHeader.search.isFirstResponder else {
            tableView.reloadSections(IndexSet(integer: section), with: .none)
            return
        }

        // 输入时仅更换结果行，保留搜索框、输入法和光标。
        let old = tableView.numberOfRows(inSection: section)
        let new = editor.models.visibleModelCount + 1
        let changed = tableView.indexPathsForVisibleRows?.filter {
            $0.section == section && $0.row < min(old, new)
        } ?? []
        let delta = (min(old, new)..<max(old, new)).map {
            IndexPath(row: $0, section: section)
        }
        UIView.performWithoutAnimation {
            tableView.performBatchUpdates {
                if new > old {
                    tableView.insertRows(at: delta, with: .none)
                } else if new < old {
                    tableView.deleteRows(at: delta, with: .none)
                }
                tableView.reloadRows(at: changed, with: .none)
            }
        }
    }

    // MARK: - 探查接口 + 并行实测

    @objc private func didTapProbe() {
        runProbe(refetchList: true)
    }

    private var selectionHint: String? {
        editor.models.selectedRows.isEmpty ? "请选择模型，选中后立即生效。" : nil
    }

    @objc private func didTapRetest() {
        if progress.running {
            if appliesChangesImmediately && !loadingCatalog {
                probes?.stop(editor.draft.endpointID)

                // 有已选模型时由“继续测速”按钮提示暂停，不额外插入一行。
                statusMessage = selectionHint == nil ? nil : "已停止，保留已完成的结果。"
            } else {
                cancelProbe()
                statusMessage = appliesChangesImmediately ? nil : "已停止检测。可重新获取列表或手动选择模型。"
            }
            setBusy(false)
        } else {
            runProbe(refetchList: false)
        }
    }

    @objc private func didTapTestSelected() {
        runProbe(refetchList: false, selectedOnly: true)
    }

    func runProbe(refetchList: Bool, selectedOnly: Bool = false, only candidate: AppAgentModelCandidate? = nil) {
        view.endEditing(true)
        commitEndpointEdit()
        let settings = editor.settings
        guard settings.hasUsableBaseURL else {
            showAlert("接口地址无效", "请填写 HTTP(S) 接口根地址，不含账号、查询参数或片段。")
            return
        }
        guard settings.hasUsableAPIKey else {
            showAlert("信息不完整", "请先填写 API Key。")
            return
        }
        guard !progress.running else {
            return
        }
        let live = appliesChangesImmediately
        if live {
            pendingProbeRefresh?.cancel()
            pendingProbeRefresh = nil
            statusMessage = refetchList ? "正在加载模型列表…" : selectionHint
            if !refetchList {
                resumeOrStartProbes(settings)
                return
            }
        }
        let targets = live ? [] : candidate.map {
            [$0]
        } ?? draftTargets(refetchList: refetchList, selectedOnly: selectedOnly)
        loadingCatalog = live && refetchList
        progress.total = 0
        progress.completed = 0
        setBusy(true)

        let protocols = editor.service.protocols
        let bypassCache = readOnlyCredentials
        pageTask = Task { @MainActor [weak self, pageProbe] in
            var pending = targets
            if refetchList {
                do {
                    let catalog = try await pageProbe.catalog(for: settings, protocols: protocols, bypassCache: bypassCache)
                    guard !Task.isCancelled else {
                        return
                    }
                    if live {
                        guard !catalog.isEmpty else {
                            throw AppAgentModelDiscovery.DiscoveryError.emptyResult
                        }
                        let work = self?.applyLiveCatalog(catalog, settings: settings)
                        await work?.value
                        return
                    }
                    pending = self?.mergeDraftCatalog(catalog, targets: targets) ?? []
                } catch {
                    if !Task.isCancelled {
                        self?.catalogFailed(error)
                    }
                    return
                }
            }
            if !pending.isEmpty && !Task.isCancelled {
                self?.beginDraftTesting(pending)
                for await result in pageProbe.results(for: pending, settings: settings) {
                    guard !Task.isCancelled else {
                        return
                    }
                    self?.applyAvailability(result)
                }
            }
            if !Task.isCancelled {
                self?.finishDraftTesting()
            }
        }
    }

    // MARK: - 手动保存和授权导入

    private func draftTargets(refetchList: Bool, selectedOnly: Bool) -> [AppAgentModelCandidate] {
        // 点击时固定本轮候选，切换关键词不会改变已提交的测试范围。
        cancelRowReorderIfNeeded()
        if editor.models.matches == nil {
            sortModelRows(byLatency: false)
        }
        suggesting = false
        if importOptions != nil {
            statusMessage = refetchList ? "正在获取模型列表…" : "正在测试所选范围，可随时停止。"
        }
        return editor.models.testCandidates(selectedOnly: refetchList || selectedOnly)
    }

    private func mergeDraftCatalog(_ catalog: [AppAgentModelCandidate], targets: [AppAgentModelCandidate])
        -> [AppAgentModelCandidate] {
        cancelRowReorderIfNeeded()
        editor.models.merge(catalog)
        var pending = targets
        if let options = importOptions, !options.userSelected, targets.isEmpty {
            pending = options.suggestions(in: catalog)
            suggesting = !pending.isEmpty
            editor.models.prioritize(pending)
        }
        rebuildMatches()
        refreshModels()
        return pending
    }

    private func beginDraftTesting(_ candidates: [AppAgentModelCandidate]) {
        if importOptions != nil {
            statusMessage = suggesting
                ? "正在测试推荐模型，可随时改选或停止。" : "正在测试模型，可随时改选或停止。"
            form.probeButton.configuration?.title = "正在测试模型…"
        }
        cancelRowReorderIfNeeded()
        progress.total = candidates.count
        editor.models.startTesting(candidates)
        refreshModels()
    }

    private func finishDraftTesting() {
        updateProbeControls(false)
        if editor.models.matches == nil {
            sortModelRows(byLatency: true)
        }
        if importOptions != nil {
            if suggesting && editor.models.selectedRows.isEmpty {
                statusMessage = "推荐模型未通过验证，请选择其他模型。"
            } else if editor.models.selectedRows.isEmpty {
                statusMessage = "请选择模型，可先测试再保存。"
            } else if !suggesting {
                statusMessage = "首个已选模型为默认模型，确认后点「保存」。"
            }
        }
        suggesting = false
        pageTask = nil
        refreshModels()
    }

    // MARK: - 即时配置。目录请求随页面取消，测速由 Agent 管理。

    private func restoreLiveProbes() {
        let settings = editor.draft.normalized
        guard settings.hasUsableAPIKey, let snapshot = probes?.restore(settings), !snapshot.catalog.isEmpty else {
            return
        }
        autoLoadPending = false
        editor.restoreCatalog(snapshot, for: settings)
        observeLiveProbes(settings)
        receive(snapshot, restoring: true)
        statusMessage = selectionHint
    }

    private func observeLiveProbes(_ settings: AppAgentEndpointSettings) {
        let endpoint = settings.endpointID
        probes?.observe(observationID) { [weak self] id, snapshot in
            guard id == endpoint, let self, self.editor.canUseCatalog, !self.loadingCatalog else {
                return
            }
            guard let snapshot else {
                self.invalidateProbe()
                return
            }
            self.receive(snapshot)
        }
    }

    private func receive(_ snapshot: ModelProbeSnapshot, restoring: Bool = false) {
        progress.total = snapshot.catalog.count
        progress.completed = snapshot.results.count
        progress.paused = snapshot.paused
        editor.models.apply(snapshot)
        updateProbeControls(snapshot.running)
        if restoring {
            sortModelRows(byLatency: true)
            rebuildMatches()
        } else {
            updateModelActions()
            refreshLiveResults()
        }
    }

    private func resumeOrStartProbes(_ settings: AppAgentEndpointSettings) {
        if probes?.restore(settings)?.catalog.isEmpty != false {
            probes?.updateCatalog(editor.models.rows.map(\.candidate), settings: settings, saved: editor.applied == settings)
        }
        observeLiveProbes(settings)
        startLiveProbes(settings, resume: progress.paused)
    }

    @discardableResult
    private func startLiveProbes(_ settings: AppAgentEndpointSettings, resume: Bool) -> Task<Void, Never>? {
        probes?.start(settings, resume: resume, limit: liveProbeLimit, probe: probeLiveModel)
    }

    private func applyLiveCatalog(_ candidates: [AppAgentModelCandidate],
                                  settings: AppAgentEndpointSettings) -> Task<Void, Never>? {
        let firstLoad = editor.loaded == nil
        let existing = Set(editor.models.rows.map(\.candidate))
        defer {
            if !Task.isCancelled {
                pageTask = nil
                loadingCatalog = false
                setBusy(probes?.activeEndpoint == settings.endpointID && editor.canUseCatalog)
            }
        }
        cancelRowReorderIfNeeded()
        let previous = editor
        editor.loadCatalog(candidates, for: settings)
        if !editor.models.selectedRows.isEmpty && !applySelection() {
            editor = previous
            statusMessage = "未能应用，原配置未变。"
            return nil
        }
        statusMessage = selectionHint
        sortModelRows(byLatency: true)
        loadingCatalog = false
        rebuildMatches()
        setConnectionExpanded(false)
        let applied = editor.settings
        probes?.updateCatalog(editor.models.rows.map(\.candidate), settings: applied, saved: editor.applied == applied,
                              authorizationName: editor.authorizationName)
        observeLiveProbes(applied)
        if firstLoad {
            return startLiveProbes(applied, resume: false)
        }
        let added = Set(candidates).subtracting(existing)
        if !added.isEmpty, probes?.restore(applied)?.paused != true {
            return probes?.start(applied, resume: true, limit: liveProbeLimit, only: added, probe: probeLiveModel)
        }
        if let snapshot = probes?.restore(applied) {
            receive(snapshot)
        }
        return nil
    }

    private func catalogFailed(_ error: Error) {
        pageTask = nil
        loadingCatalog = false
        if appliesChangesImmediately {
            switch error as? AppAgentModelDiscovery.DiscoveryError {
            case .http(401, _), .http(403, _):
                statusMessage = readOnlyCredentials
                    ? "无法访问模型，请重新授权。" : "无法加载，请检查 API Key 和访问权限。"
            case .emptyResult:
                statusMessage = "未找到可用模型，请检查接口权限。"
            case .timeout, .transport:
                statusMessage = "连接失败，请检查网络后重试。"
            default:
                statusMessage = "未能加载模型列表，请重试。"
            }
        } else if importOptions != nil {
            statusMessage = Self.importFailure(error)
        } else {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            promptManualAdd(afterFailure: message)
        }
        setBusy(false)
    }

    // 按住、滚动或拖动时不改变行号。结果继续回填、队列继续补位，松手后一次更新可见行。
    private func refreshLiveResults() {
        guard pendingProbeRefresh == nil else {
            return
        }
        if tableView.isTracking || tableView.isDragging || tableView.isDecelerating ||
            tableView.hasUncommittedUpdates || isHighlightingModel {
            pendingProbeRefresh = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 80_000_000)
                } catch {
                    return
                }
                self?.pendingProbeRefresh = nil
                self?.refreshLiveResults()
            }
            return
        }
        if canRankResults {
            sortModelRows(byLatency: true)
        }
        if canRankResults || listHeader.imageFilter.isSelected {
            rebuildMatches()
        }
        if listHeader.imageFilter.isSelected {
            refreshModels()
            return
        }
        let paths = tableView.indexPathsForVisibleRows?.filter {
            $0.section == Section.models.rawValue && $0.row < editor.models.visibleModelCount
        } ?? []
        guard !paths.isEmpty else {
            return
        }
        UIView.performWithoutAnimation {
            tableView.reloadRows(at: paths, with: .none)
        }
    }

    private static func importFailure(_ error: Error) -> String {
        switch error as? AppAgentModelDiscovery.DiscoveryError {
        case .http(401, _), .http(403, _): return "无法访问模型列表，请检查权限或重新授权。"
        case .timeout, .transport: return "连接失败，请检查网络后重新获取列表。"
        case .emptyResult: return "接口未返回模型，可重新获取或手动添加。"
        default: return "未能获取模型列表，请重试或手动添加。"
        }
    }

    /// 勾选、手动添加和拖动共用一次提交。即时保存失败时恢复操作前的列表。
    @discardableResult
    private func changeSelection(_ change: (inout AppAgentModelList) -> Void) -> Bool {
        let before = editor.models
        change(&editor.models)
        if appliesChangesImmediately {
            guard applySelection() else {
                editor.models = before
                return false
            }
            statusMessage = selectionHint
        } else if importOptions != nil {
            importOptions?.userSelected = true
            suggesting = false
            statusMessage = editor.models.selectedRows.isEmpty ? "请选择要使用的模型。" : "已按你的选择更新，确认后点「保存」。"
        }
        return true
    }

    private func cancelProbe(clearResults: Bool = false) {
        isHighlightingModel = false
        pendingProbeRefresh?.cancel()
        pendingProbeRefresh = nil
        progress.paused = false
        suggesting = false
        loadingCatalog = false
        probes?.detach(observationID)
        pageTask?.cancel()
        pageTask = nil
        editor.models.stopTesting(clearResults: clearResults)
    }

    private func invalidateProbe(reloadRows: Bool = true) {
        // 接口或凭据改变后，旧结果不能继续展示。
        cancelProbe(clearResults: true)
        if isViewLoaded {
            updateProbeControls(false)

            // 切换或清空接口时由 reloadData 统一刷新，避免旧模型行在新分区上残留。
            if reloadRows {
                refreshModels()
            }
        }
    }

    private func applyAvailability(_ result: AppAgentModelAvailability) {
        cancelRowReorderIfNeeded()
        guard let index = editor.models.record(result) else {
            return
        }
        progress.completed += 1
        listHeader.updateProgress(progress, matches: editor.models.matches)
        if suggesting, result.isAvailable, case .verified = result.toolCheck, editor.models.selectedRows.isEmpty {
            editor.models.toggle(index)
            statusMessage = "已预选通过验证的模型，可改选或直接保存。"
            if editor.models.matches == nil {
                sortModelRows(byLatency: false)
            }
            refreshModels()
            return
        }
        if listHeader.imageFilter.isSelected {
            rebuildMatches()
            refreshModels()
            return
        }
        updateModelActions()
        let row = editor.models.matches == nil ? index : editor.models.matches?.firstIndex(of: index)
        if let row {
            let path = IndexPath(row: row, section: Section.models.rawValue)
            if tableView.cellForRow(at: path) != nil {
                tableView.reloadRows(at: [path], with: .none)
            }
        }
    }

    private func setBusy(_ busy: Bool) {
        updateProbeControls(busy)
        refreshModels()
    }

    private func updateProbeControls(_ busy: Bool) {
        progress.running = busy
        form.probeButton.isEnabled = !busy
        if appliesChangesImmediately {
            updateLoadButton()
            form.probeButton.configuration?.showsActivityIndicator = busy && loadingCatalog
            form.probeButton.configuration?.title = busy && loadingCatalog ? "加载中…" : "加载"
            form.refreshButton.isEnabled = !busy
            return
        }
        form.probeButton.configuration?.showsActivityIndicator = busy
        if importOptions != nil {
            form.probeButton.configuration?.title = busy ? "正在连接…" : "刷新列表并测试已选模型"
        } else {
            form.probeButton.configuration?.title = busy ? "正在检测…" : "获取列表并测试已选模型"
        }
        cancelRowReorderIfNeeded()
    }

    /// 探查结果异步回来时用户可能正拖着某行：先退出再进入编辑态结束这次拖拽，再刷新列表。
    /// 拖拽未提交时刷新会让 UIKit 对同一行既保留拖拽动画又插入新行而崩溃。
    private func cancelRowReorderIfNeeded() {
        guard tableView.hasUncommittedUpdates else {
            return
        }
        tableView.setEditing(false, animated: false)
        tableView.setEditing(true, animated: false)
    }

    /// 测速中或暂停时，勾选、搜索和恢复页面只调整已选项，未选项保持原顺序。
    private var canRankResults: Bool {
        let testing = progress.running && !loadingCatalog
        return !testing && !progress.paused
    }

    private func sortModelRows(byLatency: Bool) {
        editor.models.sort(byLatency: byLatency && canRankResults, live: appliesChangesImmediately)
    }

    /// 探查失败、或接口没列出想用的模型时，手动补一条（需指定协议）。
    private func promptManualAdd(afterFailure message: String?) {
        let title = message == nil ? "手动添加模型" : "探查失败"
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let suggestedID = editor.models.matches?.isEmpty == true ? listHeader.search.text : nil
        alert.addTextField {
            $0.text = suggestedID
            $0.placeholder = "模型 id，如 gpt-4o"
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        for proto in editor.service.protocols {
            let action = UIAlertAction(
                title: editor.service == .custom ? "添加（\(AppAgentModelList.protocolDisplayName(proto))）" : "添加模型", style: .default
            ) { [weak self, weak alert] _ in
                let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let self = self, let text = text, !text.isEmpty else {
                    return
                }
                self.addManualRow(modelId: text, apiProtocol: proto)
            }
            alert.addAction(action)
        }
        present(alert, animated: true)
    }

    private func testNewSelection(_ candidate: AppAgentModelCandidate) {
        guard !progress.paused, let row = editor.models.rows.first(where: {
            $0.candidate == candidate
        }),
              case .untested = row.probe, row.imageCheck == .untested else {
            return
        }
        let settings = editor.settings
        if appliesChangesImmediately {
            if probes?.restore(settings)?.catalog.isEmpty != false {
                probes?.updateCatalog(editor.models.rows.map(\.candidate), settings: settings, saved: true)
            }
            observeLiveProbes(settings)
            probes?.start(settings, resume: true, limit: liveProbeLimit, only: [candidate], probe: probeLiveModel)
        } else if !progress.running && settings.isUsable {
            runProbe(refetchList: false, only: row.candidate)
        }
    }

    private func addManualRow(modelId: String, apiProtocol: APIProtocol) {
        guard changeSelection({
            $0.select(.init(modelId: modelId, apiProtocol: apiProtocol))
        }) else {
            return
        }
        if appliesChangesImmediately {
            progress.total = editor.models.rows.count
        }
        resetModelSearch()
        testNewSelection(.init(modelId: modelId, apiProtocol: apiProtocol))
        sortModelRows(byLatency: appliesChangesImmediately)
        refreshModels()
    }
}

extension AppAgentSettingsViewController: UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {

    public func numberOfSections(in tableView: UITableView) -> Int {
        importOptions == nil && !appliesChangesImmediately ? Section.allCases.count : Section.clear.rawValue
    }

    public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section)! {
        case .endpoint: return connectionExpanded ? (editor.service == .custom ? 3 : 2) : 0
        case .models: return showsModels ? editor.models.visibleModelCount + 1 : 0 // +1 = 手动添加
        case .clear: return 1
        }
    }

    public func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        if appliesChangesImmediately {
            if section == Section.endpoint.rawValue && !needsConnectionHeader {
                return 18
            }
            if section == Section.models.rawValue && !showsModels && !showsLoadError {
                return .leastNormalMagnitude
            }
        }
        return Section(rawValue: section) == .clear ? 12 : UITableView.automaticDimension
    }

    public func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let part = Section(rawValue: section)
        guard part != .clear else {
            return nil
        }
        if part == .models {
            guard showsModels else {
                guard showsLoadError else {
                    return nil
                }
                let error = UILabel()
                error.text = statusMessage
                error.font = .preferredFont(forTextStyle: .subheadline)
                error.textColor = AppAgentAppearance.errorText
                error.numberOfLines = 0
                error.accessibilityIdentifier = "appagent_load_error"
                return error
            }
            updateModelActions()
            return listHeader
        }
        if appliesChangesImmediately && !needsConnectionHeader {
            return nil
        }
        let endpoints = editor.service == .custom && importOptions == nil ? servicePicker.endpointsButton : nil
        return form.header(expanded: connectionExpanded, loaded: editor.loaded != nil,
                           name: editor.service.title, authorization: editor.authorizationName,
                           summary: connectionSummary, endpoints: endpoints)
    }

    public func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if appliesChangesImmediately {
            if section == Section.endpoint.rawValue && !connectionExpanded {
                return "刷新只测速新增模型，保留已选顺序。测速使用内置测试图，可能产生费用。"
            }
            return nil
        }
        switch Section(rawValue: section)! {
        case .endpoint:
            if importOptions != nil {
                return "点「保存」后启用，取消将保留原配置。"
            }
            let hint: String
            switch editor.service {
            case .openAI: hint = "使用 OpenAI API Key 连接 api.openai.com。"
            case .claude: hint = "使用 Anthropic Console 的 API Key，连接 api.anthropic.com。"
            case .custom: hint = "支持兼容网关。"
            }
            return hint + "各接口分别保存，点「保存」切换到当前接口。"
        case .models:
            if importOptions != nil {
                return nil
            }
            return editor.models.rows.isEmpty ? "探测后选择要使用的模型，也可以手动添加。" : "首个已选模型为默认模型。清空搜索后，可拖动调整优先级。"
        case .clear:
            return nil
        }
    }

    public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch Section(rawValue: indexPath.section)! {
        case .endpoint:
            return form.cell(row: indexPath.row, custom: editor.service == .custom,
                             hasKey: editor.draft.hasUsableAPIKey, width: view.bounds.width)
        case .models:
            if indexPath.row == editor.models.visibleModelCount {
                return AppAgentModelCell.addModel(noMatches: editor.models.matches?.isEmpty == true)
            }
            let row = editor.models.rows[editor.models.matches?[indexPath.row] ?? indexPath.row]
            return AppAgentModelCell.make(row: row, rank: editor.models.rank(of: row),
                                          live: appliesChangesImmediately,
                                          compactStatus: appliesChangesImmediately && !canRankResults,
                                          movable: self.tableView(tableView, canMoveRowAt: indexPath))
        case .clear:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.backgroundColor = AppAgentAppearance.inputBarBackground
            cell.textLabel?.text = "清除所有模型配置"
            cell.textLabel?.textColor = .systemRed
            cell.accessibilityIdentifier = "appagent_clear_model_configuration"
            return cell
        }
    }

    // 按下到松开期间固定行顺序，避免刚测完的候选移动到手指下方。
    public func tableView(_ tableView: UITableView, didHighlightRowAt indexPath: IndexPath) {
        isHighlightingModel = indexPath.section == Section.models.rawValue
    }

    public func tableView(_ tableView: UITableView, didUnhighlightRowAt indexPath: IndexPath) {
        isHighlightingModel = false
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if Section(rawValue: indexPath.section) == .clear {
            view.endEditing(true)
            present(makeClearConfirmation(), animated: true)
            return
        }
        guard Section(rawValue: indexPath.section) == .models else {
            return
        }
        if appliesChangesImmediately && (!editor.canUseCatalog || (progress.running && loadingCatalog)) {
            showAlert("请先加载模型列表", "加载成功后即可选择模型。")
            return
        }
        if indexPath.row == editor.models.visibleModelCount {
            view.endEditing(true)
            promptManualAdd(afterFailure: nil)
            return
        }
        let index = editor.models.matches?[indexPath.row] ?? indexPath.row
        let selecting = !editor.models.rows[index].enabled
        guard changeSelection({
            $0.toggle(index)
        }) else {
            return
        }
        if selecting {
            testNewSelection(editor.models.rows[index].candidate)
        }
        if appliesChangesImmediately {
            sortModelRows(byLatency: true)
            rebuildMatches()
        } else if selecting && editor.models.matches == nil {
            sortModelRows(byLatency: false)
        }
        refreshModels()
    }

    // MARK: - 拖拽调整优先级（常驻编辑态，勾选仍走点击）

    public func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        editor.models.matches == nil && indexPath.section == Section.models.rawValue && indexPath.row < editor.models.rows.count
    }

    public func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        .none
    }

    public func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool {
        false
    }

    public func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        guard editor.models.matches == nil, indexPath.section == Section.models.rawValue, editor.models.rows.indices.contains(indexPath.row) else {
            return false
        }
        return !appliesChangesImmediately || (editor.canUseCatalog && !loadingCatalog && editor.models.rows[indexPath.row].enabled && editor.models.selectedRows.count > 1)
    }

    public func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        guard editor.models.matches == nil else {
            return sourceIndexPath
        }
        if appliesChangesImmediately {
            guard self.tableView(tableView, canMoveRowAt: sourceIndexPath) else {
                return sourceIndexPath
            }
            let last = editor.models.selectedRows.count - 1
            let destination = proposed.section < Section.models.rawValue ? 0 : min(proposed.row, last)
            return IndexPath(row: proposed.section > Section.models.rawValue ? last : destination, section: Section.models.rawValue)
        }
        guard proposed.section == Section.models.rawValue else {
            return IndexPath(row: max(0, editor.models.rows.count - 1), section: Section.models.rawValue)
        }
        return IndexPath(row: min(proposed.row, editor.models.rows.count - 1), section: Section.models.rawValue)
    }

    public func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard editor.models.matches == nil, editor.models.rows.indices.contains(sourceIndexPath.row) else {
            return
        }
        guard self.tableView(tableView, canMoveRowAt: sourceIndexPath) else {
            return
        }
        let count = appliesChangesImmediately ? editor.models.selectedRows.count : editor.models.rows.count
        let destination = min(destinationIndexPath.row, count - 1)
        changeSelection {
            $0.move(from: sourceIndexPath.row, to: destination)
        }
        updateModelActions()
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            if self.appliesChangesImmediately {
                self.refreshLiveResults()
            } else {
                self.tableView.reloadSections(IndexSet(integer: Section.models.rawValue), with: .none)
            }
        }
    }

    // MARK: - UITextFieldDelegate

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}

extension AppAgentSettingsViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current = touch.view
        while let item = current {
            if item is UITextField {
                return false
            }
            current = item.superview
        }
        return true
    }
}
#endif
