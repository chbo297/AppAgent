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

    /// 单条模型（模型 × 协议）的实测状态。
    private enum ProbeState {
        case untested
        case testing
        /// 可用，附首 token 返回时长（秒）。
        case available(AppAgentModelAvailability)
        /// 不可用，附简短原因。
        case unavailable(String)
    }

    /// 模型行的可编辑工作态：候选（模型 id + 协议）、是否勾选启用、实测状态。
    private struct ModelRow {
        var candidate: AppAgentModelCandidate
        var selectionOrder: Int?

        var enabled: Bool {
            selectionOrder != nil
        }

        var supportsExplicitPromptCaching = false
        var probe: ProbeState = .untested
    }

    private var draft: AppAgentEndpointSettings
    private var credentialBaseURL: String
    private var service: AppAgentModelService
    private var modelRows: [ModelRow]
    // 只投影原列表的下标，筛选不改变选中顺序，也不复制探测状态。
    private var matches: [Int]?
    private let modelSearch = UISearchTextField()
    private let testSelectedButton = UIButton(type: .system)
    private let testListButton = UIButton(type: .system)
    private let modelsHeader = UIStackView()
    private var probeTotal = 0
    private var probeCompleted = 0
    private var savedEndpoints: [AppAgentEndpointSettings]
    private var draftID: String
    private var drafts: [String: (AppAgentEndpointSettings, [ModelRow])] = [:]
    private var lastCustomID: String?
    private let servicePicker = AppAgentModelServicePicker()

    /// 探查 / 实测进行中，避免重复触发。
    private var isBusy = false
    private var probeGeneration = UUID()
    private(set) var probeTask: Task<Void, Never>?

    // Replaceable persistence operations keep failure tests away from real credentials.
    var saveConfiguration: (AppAgentEndpointSettings) -> Bool = AppAgentSettingsStore.save
    var clearConfiguration: () -> Bool = AppAgentSettingsStore.clear

    // 网络依赖可替换，测试可以准确控制迟到结果，不访问真实接口。
    var discoverModelCandidates: @Sendable (AppAgentEndpointSettings, [APIProtocol]) async throws -> [AppAgentModelCandidate] = { settings, protocols in
        try await AppAgentModelDiscovery.discoverCandidates(
            baseURL: settings.baseURL, apiKey: settings.apiKey, candidateProtocols: protocols, customHeaders: settings.customHeaders
        )
    }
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

    public convenience init() {
        self.init(endpoints: AppAgentSettingsStore.savedEndpoints())
    }

    public convenience init(settings: AppAgentEndpointSettings) {
        self.init(endpoints: [settings])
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
        modelRows = Self.rows(for: settings)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private static func rows(for settings: AppAgentEndpointSettings) -> [ModelRow] {
        settings.normalized.enabledModels.enumerated().map { index, ref in
            ModelRow(candidate: .init(modelId: ref.modelId, apiProtocol: ref.apiProtocol),
                     selectionOrder: index, supportsExplicitPromptCaching: ref.supportsExplicitPromptCaching)
        }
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

        // 仅当宿主注册了多个语音引擎时保留选择入口。
        if AppAgentVoiceRecognitionCentral.default.engines.count > 1, let save = navigationItem.rightBarButtonItem {
            let voice = UIBarButtonItem(image: UIImage(systemName: "mic"), style: .plain,
                                        target: self, action: #selector(openVoiceSettings))
            voice.accessibilityLabel = "语音识别"
            navigationItem.rightBarButtonItems = [save, voice]
        }

        configureModelsHeader()
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.keyboardDismissMode = .interactive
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
            AppAgentModelService.initial(for: $0) == .custom
        }
        servicePicker.setCustomEndpoints(custom)
        servicePicker.onSelectEndpoint = { [weak self] id in
            self?.selectService(.custom, endpointID: id)
        }
        tableView.tableHeaderView = servicePicker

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
        apiKeyField.text = draft.apiKey
        apiKeyField.addTarget(self, action: #selector(apiKeyChanged), for: .editingChanged)

        apiKeyField.clearButtonMode = .never
        var probe = UIButton.Configuration.tinted()
        probe.title = "获取列表并测试已选模型"
        probe.image = UIImage(systemName: "waveform.path.ecg")
        probe.imagePadding = 8
        probe.baseForegroundColor = AppAgentAppearance.accent
        probe.cornerStyle = .medium
        probeButton.configuration = probe
        probeButton.accessibilityIdentifier = "appagent_discover_models"
        probeButton.addTarget(self, action: #selector(didTapProbe), for: .touchUpInside)
        apiKeyVisibilityButton.tintColor = AppAgentAppearance.accent
        apiKeyVisibilityButton.accessibilityIdentifier = "appagent_toggle_api_key_visibility"
        apiKeyVisibilityButton.addTarget(self, action: #selector(toggleAPIKeyVisibility), for: .touchUpInside)
        updateAPIKeyVisibility()
        apiKeyVisibilityButton.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        apiKeyField.rightView = apiKeyVisibilityButton
        apiKeyField.rightViewMode = .always
        servicePicker.render(service)
    }

    @objc private func openVoiceSettings() {
        navigationController?.pushViewController(AppAgentVoiceRecognitionSettingsViewController(), animated: true)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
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
            AppAgentModelService.initial(for: endpoint) == selected
                && (requestedID == nil || requestedID == endpoint.endpointID)
                && !endpoint.baseURL.isEmpty
        }
        let id = requestedID ?? saved?.endpointID ?? selected.baseURL
        guard selected != service || id != draftID else {
            return
        }
        view.endEditing(true)
        invalidateProbe(reloadRows: false)
        if matches != nil {
            sortModelRows(byLatency: true)
        }
        drafts[draftID] = (draft, modelRows)
        if service == .custom {
            lastCustomID = draftID
        }
        service = selected
        draftID = id
        let initial = saved ?? AppAgentEndpointSettings(baseURL: selected.baseURL)
        (draft, modelRows) = drafts[id] ?? (initial, Self.rows(for: initial))
        resetModelSearch()
        credentialBaseURL = draft.baseURL
        baseURLField.text = draft.baseURL
        apiKeyField.text = draft.apiKey
        apiKeyField.isSecureTextEntry = true
        updateAPIKeyVisibility()
        servicePicker.render(selected)
        tableView.reloadData()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        apiKeyField.isSecureTextEntry = true
        updateAPIKeyVisibility()
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            invalidateProbe()
        }
    }

    deinit {
        probeTask?.cancel()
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

    static func protocolDisplayName(_ p: APIProtocol) -> String {
        switch p {
        case .anthropicMessages: return "Anthropic"
        case .openaiCompletions: return "Chat Completions"
        case .openaiResponses: return "Responses"
        default: return p.rawValue
        }
    }

    private func currentSettings() -> AppAgentEndpointSettings {
        var settings = draft
        settings.enabledModels = selectedRows.map {
            AppAgentModelRef(modelId: $0.candidate.modelId, apiProtocol: $0.candidate.apiProtocol,
                             supportsExplicitPromptCaching: $0.supportsExplicitPromptCaching)
        }
        return settings
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    // MARK: - Field / nav actions

    @objc private func toggleAPIKeyVisibility() {
        apiKeyField.isSecureTextEntry.toggle()
        updateAPIKeyVisibility()
    }

    private func updateAPIKeyVisibility() {
        let hidden = apiKeyField.isSecureTextEntry
        apiKeyVisibilityButton.setImage(UIImage(systemName: hidden ? "eye" : "eye.slash"), for: .normal)
        apiKeyVisibilityButton.accessibilityLabel = hidden ? "显示 API Key" : "隐藏 API Key"
    }

    @objc private func baseURLChanged() {
        let value = baseURLField.text ?? ""
        guard value != draft.baseURL else {
            return
        }
        draft.baseURL = value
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
            apiKeyField.isSecureTextEntry = true
            updateAPIKeyVisibility()
        }
    }

    @objc private func apiKeyChanged() {
        let value = apiKeyField.text ?? ""
        guard value != draft.apiKey else {
            return
        }
        draft.apiKey = value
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
        let settings = AppAgentEndpointSettings()
        drafts.removeAll()
        savedEndpoints.removeAll()
        lastCustomID = nil
        draftID = ""
        servicePicker.setCustomEndpoints([])
        service = .custom
        servicePicker.render(service)
        draft = settings
        credentialBaseURL = ""
        modelRows = []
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

    private var visibleModelCount: Int {
        matches?.count ?? modelRows.count
    }

    private var selectedRows: [ModelRow] {
        modelRows.filter(\.enabled).sorted { left, right in
            (left.selectionOrder ?? 0) < (right.selectionOrder ?? 0)
        }
    }

    private var nextSelectionOrder: Int {
        (modelRows.compactMap(\.selectionOrder).max() ?? -1) + 1
    }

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
        modelsHeader.addArrangedSubview(modelSearch)
        updateModelActions()
    }

    private func updateModelActions() {
        let count = modelRows.lazy.filter(\.enabled).count
        modelSearch.isHidden = modelRows.isEmpty
        testSelectedButton.isHidden = isBusy || count == 0 || (matches == nil && count == modelRows.count)
        testSelectedButton.setTitle("测试已选 (\(count))", for: .normal)
        testListButton.isHidden = !isBusy && modelRows.isEmpty
        testListButton.isEnabled = isBusy || visibleModelCount > 0
        updateListButton()
    }

    private func updateListButton() {
        let action: String
        if isBusy {
            action = probeTotal > 0 ? "停止 \(probeCompleted)/\(probeTotal)" : "停止"
        } else if let matches {
            action = matches.isEmpty ? "无匹配项" : "测试这 \(matches.count) 项"
        } else {
            action = "测试全部"
        }
        testListButton.setTitle(action, for: .normal)
        testListButton.accessibilityHint = isBusy ? "保留已经完成的测试结果" : nil
    }

    private func resetModelSearch() {
        modelSearch.text = nil
        matches = nil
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
        let wasFiltering = matches != nil
        rebuildMatches()
        if wasFiltering && matches == nil {
            sortModelRows(byLatency: true)
        }
        refreshModels()
        revealModelSearch()
    }

    /// 同分沿用列表顺序。允许用空格组合模型名片段与协议，如「gpt mini responses」。
    private func rebuildMatches() {
        let query = (modelSearch.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            matches = nil
            return
        }
        let words = query.split(whereSeparator: \.isWhitespace)
        var buckets = Array(repeating: [Int](), count: 5)
        for (index, row) in modelRows.enumerated() {
            let name = row.candidate.modelId.lowercased()
            let rank: Int
            if name == query {
                rank = 0
            } else if name.hasPrefix(query) {
                rank = 1
            } else if name.split(whereSeparator: { character in
                !character.isLetter && !character.isNumber
            }).contains(where: { token in
                token.hasPrefix(query)
            }) {
                rank = 2
            } else if words.allSatisfy({ word in
                name.contains(word)
            }) {
                rank = 3
            } else {
                let proto = Self.protocolDisplayName(row.candidate.apiProtocol).lowercased()
                guard words.allSatisfy({ word in
                    name.contains(word) || proto.contains(word)
                }) else {
                    continue
                }
                rank = 4
            }
            buckets[rank].append(index)
        }
        matches = buckets.flatMap {
            $0
        }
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
        let new = visibleModelCount + 1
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
            cancelProbe()
            setBusy(false)
        } else {
            runProbe(refetchList: false)
        }
    }

    @objc private func didTapTestSelected() {
        runProbe(refetchList: false, selectedOnly: true)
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
        probeTotal = 0
        probeCompleted = 0

        // 点击时固定本轮候选，切换关键词不会改变已提交的测试范围。
        cancelRowReorderIfNeeded()
        if matches == nil {
            sortModelRows(byLatency: false)
        }
        let targets: [AppAgentModelCandidate]
        if refetchList || selectedOnly {
            targets = selectedRows.map(\.candidate)
        } else if let matches {
            targets = matches.map {
                modelRows[$0].candidate
            }
        } else {
            targets = modelRows.map(\.candidate)
        }
        setBusy(true)
        let generation = UUID()
        probeGeneration = generation
        let discover = discoverModelCandidates
        let protocols = service.protocols

        probeTask = Task { @MainActor [weak self] in
            if refetchList {
                do {
                    let candidates = try await discover(settings, protocols)
                    guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
                    self.cancelRowReorderIfNeeded()
                    self.mergeCandidates(candidates)
                    self.rebuildMatches()
                    self.refreshModels()
                } catch {
                    guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
                    self.probeTask = nil
                    self.setBusy(false)
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.promptManualAdd(afterFailure: message)
                    return
                }
            }
            guard !Task.isCancelled, let self, self.probeGeneration == generation else { return }
            await self.testRows(targets, settings: settings, generation: generation)
            guard !Task.isCancelled, self.probeGeneration == generation else { return }
            self.cancelRowReorderIfNeeded()
            if self.matches == nil {
                self.sortModelRows(byLatency: true)
            }
            self.probeTask = nil
            self.setBusy(false)
        }
    }

    private func cancelProbe() {
        probeGeneration = UUID()
        probeTask?.cancel()
        probeTask = nil
        for index in modelRows.indices {
            if case .testing = modelRows[index].probe {
                modelRows[index].probe = .untested
            }
        }
    }

    private func invalidateProbe(reloadRows: Bool = true) {
        cancelProbe()

        // 绿/红状态属于先前端点与凭据，编辑之后必须重新实测。
        for index in modelRows.indices {
            modelRows[index].probe = .untested
        }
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
        let targets = Set(candidates)
        for index in modelRows.indices where targets.contains(modelRows[index].candidate) {
            modelRows[index].probe = .testing
        }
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
        guard let index = modelRows.firstIndex(where: { row in
            row.candidate == result.candidate
        }), case .testing = modelRows[index].probe else {
            return
        }
        probeCompleted += 1
        updateListButton()
        modelRows[index].probe = result.isAvailable
            ? .available(result)
            : .unavailable(result.failureReason ?? "不可用")
        let row = matches == nil ? index : matches?.firstIndex(of: index)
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
        probeButton.configuration?.showsActivityIndicator = busy
        probeButton.configuration?.title = busy ? "正在检测…" : "获取列表并测试已选模型"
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
        func latency(_ row: ModelRow) -> TimeInterval {
            if case .available(let result) = row.probe,
               let value = result.firstTokenLatency, value.isFinite, value >= 0 {
                return value
            }
            return .infinity
        }
        modelRows = modelRows.enumerated().sorted { lhs, rhs in
            if let left = lhs.element.selectionOrder, let right = rhs.element.selectionOrder {
                return left < right
            }
            if lhs.element.enabled != rhs.element.enabled {
                return lhs.element.enabled
            }
            if byLatency && !lhs.element.enabled {
                let left = latency(lhs.element)
                let right = latency(rhs.element)
                if left != right {
                    return left < right
                }
            }
            return lhs.offset < rhs.offset
        }.map {
            $0.element
        }
    }

    /// 合并探查结果：已有条目保留用户勾选，新条目默认未勾选。
    private func mergeCandidates(_ candidates: [AppAgentModelCandidate]) {
        var known = Set(modelRows.map(\.candidate))
        for candidate in candidates where known.insert(candidate).inserted {
            modelRows.append(ModelRow(candidate: candidate))
        }
    }

    /// 探查失败、或接口没列出想用的模型时，手动补一条（需指定协议）。
    private func promptManualAdd(afterFailure message: String?) {
        let title = message == nil ? "手动添加模型" : "探查失败"
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let suggestedID = matches?.isEmpty == true ? modelSearch.text : nil
        alert.addTextField {
            $0.text = suggestedID
            $0.placeholder = "模型 id，如 gpt-4o"
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        for proto in service.protocols {
            let action = UIAlertAction(
                title: service == .custom ? "添加（\(Self.protocolDisplayName(proto))）" : "添加模型", style: .default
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
        let candidate = AppAgentModelCandidate(modelId: modelId, apiProtocol: apiProtocol)
        if let index = modelRows.firstIndex(where: { row in
            row.candidate == candidate
        }) {
            if !modelRows[index].enabled {
                modelRows[index].selectionOrder = nextSelectionOrder
            }
        } else {
            modelRows.append(ModelRow(candidate: candidate, selectionOrder: nextSelectionOrder))
        }
        resetModelSearch()
        sortModelRows(byLatency: false)
        refreshModels()
    }

}

extension AppAgentSettingsViewController: UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {

    public func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

    public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section)! {
        case .endpoint: return service == .custom ? 3 : 2
        case .models: return visibleModelCount + 1 // +1 = 手动添加
        case .clear: return 1
        }
    }

    public func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        Section(rawValue: section) == .clear ? 12 : UITableView.automaticDimension
    }

    public func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let part = Section(rawValue: section)
        guard part != .clear else {
            return nil
        }
        if part == .models {
            updateModelActions()
            return modelsHeader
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
        if service == .custom {
            header.addArrangedSubview(servicePicker.endpointsButton)
        }
        return header
    }

    public func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section)! {
        case .endpoint:
            let hint: String
            switch service {
            case .openAI: hint = "使用 OpenAI API Key 连接 api.openai.com。"
            case .claude: hint = "使用 Anthropic Console 的 API Key，连接 api.anthropic.com。"
            case .custom: hint = "支持兼容网关。"
            }
            return hint + "各接口分别保存，点「保存」切换到当前接口。"
        case .models:
            return modelRows.isEmpty ? "探测后选择要使用的模型，也可以手动添加。" : "首个已选模型为默认模型。清空搜索后，可拖动调整优先级。"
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
                probeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            ])
            return cell
        case .models:
            if indexPath.row == visibleModelCount {
                let empty = matches?.isEmpty == true
                let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
                cell.detailTextLabel?.text = empty ? "没有匹配的模型，试试其他关键词" : nil
                cell.backgroundColor = AppAgentAppearance.inputBarBackground
                cell.imageView?.image = UIImage(systemName: "plus.circle")
                cell.imageView?.tintColor = AppAgentAppearance.accent
                cell.textLabel?.text = "手动添加模型"
                cell.textLabel?.textColor = AppAgentAppearance.accent
                return cell
            }
            let index = matches?[indexPath.row] ?? indexPath.row
            let row = modelRows[index]
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            cell.backgroundColor = AppAgentAppearance.inputBarBackground
            cell.imageView?.image = UIImage(systemName: row.enabled ? "checkmark.circle.fill" : "circle")
            cell.imageView?.tintColor = row.enabled ? AppAgentAppearance.accent : AppAgentAppearance.secondaryText
            cell.textLabel?.text = row.candidate.modelId
            cell.textLabel?.textColor = AppAgentAppearance.primaryText
            cell.textLabel?.numberOfLines = 1
            cell.textLabel?.lineBreakMode = .byTruncatingMiddle
            let priority: String?
            if row.enabled {
                let first = modelRows.lazy.compactMap(\.selectionOrder).min()
                priority = first == row.selectionOrder ? "默认" : "备选"
            } else {
                priority = nil
            }
            cell.detailTextLabel?.attributedText = Self.statusLine(for: row, priority: priority)
            cell.detailTextLabel?.numberOfLines = 0
            cell.detailTextLabel?.lineBreakMode = .byTruncatingTail
            cell.accessibilityLabel = [row.candidate.modelId, priority, Self.statusText(for: row),
                                       row.enabled ? "已启用" : "未启用"].compactMap {
                $0
            }.joined(separator: "，")
            cell.showsReorderControl = matches == nil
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
    private static func statusLine(for row: ModelRow, priority: String?) -> NSAttributedString {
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

    private static func statusColor(for state: ProbeState) -> UIColor {
        switch state {
        case .untested: return .systemGray
        case .testing: return .systemOrange
        case .available: return .systemGreen
        case .unavailable: return .systemRed
        }
    }

    private static func statusText(for row: ModelRow) -> String {
        let proto = protocolDisplayName(row.candidate.apiProtocol)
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

    /// 内嵌文本框的输入行：左侧标题，右侧文本框。
    private func fieldCell(_ field: UITextField, title: String) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = AppAgentAppearance.inputBarBackground
        cell.selectionStyle = .none

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .caption1)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = AppAgentAppearance.secondaryText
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
        if indexPath.row == visibleModelCount {
            view.endEditing(true)
            promptManualAdd(afterFailure: nil)
            return
        }
        let index = matches?[indexPath.row] ?? indexPath.row
        let selecting = !modelRows[index].enabled
        modelRows[index].selectionOrder = selecting ? nextSelectionOrder : nil
        if selecting && matches == nil {
            sortModelRows(byLatency: false)
        }
        refreshModels()
    }

    // MARK: - 拖拽调整优先级（常驻编辑态，勾选仍走点击）

    public func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        matches == nil && indexPath.section == Section.models.rawValue && indexPath.row < modelRows.count
    }

    public func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle { .none }

    public func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }

    public func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        matches == nil && indexPath.section == Section.models.rawValue && indexPath.row < modelRows.count
    }

    public func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        guard matches == nil else {
            return sourceIndexPath
        }
        guard proposed.section == Section.models.rawValue else {
            return IndexPath(row: max(0, modelRows.count - 1), section: Section.models.rawValue)
        }
        return IndexPath(row: min(proposed.row, modelRows.count - 1), section: Section.models.rawValue)
    }

    public func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard matches == nil, modelRows.indices.contains(sourceIndexPath.row) else {
            return
        }
        let dest = min(destinationIndexPath.row, modelRows.count - 1)
        let moved = modelRows.remove(at: sourceIndexPath.row)
        modelRows.insert(moved, at: dest)
        for index in modelRows.indices where modelRows[index].enabled {
            modelRows[index].selectionOrder = index
        }
        DispatchQueue.main.async { [weak self] in
            self?.tableView.reloadSections(IndexSet(integer: Section.models.rawValue), with: .none)
        }
    }

    // MARK: - UITextFieldDelegate

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }



}
#endif
