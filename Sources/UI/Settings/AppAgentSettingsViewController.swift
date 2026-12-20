//
//  AppAgentSettingsViewController.swift
//  AppAgentUI
//
//  官方服务预设与自定义网关共享宿主的端点配置。探测、选用及排序在草稿中进行，
//  保存成功后才将默认和备选模型应用到会话。
//

#if canImport(UIKit)
import UIKit

public final class AppAgentSettingsViewController: UIViewController {

    /// 保存或确认清除成功后回调，此时已写入本地存储。
    /// 清除传入空配置；调用方必须同样应用到运行时，不能按 isUsable 过滤。
    public var onSave: ((AppAgentEndpointSettings) -> Void)?

    /// 展示前开启。加载成功后，用户的选择和优先级变更立即写入并通过 onSave 通知宿主。
    public var appliesChangesImmediately = false
    private var connectionExpanded = true
    private var loadedConnection: AppAgentEndpointSettings?
    private var appliedSettings: AppAgentEndpointSettings?
    private let refreshButton = UIButton(type: .system)
    private weak var summaryButton: UIButton?
    /// 授权凭据只绑定初始的自定义接口。切换服务后，其他表单仍使用各自的草稿。
    private var authorizedEndpoint: (id: String, name: String)?
    private var autoLoadPending = false
    private var usesAuthorizedEndpoint: Bool {
        service == .custom && authorizedEndpoint?.id == draftID
    }
    private var readOnlyCredentials: Bool {
        importOptions != nil || usesAuthorizedEndpoint
    }

    private var showsModels: Bool {
        !appliesChangesImmediately || (canUseCatalog && !models.rows.isEmpty)
    }
    private var showsLoadError: Bool {
        !showsModels && !isBusy && importStatus.text?.isEmpty == false
    }
    private var loadingCatalog = false
    private var canUseCatalog: Bool {
        guard let loadedConnection else {
            return false
        }
        return loadedConnection.endpointID == draft.endpointID &&
            loadedConnection.apiKey == draft.normalized.apiKey && loadedConnection.customHeaders == draft.customHeaders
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

    private var importOptions: ImportOptions?
    private let importStatus = UILabel()
    private var suggesting = false
    private var draft: AppAgentEndpointSettings
    private var credentialBaseURL: String
    private var service: AppAgentModelService
    private var models: AppAgentModelList
    private let modelSearch = UISearchTextField()
    private let testSelectedButton = UIButton(type: .system)
    private let testListButton = UIButton(type: .system)
    private let modelsHeader = UIStackView()
    private var probeTotal = 0
    private var probeCompleted = 0
    private var canResumeProbe = false
    private var isHighlightingModel = false
    private var pendingProbeRefresh: Task<Void, Never>?
    private var savedEndpoints: [AppAgentEndpointSettings]
    private var draftID: String
    private struct ServiceDraft {
        let settings: AppAgentEndpointSettings
        let models: AppAgentModelList
        let loaded: AppAgentEndpointSettings?
    }
    // 同一个地址可以同时出现在只读授权入口和可编辑预设中，不能互用表单。
    private struct DraftKey: Hashable {
        let service: AppAgentModelService
        let endpoint: String
    }
    private var drafts: [DraftKey: ServiceDraft] = [:]

    private func serviceForEndpoint(_ endpoint: AppAgentEndpointSettings) -> AppAgentModelService {
        authorizedEndpoint?.id == endpoint.endpointID ? .custom : .initial(for: endpoint)
    }

    private var lastCustomID: String?
    private let servicePicker = AppAgentModelServicePicker()

    /// 探查 / 实测进行中，避免重复触发。
    private var isBusy = false
    private var probeGeneration = UUID()
    private var pageTask: Task<Void, Never>?
    var probeTask: Task<Void, Never>? {
        if let pageTask {
            return pageTask
        }
        guard appliesChangesImmediately, canUseCatalog, probes?.activeEndpoint == draft.endpointID else {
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

    // Replaceable persistence operations keep failure tests away from real credentials.
    var saveConfiguration: (AppAgentEndpointSettings) -> Bool = AppAgentSettingsStore.save
    var clearConfiguration: () -> Bool = AppAgentSettingsStore.clear

    // 网络依赖可替换，测试可以准确控制迟到结果，不访问真实接口。
    var discoverModelCandidates: @Sendable (AppAgentEndpointSettings, [APIProtocol]) async throws -> [AppAgentModelCandidate] = { settings, protocols in
        try await AppAgentModelDiscovery.discoverCandidates(
            baseURL: settings.baseURL, apiKey: settings.apiKey, candidateProtocols: protocols, customHeaders: settings.customHeaders
        )
    }
    var liveProbeLimit: Int?
    var probeLiveModel: AppAgentModelProbeManager.Probe?
    var probeModelAvailability: @Sendable (
        [AppAgentModelCandidate], AppAgentEndpointSettings,
        @escaping @Sendable (AppAgentModelAvailability) -> Void
    ) async -> Void = { candidates, settings, onResult in
        _ = await AppAgentModelDiscovery.probeAvailability(
            candidates: candidates, baseURL: settings.baseURL, apiKey: settings.apiKey,
            customHeaders: settings.customHeaders, contextWindow: settings.contextWindow,
            maxTokens: settings.maxTokens, onResult: onResult
        )
    }

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let baseURLField = UITextField()
    private let apiKeyField = UITextField()
    private let probeButton = UIButton(type: .system)
    private let apiKeyVisibilityButton = UIButton(type: .system)

    private enum Section: Int, CaseIterable {
        case endpoint, models, clear
    }

    private var openRecentEndpoint = false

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
        service = .custom
        authorizedEndpoint = (draftID, displayName)
        autoLoadPending = true
        savedEndpoints.append(contentsOf: AppAgentSettingsStore.savedEndpoints().filter {
            !$0.endpointID.isEmpty && $0.endpointID != settings.endpointID
        })
        appliesChangesImmediately = true
    }

    init(endpoints: [AppAgentEndpointSettings]) {
        savedEndpoints = endpoints
        var settings = endpoints.first ?? AppAgentEndpointSettings()

        // 宿主移除当前接口后，编辑器仍能找回已保存的 OpenAI 草稿，点保存才启用。
        if settings == AppAgentEndpointSettings(), let official = endpoints.first(where: { endpoint in
            !endpoint.baseURL.isEmpty && AppAgentModelService.initial(for: endpoint) == .openAI
        }) {
            settings = official
        }
        service = .initial(for: settings)
        draft = settings
        if settings == AppAgentEndpointSettings() {
            draft.baseURL = service.baseURL
        }
        credentialBaseURL = draft.baseURL
        draftID = draft.endpointID
        models = AppAgentModelList(settings)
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

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消", style: .plain, target: self, action: #selector(didTapCancel)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "保存", style: .done, target: self, action: #selector(didTapSave)
        )

        if appliesChangesImmediately {
            if !boundToAgent {
                localProbes = AppAgentModelProbeManager()
                probes = localProbes
            }
            // 从通用设置进入时优先展示正在测速的接口。授权草稿仍按只读凭据处理。
            if let pending = probes?.pendingSetup,
               (openRecentEndpoint && (probes?.activeEndpoint == pending.settings.endpointID || !draft.hasUsableAPIKey))
                || (!draft.hasUsableAPIKey && draft.endpointID == pending.settings.endpointID) {
                draft = pending.settings
                if let name = pending.authorizationName {
                    authorizedEndpoint = (pending.settings.endpointID, name)
                }
            } else if openRecentEndpoint, let active = probes?.activeEndpoint,
                      let saved = savedEndpoints.first(where: {
                          $0.endpointID == active
                      }) {
                draft = saved
            }
            draftID = draft.endpointID
            credentialBaseURL = draft.baseURL
            service = serviceForEndpoint(draft)
            models = AppAgentModelList(draft)
            if !readOnlyCredentials, draft.isUsable {
                loadedConnection = draft.normalized
                appliedSettings = draft.normalized
            }
            restoreLiveProbes()
            connectionExpanded = loadedConnection == nil
            let close = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(didTapCancel))
            close.accessibilityLabel = "关闭"
            navigationItem.leftBarButtonItem = close
            navigationItem.rightBarButtonItem = nil
            if !readOnlyCredentials, savedEndpoints.contains(where: \.hasUsableAPIKey) {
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
            refreshButton.setContentHuggingPriority(.required, for: .horizontal)
            refreshButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            refreshButton.setTitle(" 刷新模型列表", for: .normal)
            refreshButton.setImage(UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14)), for: .normal)
            refreshButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            refreshButton.tintColor = Self.connectionTint
            refreshButton.accessibilityHint = "只更新列表，保留已选模型和顺序"
            refreshButton.addTarget(self, action: #selector(didTapProbe), for: .touchUpInside)
            let tap = UITapGestureRecognizer(target: self, action: #selector(endFieldEditing))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
        }

        // 仅当宿主注册了多个语音引擎时保留选择入口。
        if AppAgentVoiceRecognitionCentral.default.engines.count > 1 {
            let voice = UIBarButtonItem(image: UIImage(systemName: "mic"), style: .plain,
                                        target: self, action: #selector(openVoiceSettings))
            voice.accessibilityLabel = "语音识别"
            navigationItem.rightBarButtonItems = (navigationItem.rightBarButtonItems ?? []) + [voice]
        }

        configureModelsHeader()
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.keyboardDismissMode = appliesChangesImmediately ? .onDrag : .interactive
        tableView.dataSource = self
        tableView.delegate = self
        tableView.allowsSelectionDuringEditing = true
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        tableView.sectionHeaderTopPadding = 0
        servicePicker.onSelect = { [weak self] service in
            self?.selectService(service)
        }
        let custom = savedEndpoints.filter {
            serviceForEndpoint($0) == .custom && (!appliesChangesImmediately || $0.hasUsableAPIKey)
        }
        servicePicker.setCustomEndpoints(custom)
        servicePicker.onSelectEndpoint = { [weak self] id in
            self?.selectService(.custom, endpointID: id)
        }
        if importOptions == nil {
            tableView.tableHeaderView = servicePicker
        }
        if appliesChangesImmediately {
            tableView.tintColor = Self.connectionTint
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

        configureField(baseURLField, placeholder: "https://example.com/v1", secure: false)
        baseURLField.keyboardType = .URL
        baseURLField.text = draft.baseURL
        baseURLField.addTarget(self, action: #selector(baseURLChanged), for: .editingChanged)
        baseURLField.addTarget(self, action: #selector(commitEndpointEdit), for: .editingDidEnd)

        configureField(apiKeyField, placeholder: "输入 API Key", secure: true)
        if !readOnlyCredentials {
            apiKeyField.text = draft.apiKey
        }
        apiKeyField.addTarget(self, action: #selector(apiKeyChanged), for: .editingChanged)

        apiKeyField.clearButtonMode = .never
        var probe = UIButton.Configuration.tinted()
        probe.title = "获取列表并测试已选模型"
        probe.image = UIImage(systemName: "waveform.path.ecg")
        probe.imagePadding = 8
        probe.baseForegroundColor = AppAgentAppearance.accent
        probe.cornerStyle = .medium
        if appliesChangesImmediately {
            probe = .filled()
            probe.title = "加载"
            probe.baseBackgroundColor = AppAgentModelServicePicker.buttonBlue
            probe.baseForegroundColor = .white
            probe.cornerStyle = .fixed
            probe.background.cornerRadius = 14
            probe.imagePadding = 7
            probeButton.configurationUpdateHandler = { button in
                guard var config = button.configuration else {
                    return
                }
                let active = button.isEnabled || config.showsActivityIndicator
                config.background.backgroundColor = active ? AppAgentModelServicePicker.buttonBlue : AppAgentModelServicePicker.blue.withAlphaComponent(0.10)
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                    var result = attributes
                    result.font = .preferredFont(forTextStyle: .headline)
                    result.foregroundColor = active ? .white : AppAgentModelServicePicker.blue
                    return result
                }
                button.configuration = config
            }
        }
        probeButton.configuration = probe
        probeButton.accessibilityIdentifier = "appagent_discover_models"
        probeButton.addTarget(self, action: #selector(didTapProbe), for: .touchUpInside)
        apiKeyVisibilityButton.accessibilityIdentifier = "appagent_toggle_api_key_visibility"
        apiKeyVisibilityButton.addTarget(self, action: #selector(toggleAPIKeyVisibility), for: .touchUpInside)
        apiKeyField.rightView = apiKeyVisibilityButton
        updateAPIKeyVisibility()
        NotificationCenter.default.addObserver(self, selector: #selector(concealAPIKey),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        if readOnlyCredentials {
            baseURLField.isUserInteractionEnabled = false
            if !appliesChangesImmediately {
                navigationItem.rightBarButtonItem?.isEnabled = !models.selectedRows.isEmpty
            }
        }
        servicePicker.render(service)
        if appliesChangesImmediately {
            updateModelActions()
        }
        updateLoadButton()
    }

    private func updateLoadButton() {
        guard appliesChangesImmediately else {
            return
        }
        let ready = draft.hasUsableBaseURL && draft.hasUsableAPIKey
        probeButton.isEnabled = ready && !isBusy
        probeButton.setNeedsUpdateConfiguration()
    }

    @objc private func openVoiceSettings() {
        navigationController?.pushViewController(AppAgentVoiceRecognitionSettingsViewController(), animated: true)
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 快捷授权命中缓存时仍需把宿主提供的原选择应用一次，沿用首次拉取目录后的回调。
        if usesAuthorizedEndpoint, !autoLoadPending, canUseCatalog, appliedSettings == nil, !models.selectedRows.isEmpty {
            applySelection()
        }
        guard (autoLoadPending && usesAuthorizedEndpoint) || importOptions?.started == false else {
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
        guard selected != service || endpointID != nil else {
            return
        }
        let requestedID = endpointID ?? (selected == .custom ? lastCustomID : nil)
        let saved = savedEndpoints.first { endpoint in
            serviceForEndpoint(endpoint) == selected
                && (requestedID == nil || requestedID == endpoint.endpointID)
                && !endpoint.baseURL.isEmpty
        }
        let id = requestedID ?? saved?.endpointID ?? selected.baseURL
        guard selected != service || id != draftID else {
            return
        }
        view.endEditing(true)
        // 取消页面发起的目录请求，解除对旧服务测速的订阅。
        cancelProbe()
        updateProbeControls(false)
        if models.matches != nil || appliesChangesImmediately {
            sortModelRows(byLatency: true)
        }
        drafts[DraftKey(service: service, endpoint: draftID)] = ServiceDraft(
            settings: currentSettings(), models: models, loaded: loadedConnection
        )
        if service == .custom {
            lastCustomID = draftID
        }
        service = selected
        draftID = id
        let initial = saved ?? AppAgentEndpointSettings(baseURL: selected.baseURL)
        let cached = drafts[DraftKey(service: selected, endpoint: id)]
        draft = cached?.settings ?? initial
        models = cached?.models ?? AppAgentModelList(initial)
        resetModelSearch()
        credentialBaseURL = draft.baseURL
        baseURLField.text = draft.baseURL
        baseURLField.isUserInteractionEnabled = !readOnlyCredentials
        apiKeyField.text = readOnlyCredentials ? nil : draft.apiKey
        concealAPIKey()
        if appliesChangesImmediately {
            if let cached {
                loadedConnection = cached.loaded
            } else {
                loadedConnection = saved?.isUsable == true && !usesAuthorizedEndpoint ? saved?.normalized : nil
            }
            importStatus.text = nil
            restoreLiveProbes()
            connectionExpanded = !canUseCatalog || models.rows.isEmpty
            updateModelActions()
        }
        servicePicker.render(selected)
        tableView.reloadData()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        concealAPIKey()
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

    // MARK: - Helpers

    private func configureField(_ field: UITextField, placeholder: String, secure: Bool) {
        field.placeholder = placeholder
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = AppAgentAppearance.primaryText
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.clearButtonMode = .whileEditing
        field.isSecureTextEntry = secure
        field.returnKeyType = .done
        field.delegate = self
    }

    private func currentSettings() -> AppAgentEndpointSettings {
        var settings = draft
        settings.enabledModels = models.enabledModels
        return settings
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    private static var connectionTint: UIColor {
        AppAgentModelServicePicker.blue
    }

    @objc private func endFieldEditing() {
        view.endEditing(true)
    }

    @objc private func toggleConnection() {
        view.endEditing(true)
        if connectionExpanded && !canUseCatalog && importOptions == nil {
            // 收起未加载的输入时恢复原凭据，避免把草稿用于下一次测速。
            guard let previous = loadedConnection else {
                return
            }
            invalidateProbe(reloadRows: false)
            draft = previous
            credentialBaseURL = draft.baseURL
            baseURLField.text = draft.baseURL
            apiKeyField.text = draft.apiKey
            importStatus.text = nil
            restoreLiveProbes()
        }
        // 展开和收起仅改变连接表单，保留当前模型、搜索条件和进行中的测速。
        setConnectionExpanded(!connectionExpanded)
    }

    private func setConnectionExpanded(_ expanded: Bool) {
        connectionExpanded = expanded
        concealAPIKey()
        tableView.reloadData()
        view.setNeedsLayout()
    }

    private var connectionSummary: String {
        appliedSettings == currentSettings().normalized && !models.selectedRows.isEmpty
            ? "已生效 · \(models.rows.count) 个模型" : "已加载 \(models.rows.count) 个模型"
    }

    private var needsConnectionHeader: Bool {
        !connectionExpanded || loadedConnection != nil || importOptions != nil ||
            (service == .custom && !servicePicker.endpointsButton.isHidden)
    }

    private func connectionHeader() -> UIView {
        let stack = UIStackView()
        stack.alignment = .center
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = .init(top: 10, leading: 0, bottom: 10, trailing: 0)
        let name = usesAuthorizedEndpoint ? (authorizedEndpoint?.name ?? service.title) : service.title
        if connectionExpanded && loadedConnection == nil {
            let title = UILabel()
            title.text = usesAuthorizedEndpoint ? name : "接口设置"
            title.font = .preferredFont(forTextStyle: .headline)
            title.textColor = AppAgentAppearance.primaryText
            stack.addArrangedSubview(title)
        } else {
            let heading = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.title = name
            if !connectionExpanded {
                summaryButton = heading
                config.subtitle = connectionSummary
            }
            config.image = UIImage(systemName: connectionExpanded ? "chevron.down" : "chevron.right")
            config.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .semibold)
            config.imagePadding = 8
            config.contentInsets = .init(top: 6, leading: 0, bottom: 6, trailing: 0)
            config.baseForegroundColor = Self.connectionTint
            config.titleAlignment = .leading
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = .preferredFont(forTextStyle: .headline)
                return result
            }
            config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = .preferredFont(forTextStyle: .footnote)
                result.foregroundColor = AppAgentAppearance.secondaryText
                return result
            }
            heading.configuration = config
            heading.contentHorizontalAlignment = .leading
            heading.accessibilityIdentifier = "appagent_connection_settings"
            heading.accessibilityValue = connectionExpanded ? "已展开" : "已收起"
            heading.accessibilityHint = connectionExpanded ? "收起连接设置" : "展开连接设置"
            heading.addTarget(self, action: #selector(toggleConnection), for: .touchUpInside)
            stack.addArrangedSubview(heading)
        }
        if !connectionExpanded {
            stack.addArrangedSubview(refreshButton)
        } else if service == .custom && importOptions == nil {
            stack.addArrangedSubview(servicePicker.endpointsButton)
        }
        return stack
    }

    @discardableResult
    private func applySelection() -> Bool {
        guard appliesChangesImmediately, canUseCatalog else {
            return false
        }
        let settings = currentSettings().normalized
        guard settings.isUsable || (settings.enabledModels.isEmpty && appliedSettings?.endpointID == settings.endpointID) else {
            return false
        }
        if settings == appliedSettings {
            return true
        }
        guard saveConfiguration(settings) else {
            showAlert("配置未生效", "无法保存模型配置，请重试。")
            return false
        }
        appliedSettings = settings
        loadedConnection = settings
        probes?.prioritize(settings, saved: true)
        summaryButton?.configuration?.subtitle = connectionSummary
        savedEndpoints.removeAll {
            $0.endpointID == settings.endpointID
        }
        savedEndpoints.insert(settings, at: 0)
        servicePicker.setCustomEndpoints(savedEndpoints.filter {
            serviceForEndpoint($0) == .custom
        })
        onSave?(settings)
        return true
    }

    // MARK: - Field / nav actions

    @objc private func toggleAPIKeyVisibility() {
        guard !readOnlyCredentials, apiKeyField.hasText else {
            return
        }
        let selection = apiKeyField.selectedTextRange
        apiKeyField.isSecureTextEntry.toggle()
        if let selection {
            apiKeyField.selectedTextRange = selection
        }
        updateAPIKeyVisibility()
    }

    @objc private func concealAPIKey() {
        apiKeyField.isSecureTextEntry = true
        updateAPIKeyVisibility()
    }

    private func updateAPIKeyVisibility() {
        let hidden = apiKeyField.isSecureTextEntry
        apiKeyField.rightViewMode = apiKeyField.hasText && !readOnlyCredentials ? .always : .never
        // 图标表示当前状态，读屏提示点按动作。缩小图标时保留原有触控范围。
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: hidden ? "eye.slash" : "eye")
        config.preferredSymbolConfigurationForImage = .init(pointSize: 14, weight: .regular)
        config.baseForegroundColor = AppAgentAppearance.secondaryText.withAlphaComponent(0.8)
        // UITextField 按按钮的拟合尺寸布局，内边距同时为小图标提供触控空间。
        config.contentInsets = .init(top: 16, leading: 40, bottom: 16, trailing: 12)
        apiKeyVisibilityButton.configuration = config
        apiKeyVisibilityButton.accessibilityLabel = hidden ? "显示 API Key" : "隐藏 API Key"
        apiKeyVisibilityButton.accessibilityValue = hidden ? "已隐藏" : "已显示"
    }

    @objc private func baseURLChanged() {
        let value = baseURLField.text ?? ""
        guard value != draft.baseURL else {
            return
        }
        if let loadedConnection {
            probes?.stop(loadedConnection.endpointID)
        }
        draft.baseURL = value
        if appliesChangesImmediately {
            importStatus.text = nil
        }
        resetModelSearch()
        invalidateProbe()
    }

    @objc private func commitEndpointEdit() {
        defer {
            credentialBaseURL = draft.baseURL
        }
        guard let previous = URLComponents(string: credentialBaseURL), previous.host != nil else {
            return
        }
        let next = URLComponents(string: draft.baseURL)
        if previous.scheme?.lowercased() != next?.scheme?.lowercased()
            || previous.host?.lowercased() != next?.host?.lowercased() || previous.port != next?.port {
            draft.customHeaders = [:]
            draft.apiKey = ""
            apiKeyField.text = ""
            concealAPIKey()
            updateLoadButton()
        }
    }

    @objc private func apiKeyChanged() {
        let value = apiKeyField.text ?? ""
        guard value != draft.apiKey else {
            return
        }
        if let loadedConnection {
            probes?.stop(loadedConnection.endpointID)
        }
        let wasEmpty = draft.apiKey.isEmpty
        draft.apiKey = value
        if value.isEmpty || wasEmpty {
            concealAPIKey()
        }
        if appliesChangesImmediately {
            importStatus.text = nil
        }
        invalidateProbe()
    }

    @objc private func didTapCancel() {
        invalidateProbe()
        dismiss(animated: true)
    }

    @objc private func didTapSave() {
        commitEndpointEdit()
        let settings = currentSettings().normalized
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
        invalidateProbe()
        guard saveConfiguration(settings) else {
            showAlert("保存失败", "无法保存模型配置，请重试。")
            return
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
        loadedConnection = nil
        appliedSettings = nil
        drafts.removeAll()
        savedEndpoints.removeAll()
        lastCustomID = nil
        draftID = ""
        servicePicker.setCustomEndpoints([])
        service = .custom
        servicePicker.render(service)
        draft = settings
        credentialBaseURL = ""
        models = AppAgentModelList(settings)
        resetModelSearch()
        baseURLField.text = ""
        apiKeyField.text = ""
        apiKeyField.isSecureTextEntry = true
        updateAPIKeyVisibility()
        tableView.reloadData()
        onSave?(settings)
        dismiss(animated: true)
    }

    // MARK: - 模型筛选与优先级

    private func configureModelsHeader() {
        let title = UILabel()
        title.text = "模型优先级"
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = AppAgentAppearance.primaryText
        title.accessibilityTraits = .header
        title.numberOfLines = 0

        let actions = UIStackView(arrangedSubviews: [testSelectedButton, testListButton])
        actions.spacing = 16
        for button in [testSelectedButton, testListButton] {
            button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.tintColor = AppAgentAppearance.accent
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        testListButton.accessibilityIdentifier = "appagent_test_list"
        testSelectedButton.accessibilityIdentifier = "appagent_test_selected"
        testListButton.addTarget(self, action: #selector(didTapRetest), for: .touchUpInside)
        testSelectedButton.addTarget(self, action: #selector(didTapTestSelected), for: .touchUpInside)

        let heading = UIStackView(arrangedSubviews: [title, actions])
        let large = traitCollection.preferredContentSizeCategory >= .extraExtraLarge
        heading.axis = large ? .vertical : .horizontal
        heading.alignment = large ? .leading : .center
        if traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
            actions.axis = .vertical
            actions.alignment = .leading
            actions.spacing = 0
        }
        heading.spacing = 8
        configureField(modelSearch, placeholder: "搜索模型名称或协议", secure: false)
        modelSearch.accessibilityIdentifier = "appagent_model_search"
        modelSearch.accessibilityLabel = "搜索模型名称或协议"
        modelSearch.accessibilityHint = "可连续勾选多个模型，清空搜索后按勾选顺序置顶"
        modelSearch.clearButtonMode = .always
        modelSearch.spellCheckingType = .no
        modelSearch.addTarget(self, action: #selector(modelSearchChanged), for: .editingChanged)
        modelSearch.addTarget(self, action: #selector(revealModelSearch), for: .editingDidBegin)
        modelSearch.addTarget(self, action: #selector(endModelSearchEditing), for: .editingDidEnd)
        let searchHeight = modelSearch.heightAnchor.constraint(greaterThanOrEqualToConstant: 40)
        searchHeight.priority = .defaultHigh
        searchHeight.isActive = true

        modelsHeader.axis = .vertical
        modelsHeader.isLayoutMarginsRelativeArrangement = true
        modelsHeader.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 2, bottom: 8, trailing: 2)
        modelsHeader.addArrangedSubview(heading)
        if importOptions != nil || appliesChangesImmediately {
            importStatus.font = .preferredFont(forTextStyle: .subheadline)
            importStatus.adjustsFontForContentSizeCategory = true
            importStatus.textColor = AppAgentAppearance.secondaryText
            importStatus.numberOfLines = 0
            importStatus.accessibilityIdentifier = "appagent_import_status"
            modelsHeader.addArrangedSubview(importStatus)
            modelsHeader.setCustomSpacing(8, after: importStatus)
        }
        if appliesChangesImmediately {
            modelsHeader.setCustomSpacing(8, after: heading)
        }
        modelsHeader.addArrangedSubview(modelSearch)
        updateModelActions()
    }

    private func updateModelActions() {
        let count = models.rows.lazy.filter(\.enabled).count
        if appliesChangesImmediately {
            updateLoadButton()
            importStatus.isHidden = importStatus.text?.isEmpty != false
            modelSearch.isHidden = models.rows.isEmpty
            testSelectedButton.isHidden = true
            testListButton.isHidden = models.rows.isEmpty && !isBusy
            testListButton.isEnabled = isBusy || canUseCatalog
            refreshButton.isEnabled = !isBusy
            updateListButton()
            return
        }
        if importOptions != nil {
            navigationItem.rightBarButtonItem?.isEnabled = count > 0
        }
        modelSearch.isHidden = models.rows.isEmpty
        testSelectedButton.isHidden = isBusy || count == 0 || (models.matches == nil && count == models.rows.count)
        testSelectedButton.setTitle("测试已选 (\(count))", for: .normal)
        testListButton.isHidden = !isBusy && models.rows.isEmpty
        testListButton.isEnabled = isBusy || models.visibleModelCount > 0
        updateListButton()
    }

    private func updateListButton() {
        let action: String
        if isBusy {
            action = probeTotal > 0 ? "停止 \(probeCompleted)/\(probeTotal)" : "停止"
        } else if appliesChangesImmediately {
            action = canResumeProbe ? "继续测速" : "测速"
        } else if let matches = models.matches {
            action = matches.isEmpty ? "无匹配项" : "测试这 \(matches.count) 项"
        } else {
            action = "测试全部"
        }
        if appliesChangesImmediately {
            var config = UIButton.Configuration.plain()
            config.title = action
            config.baseForegroundColor = AppAgentAppearance.secondaryText
            config.image = UIImage(systemName: isBusy ? "stop.fill" : "speedometer")
            config.preferredSymbolConfigurationForImage = .init(pointSize: 13, weight: .regular)
            config.imagePadding = 4
            config.contentInsets = .init(top: 0, leading: 10, bottom: 0, trailing: 2)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = .preferredFont(forTextStyle: .subheadline)
                return result
            }
            testListButton.configuration = config
        } else {
            testListButton.setTitle(action, for: .normal)
        }
        if isBusy {
            testListButton.accessibilityHint = "保留已经完成的测试结果"
        } else if canResumeProbe {
            testListButton.accessibilityHint = "只测速未完成的模型"
        } else {
            testListButton.accessibilityHint = appliesChangesImmediately ? "对完整模型列表测速，保留已选和顺序" : nil
        }
    }

    private func resetModelSearch() {
        modelSearch.text = nil
        rebuildMatches()
    }

    @objc private func revealModelSearch() {
        tableView.layoutIfNeeded()
        let header = tableView.rectForHeader(inSection: Section.models.rawValue)
        let top = header.minY - tableView.adjustedContentInset.top
        if modelSearch.isFirstResponder {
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
        guard modelSearch.markedTextRange == nil else {
            return
        }
        cancelRowReorderIfNeeded()
        let wasFiltering = models.matches != nil
        rebuildMatches()
        if wasFiltering && models.matches == nil {
            sortModelRows(byLatency: true)
        }
        refreshModels()
        revealModelSearch()
    }

    private func rebuildMatches() {
        models.filter(modelSearch.text ?? "", keepingOrder: appliesChangesImmediately)
    }

    private func refreshModels() {
        updateModelActions()
        let section = Section.models.rawValue
        guard modelSearch.isFirstResponder else {
            tableView.reloadSections(IndexSet(integer: section), with: .none)
            return
        }

        // 输入时仅更换结果行，保留搜索框、输入法和光标。
        let old = tableView.numberOfRows(inSection: section)
        let new = models.visibleModelCount + 1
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

    @objc private func didTapRetest() {
        if isBusy {
            if appliesChangesImmediately && !loadingCatalog {
                probes?.stop(draft.endpointID)
                importStatus.text = "已停止，保留已完成的结果。"
            } else {
                cancelProbe()
                importStatus.text = appliesChangesImmediately ? nil : "已停止检测。可重新获取列表或手动选择模型。"
            }
            setBusy(false)
        } else {
            runProbe(refetchList: false)
        }
    }

    @objc private func didTapTestSelected() {
        runProbe(refetchList: false, selectedOnly: true)
    }

    private func catalogRequest(_ settings: AppAgentEndpointSettings) -> AppAgentEndpointSettings {
        var request = settings
        if readOnlyCredentials {
            request.customHeaders["Cache-Control"] = "no-cache"
        }
        return request
    }

    func runProbe(refetchList: Bool, selectedOnly: Bool = false) {
        view.endEditing(true)
        commitEndpointEdit()
        let settings = currentSettings().normalized
        guard settings.hasUsableBaseURL else {
            showAlert("接口地址无效", "请填写 HTTP(S) 接口根地址，不含账号、查询参数或片段。")
            return
        }
        guard settings.hasUsableAPIKey else {
            showAlert("信息不完整", "请先填写 API Key。")
            return
        }
        guard !isBusy else {
            return
        }
        if appliesChangesImmediately {
            runLiveProbe(settings, refetchList: refetchList)
            return
        }
        probeTotal = 0
        probeCompleted = 0

        // 点击时固定本轮候选，切换关键词不会改变已提交的测试范围。
        cancelRowReorderIfNeeded()
        if models.matches == nil {
            sortModelRows(byLatency: false)
        }
        let targets: [AppAgentModelCandidate]
        if refetchList || selectedOnly {
            targets = models.selectedRows.map(\.candidate)
        } else if let matches = models.matches {
            targets = matches.map {
                models.rows[$0].candidate
            }
        } else {
            targets = models.rows.map(\.candidate)
        }
        suggesting = false
        if importOptions != nil {
            importStatus.text = refetchList ? "正在获取模型列表…" : "正在测试所选范围，可随时停止。"
        }
        setBusy(true)
        let generation = UUID()
        probeGeneration = generation
        let discover = discoverModelCandidates
        let protocols = service.protocols
        let request = catalogRequest(settings)

        pageTask = Task { @MainActor [weak self] in
            var pending = targets
            if refetchList {
                do {
                    let candidates = try await discover(request, protocols)
                    guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
                    self.cancelRowReorderIfNeeded()
                    self.models.merge(candidates)
                    if let options = self.importOptions, !options.userSelected, targets.isEmpty {
                        pending = options.suggestions(in: candidates)
                        self.suggesting = !pending.isEmpty
                        self.models.prioritize(pending)
                    }
                    self.rebuildMatches()
                    self.refreshModels()
                } catch {
                    guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
                    self.pageTask = nil
                    if self.importOptions != nil {
                        self.importStatus.text = Self.importFailure(error)
                        self.setBusy(false)
                        return
                    }
                    self.setBusy(false)
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.promptManualAdd(afterFailure: message)
                    return
                }
            }
            guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
            if self.importOptions != nil, !pending.isEmpty {
                self.importStatus.text = self.suggesting
                    ? "正在测试推荐模型，可随时改选或停止。" : "正在测试模型，可随时改选或停止。"
                self.probeButton.configuration?.title = "正在测试模型…"
            }
            await self.testRows(pending, settings: settings, generation: generation)
            guard !Task.isCancelled, self.probeGeneration == generation else { return }
            self.cancelRowReorderIfNeeded()
            if self.models.matches == nil {
                self.sortModelRows(byLatency: true)
            }
            if self.importOptions != nil {
                if self.suggesting && self.models.selectedRows.isEmpty {
                    self.importStatus.text = "推荐模型未通过验证，请选择其他模型。"
                } else if self.models.selectedRows.isEmpty {
                    self.importStatus.text = "请选择模型，可先测试再保存。"
                } else if !self.suggesting {
                    self.importStatus.text = "首个已选模型为默认模型，确认后点「保存」。"
                }
            }
            self.suggesting = false
            self.pageTask = nil
            self.setBusy(false)
        }
    }

    // MARK: - 即时配置。目录请求随页面取消，测速由 Agent 管理。

    private func restoreLiveProbes() {
        let settings = draft.normalized
        guard settings.hasUsableAPIKey, let snapshot = probes?.restore(settings) else {
            return
        }
        autoLoadPending = false
        loadedConnection = settings
        models = AppAgentModelList(settings)
        models.merge(snapshot.catalog)
        observeLiveProbes(settings)
        receive(snapshot, restoring: true)
        if models.selectedRows.isEmpty {
            importStatus.text = "请选择模型，选中后立即生效。"
        }
    }

    private func observeLiveProbes(_ settings: AppAgentEndpointSettings) {
        let endpoint = settings.endpointID
        probes?.observe(observationID) { [weak self] id, snapshot in
            guard id == endpoint, let self, self.canUseCatalog, !self.loadingCatalog else {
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
        probeTotal = snapshot.catalog.count
        probeCompleted = snapshot.results.count
        canResumeProbe = snapshot.paused
        models.apply(snapshot)
        updateProbeControls(snapshot.running)
        if restoring {
            sortModelRows(byLatency: true)
            rebuildMatches()
        } else {
            updateModelActions()
            refreshLiveResults()
        }
    }

    private func runLiveProbe(_ settings: AppAgentEndpointSettings, refetchList: Bool) {
        pendingProbeRefresh?.cancel()
        pendingProbeRefresh = nil
        importStatus.text = refetchList ? "正在加载模型列表…" : nil
        if !refetchList {
            if probes?.restore(settings) == nil {
                probes?.updateCatalog(models.rows.map(\.candidate), settings: settings, saved: appliedSettings == settings)
            }
            observeLiveProbes(settings)
            startLiveProbes(settings, resume: canResumeProbe)
            return
        }

        let generation = UUID()
        probeGeneration = generation
        loadingCatalog = true
        probeTotal = 0
        probeCompleted = 0
        setBusy(true)
        let discover = discoverModelCandidates
        let protocols = service.protocols
        let request = catalogRequest(settings)
        pageTask = Task { @MainActor [weak self] in
            let result: Result<[AppAgentModelCandidate], Error>
            do {
                let candidates = try await discover(request, protocols)
                guard !candidates.isEmpty else {
                    throw AppAgentModelDiscovery.DiscoveryError.emptyResult
                }
                result = .success(candidates)
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, self?.probeGeneration == generation else {
                return
            }
            let work = self?.applyLiveCatalog(result, settings: settings, generation: generation)
            await work?.value
        }
    }

    @discardableResult
    private func startLiveProbes(_ settings: AppAgentEndpointSettings, resume: Bool) -> Task<Void, Never>? {
        probes?.start(settings, resume: resume, limit: liveProbeLimit, probe: probeLiveModel)
    }

    private func applyLiveCatalog(_ result: Result<[AppAgentModelCandidate], Error>,
                                  settings: AppAgentEndpointSettings, generation: UUID) -> Task<Void, Never>? {
        let firstLoad = loadedConnection == nil
        defer {
            if probeGeneration == generation {
                pageTask = nil
                loadingCatalog = false
                setBusy(probes?.activeEndpoint == settings.endpointID && canUseCatalog)
            }
        }
        do {
            let candidates = try result.get()
            cancelRowReorderIfNeeded()
            let previousModels = models
            let previous = loadedConnection
            if let previous, previous.endpointID != settings.endpointID {
                models = AppAgentModelList(.init())
            }
            models.refreshCatalog(candidates)
            loadedConnection = settings
            if !models.selectedRows.isEmpty && !applySelection() {
                loadedConnection = previous
                models = previousModels
                importStatus.text = "未能应用，原配置未变。"
                return nil
            }
            loadingCatalog = false
            importStatus.text = models.selectedRows.isEmpty ? "请选择模型，选中后立即生效。" : nil
            sortModelRows(byLatency: true)
            rebuildMatches()
            setConnectionExpanded(false)
            let applied = currentSettings().normalized
            probes?.updateCatalog(models.rows.map(\.candidate), settings: applied, saved: appliedSettings == applied,
                                  authorizationName: usesAuthorizedEndpoint ? authorizedEndpoint?.name : nil)
            observeLiveProbes(applied)
            if firstLoad {
                return startLiveProbes(applied, resume: false)
            }
            if let snapshot = probes?.restore(applied) {
                receive(snapshot)
            }
            return nil
        } catch {
            switch error as? AppAgentModelDiscovery.DiscoveryError {
            case .http(401, _), .http(403, _):
                importStatus.text = readOnlyCredentials
                    ? "无法访问模型，请重新授权。" : "无法加载，请检查 API Key 和访问权限。"
            case .emptyResult:
                importStatus.text = "未找到可用模型，请检查接口权限。"
            case .timeout, .transport:
                importStatus.text = "连接失败，请检查网络后重试。"
            default:
                importStatus.text = "未能加载模型列表，请重试。"
            }
            return nil
        }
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
        sortModelRows(byLatency: true)
        rebuildMatches()
        let paths = tableView.indexPathsForVisibleRows?.filter {
            $0.section == Section.models.rawValue && $0.row < models.visibleModelCount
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

    private func didChooseModel() {
        if appliesChangesImmediately {
            importStatus.text = models.selectedRows.isEmpty ? "请选择模型，选中后立即生效。" : nil
            return
        }
        guard importOptions != nil else {
            return
        }
        importOptions?.userSelected = true
        suggesting = false
        importStatus.text = models.selectedRows.isEmpty ? "请选择要使用的模型。" : "已按你的选择更新，确认后点「保存」。"
    }

    private func cancelProbe(clearResults: Bool = false) {
        isHighlightingModel = false
        pendingProbeRefresh?.cancel()
        pendingProbeRefresh = nil
        canResumeProbe = false
        suggesting = false
        loadingCatalog = false
        probeGeneration = UUID()
        probes?.detach(observationID)
        pageTask?.cancel()
        pageTask = nil
        models.stopTesting(clearResults: clearResults)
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

    private func testRows(
        _ candidates: [AppAgentModelCandidate], settings: AppAgentEndpointSettings, generation: UUID
    ) async {
        guard !candidates.isEmpty else {
            return
        }
        cancelRowReorderIfNeeded()
        probeTotal = candidates.count
        models.startTesting(candidates)
        refreshModels()

        let (stream, continuation) = AsyncStream<AppAgentModelAvailability>.makePair()
        let availability = probeModelAvailability
        let probe = Task.detached {
            await availability(candidates, settings) { continuation.yield($0) }
            continuation.finish()
        }
        await withTaskCancellationHandler {
            for await result in stream {
                guard !Task.isCancelled, probeGeneration == generation else { break }
                applyAvailability(result)
            }
        } onCancel: {
            probe.cancel()
            continuation.finish()
        }
        // 取消不等待可能尚未退出的网络任务，迟到输出已被关闭的 stream 隔离。
        if Task.isCancelled { return }
        await probe.value
    }

    private func applyAvailability(_ result: AppAgentModelAvailability) {
        cancelRowReorderIfNeeded()
        guard let index = models.record(result) else {
            return
        }
        probeCompleted += 1
        updateListButton()
        if suggesting, result.isAvailable, case .verified = result.toolCheck, models.selectedRows.isEmpty {
            models.toggle(index)
            importStatus.text = "已预选通过验证的模型，可改选或直接保存。"
            if models.matches == nil {
                sortModelRows(byLatency: false)
            }
            refreshModels()
            return
        }
        let row = models.matches == nil ? index : models.matches?.firstIndex(of: index)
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
        isBusy = busy
        probeButton.isEnabled = !busy
        if appliesChangesImmediately {
            updateLoadButton()
            probeButton.configuration?.showsActivityIndicator = busy && loadingCatalog
            probeButton.configuration?.title = busy && loadingCatalog ? "加载中…" : "加载"
            refreshButton.isEnabled = !busy
            return
        }
        probeButton.configuration?.showsActivityIndicator = busy
        if importOptions != nil {
            probeButton.configuration?.title = busy ? "正在连接…" : "刷新列表并测试已选模型"
        } else {
            probeButton.configuration?.title = busy ? "正在检测…" : "获取列表并测试已选模型"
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

    /// 已选项保持用户优先级；其余可用项按首 token 耗时升序，缺少耗时或失败项置后。
    private func sortModelRows(byLatency: Bool) {
        models.sort(byLatency: byLatency, live: appliesChangesImmediately)
    }

    /// 探查失败、或接口没列出想用的模型时，手动补一条（需指定协议）。
    private func promptManualAdd(afterFailure message: String?) {
        let title = message == nil ? "手动添加模型" : "探查失败"
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let suggestedID = models.matches?.isEmpty == true ? modelSearch.text : nil
        alert.addTextField {
            $0.text = suggestedID
            $0.placeholder = "模型 id，如 gpt-4o"
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        for proto in service.protocols {
            let action = UIAlertAction(
                title: service == .custom ? "添加（\(AppAgentModelList.protocolDisplayName(proto))）" : "添加模型", style: .default
            ) { [weak self, weak alert] _ in
                let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let self = self, let text = text, !text.isEmpty else { return }
                self.addManualRow(modelId: text, apiProtocol: proto)
            }
            alert.addAction(action)
        }
        present(alert, animated: true)
    }

    private func addManualRow(modelId: String, apiProtocol: APIProtocol) {
        let before = models
        models.select(.init(modelId: modelId, apiProtocol: apiProtocol))
        if appliesChangesImmediately && !applySelection() {
            models = before
            return
        }
        if appliesChangesImmediately {
            probeTotal = models.rows.count
        }
        didChooseModel()
        resetModelSearch()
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
        case .endpoint: return connectionExpanded ? (service == .custom ? 3 : 2) : 0
        case .models: return showsModels ? models.visibleModelCount + 1 : 0 // +1 = 手动添加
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
                error.text = importStatus.text
                error.font = .preferredFont(forTextStyle: .subheadline)
                error.textColor = AppAgentAppearance.errorText
                error.numberOfLines = 0
                error.accessibilityIdentifier = "appagent_load_error"
                return error
            }
            updateModelActions()
            return modelsHeader
        }
        if appliesChangesImmediately {
            return needsConnectionHeader ? connectionHeader() : nil
        }
        let header = UIStackView()
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 18, leading: 2, bottom: 8, trailing: 2)
        header.alignment = .center
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = AppAgentAppearance.primaryText
        label.accessibilityTraits = .header
        label.numberOfLines = 0
        label.text = "连接信息"
        header.addArrangedSubview(label)
        if service == .custom && importOptions == nil {
            header.addArrangedSubview(servicePicker.endpointsButton)
        }
        return header
    }

    public func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if appliesChangesImmediately {
            if section == Section.endpoint.rawValue && !connectionExpanded {
                return "刷新列表会保留已选模型和顺序。"
            }
            return nil
        }
        switch Section(rawValue: section)! {
        case .endpoint:
            if importOptions != nil {
                return "点「保存」后启用，取消将保留原配置。"
            }
            let hint: String
            switch service {
            case .openAI: hint = "使用 OpenAI API Key 连接 api.openai.com。"
            case .claude: hint = "使用 Anthropic Console 的 API Key，连接 api.anthropic.com。"
            case .custom: hint = "支持兼容网关。"
            }
            return hint + "各接口分别保存，点「保存」切换到当前接口。"
        case .models:
            if importOptions != nil {
                return nil
            }
            return models.rows.isEmpty ? "探测后选择要使用的模型，也可以手动添加。" : "首个已选模型为默认模型。清空搜索后，可拖动调整优先级。"
        case .clear:
            return nil
        }
    }

    public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch Section(rawValue: indexPath.section)! {
        case .endpoint:
            if service == .custom && indexPath.row == 0 {
                return fieldCell(baseURLField, title: "接口地址")
            }
            if indexPath.row == (service == .custom ? 1 : 0) {
                if readOnlyCredentials {
                    if appliesChangesImmediately {
                        let mask = UITextField()
                        mask.text = "••••••••    已授权"
                        mask.isUserInteractionEnabled = false
                        return fieldCell(mask, title: "API Key")
                    }
                    // 导入密钥只留在草稿里，固定遮罩既不泄露长度也不进入可复制的文本框。
                    let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
                    cell.backgroundColor = AppAgentAppearance.inputBarBackground
                    cell.selectionStyle = .none
                    cell.textLabel?.text = "API Key"
                    cell.detailTextLabel?.text = draft.hasUsableAPIKey ? "••••••••  已填入" : "未填入"
                    cell.accessibilityLabel = draft.hasUsableAPIKey ? "API Key 已填入" : "API Key 未填入"
                    return cell
                }
                return fieldCell(apiKeyField, title: "API Key")
            }
            let cell = UITableViewCell()
            cell.selectionStyle = .none
            cell.backgroundColor = AppAgentAppearance.inputBarBackground
            cell.contentView.addSubview(probeButton)
            probeButton.translatesAutoresizingMaskIntoConstraints = false
            let margins = cell.contentView.layoutMarginsGuide
            NSLayoutConstraint.activate([
                probeButton.topAnchor.constraint(equalTo: margins.topAnchor),
                probeButton.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
                probeButton.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
                probeButton.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
                probeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: appliesChangesImmediately ? 50 : 44)
            ])
            return cell
        case .models:
            if indexPath.row == models.visibleModelCount {
                let empty = models.matches?.isEmpty == true
                let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
                cell.detailTextLabel?.text = empty ? "没有匹配的模型，试试其他关键词" : nil
                cell.backgroundColor = AppAgentAppearance.inputBarBackground
                cell.imageView?.image = UIImage(systemName: "plus.circle")
                cell.imageView?.tintColor = AppAgentAppearance.accent
                cell.textLabel?.text = "手动添加模型"
                cell.textLabel?.textColor = AppAgentAppearance.accent
                return cell
            }
            let index = models.matches?[indexPath.row] ?? indexPath.row
            let row = models.rows[index]
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            cell.backgroundColor = AppAgentAppearance.inputBarBackground
            cell.imageView?.image = UIImage(systemName: row.enabled ? "checkmark.circle.fill" : "circle")
            cell.imageView?.tintColor = row.enabled ? AppAgentAppearance.accent : AppAgentAppearance.placeholderText
            cell.textLabel?.text = row.candidate.modelId
            cell.textLabel?.textColor = AppAgentAppearance.primaryText
            cell.textLabel?.numberOfLines = 1
            cell.textLabel?.lineBreakMode = .byTruncatingMiddle
            let priority: String?
            if row.enabled {
                let first = models.rows.lazy.compactMap(\.selectionOrder).min()
                priority = first == row.selectionOrder ? "默认" : "备选"
            } else {
                priority = nil
            }
            if appliesChangesImmediately {
                cell.textLabel?.font = .preferredFont(forTextStyle: .headline)
                let proto = AppAgentModelList.protocolDisplayName(row.candidate.apiProtocol)
                var details = [priority, proto].compactMap {
                    $0
                }
                var timing: String?
                switch row.probe {
                case .untested: details.append("待测速")
                case .testing: details.append("测速中…")
                case .unavailable(let reason): details.append("不可用（\(reason)）")
                case .available(let result):
                    switch result.toolCheck {
                    case .verified: details.append("工具可用")
                    case .unconfirmed(let reason): details.append("工具未验证（\(reason)）")
                    case .untested: break
                    }
                    if let latency = result.firstTokenLatency, latency.isFinite, latency >= 0 {
                        timing = String(format: "%.0f ms", latency * 1000)
                    }
                }
                if let timing {
                    let speed = UILabel()
                    speed.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
                    speed.textColor = AppAgentAppearance.secondaryText
                    speed.text = timing
                    speed.sizeToFit()
                    cell.editingAccessoryView = speed
                }
                cell.detailTextLabel?.textColor = row.failed ? AppAgentAppearance.errorText : AppAgentAppearance.secondaryText
                cell.detailTextLabel?.text = details.joined(separator: " · ")
            } else {
                cell.detailTextLabel?.attributedText = Self.statusLine(for: row, priority: priority)
            }
            cell.detailTextLabel?.numberOfLines = 0
            cell.detailTextLabel?.lineBreakMode = .byTruncatingTail
            cell.accessibilityLabel = [row.candidate.modelId, priority, Self.statusText(for: row),
                                       row.enabled ? "已启用" : "未启用"].compactMap {
                $0
            }.joined(separator: "，")
            cell.showsReorderControl = self.tableView(tableView, canMoveRowAt: indexPath)
            if appliesChangesImmediately && row.enabled, let rank = models.selectedRows.firstIndex(where: {
                $0.candidate == row.candidate
            }) {
                cell.imageView?.image = UIImage(systemName: "\(rank + 1).circle.fill") ?? UIImage(systemName: "checkmark.circle.fill")
                cell.imageView?.tintColor = Self.connectionTint
            }
            return cell
        case .clear:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.backgroundColor = AppAgentAppearance.inputBarBackground
            cell.textLabel?.text = "清除所有模型配置"
            cell.textLabel?.textColor = .systemRed
            cell.accessibilityIdentifier = "appagent_clear_model_configuration"
            return cell
        }
    }

    /// 「● 协议 · 状态」一行：圆点用颜色表达实测结果。
    private static func statusLine(for row: AppAgentModelList.Row, priority: String?) -> NSAttributedString {
        let line = NSMutableAttributedString(
            string: "● ", attributes: [.foregroundColor: statusColor(for: row.probe)]
        )
        line.append(NSAttributedString(
            string: [priority, statusText(for: row)].compactMap {
                $0
            }.joined(separator: " · "), attributes: [.foregroundColor: AppAgentAppearance.secondaryText]
        ))
        return line
    }

    private static func statusColor(for state: AppAgentModelList.ProbeState) -> UIColor {
        switch state {
        case .untested: return .systemGray
        case .testing: return .systemOrange
        case .available: return .systemGreen
        case .unavailable: return .systemRed
        }
    }

    private static func statusText(for row: AppAgentModelList.Row) -> String {
        let proto = AppAgentModelList.protocolDisplayName(row.candidate.apiProtocol)
        switch row.probe {
        case .untested: return "\(proto) · 未实测"
        case .testing: return "\(proto) · 实测中…"
        case .available(let result):
            let toolStatus: String
            switch result.toolCheck {
            case .untested:
                toolStatus = "工具未测"
            case .verified:
                toolStatus = "工具已验证"
            case .unconfirmed(let reason):
                toolStatus = "工具未验证（\(reason)）"
            }
            let timing = result.firstTokenLatency.map { seconds in
                " · 首 token \(String(format: "%.2f", seconds))s"
            } ?? ""
            return "\(proto) · 文本可用 · \(toolStatus)\(timing)"
        case .unavailable(let reason): return "\(proto) · 不可用（\(reason)）"
        }
    }

    /// 接口地址和密钥共用上方标题、下方输入框。
    private func fieldCell(_ field: UITextField, title: String) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = AppAgentAppearance.inputBarBackground
        cell.selectionStyle = .none

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: appliesChangesImmediately ? .subheadline : .caption1)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = appliesChangesImmediately ? AppAgentAppearance.primaryText : AppAgentAppearance.secondaryText
        if appliesChangesImmediately {
            if let placeholder = field.placeholder {
                field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: AppAgentAppearance.placeholderText])
            }
            if field !== baseURLField {
                cell.separatorInset = UIEdgeInsets(top: 0, left: view.bounds.width * 2, bottom: 0, right: 0)
            }
        }
        field.accessibilityLabel = title
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        field.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(titleLabel)
        cell.contentView.addSubview(field)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16),
            titleLabel.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 12),
            field.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16),
            field.topAnchor.constraint(equalTo: titleLabel.bottomAnchor),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            field.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -6)
        ])
        field.textAlignment = .natural
        return cell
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
        if appliesChangesImmediately && (!canUseCatalog || (isBusy && loadingCatalog)) {
            showAlert("请先加载模型列表", "加载成功后即可选择模型。")
            return
        }
        if indexPath.row == models.visibleModelCount {
            view.endEditing(true)
            promptManualAdd(afterFailure: nil)
            return
        }
        let index = models.matches?[indexPath.row] ?? indexPath.row
        let before = models
        let selecting = !models.rows[index].enabled
        models.toggle(index)
        if appliesChangesImmediately {
            if !applySelection() {
                models = before
                return
            }
            sortModelRows(byLatency: true)
            rebuildMatches()
        }
        didChooseModel()
        if !appliesChangesImmediately && selecting && models.matches == nil {
            sortModelRows(byLatency: false)
        }
        refreshModels()
    }

    // MARK: - 拖拽调整优先级（常驻编辑态，勾选仍走点击）

    public func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        models.matches == nil && indexPath.section == Section.models.rawValue && indexPath.row < models.rows.count
    }

    public func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle { .none }

    public func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }

    public func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        guard models.matches == nil, indexPath.section == Section.models.rawValue, models.rows.indices.contains(indexPath.row) else {
            return false
        }
        return !appliesChangesImmediately || (canUseCatalog && !loadingCatalog && models.rows[indexPath.row].enabled && models.selectedRows.count > 1)
    }

    public func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        guard models.matches == nil else {
            return sourceIndexPath
        }
        if appliesChangesImmediately {
            guard self.tableView(tableView, canMoveRowAt: sourceIndexPath) else {
                return sourceIndexPath
            }
            let last = models.selectedRows.count - 1
            let destination = proposed.section < Section.models.rawValue ? 0 : min(proposed.row, last)
            return IndexPath(row: proposed.section > Section.models.rawValue ? last : destination, section: Section.models.rawValue)
        }
        guard proposed.section == Section.models.rawValue else {
            return IndexPath(row: max(0, models.rows.count - 1), section: Section.models.rawValue)
        }
        return IndexPath(row: min(proposed.row, models.rows.count - 1), section: Section.models.rawValue)
    }

    public func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard models.matches == nil, models.rows.indices.contains(sourceIndexPath.row) else {
            return
        }
        guard self.tableView(tableView, canMoveRowAt: sourceIndexPath) else {
            return
        }
        let before = models
        didChooseModel()
        let dest = min(destinationIndexPath.row, (appliesChangesImmediately ? models.selectedRows.count : models.rows.count) - 1)
        models.move(from: sourceIndexPath.row, to: dest)
        if appliesChangesImmediately && !applySelection() {
            models = before
        }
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
