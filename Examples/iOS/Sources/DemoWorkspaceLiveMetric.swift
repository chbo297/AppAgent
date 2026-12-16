import UIKit

/// Offline host fixture. Its tool supplies the original reading, its source supplies subsequent ones.
@MainActor
final class DemoWorkspaceLiveMetric: AppAgentWorkspaceHost {
    static let slotName = "demo_live_metric"
    let controller = UIViewController()
    let source = DemoWorkspaceMetricSource()
    let storage = DemoMetricSessionStorage()
    private let status = UILabel()
    private var slot: DemoMetricSlot?

    var workspaceSlots: [AppAgentWorkspaceSlot] {
        [.init(name: Self.slotName, summary: "本地只读指标试点。")]
    }

    init() {
        controller.view.backgroundColor = .systemGroupedBackground
        status.text = "正在准备本地会话…"
        status.textAlignment = .center
        status.numberOfLines = 0
        status.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(status)
        NSLayoutConstraint.activate([
            status.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            status.trailingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.trailingAnchor, constant: -20)
        ])
    }

    func makeWorkspaceSlotView(named name: String) throws -> any AppAgentWorkspaceSlotView {
        guard name == Self.slotName else {
            throw SessionWorkspaceError("Unknown metric slot")
        }
        let slot = DemoMetricSlot(source: source)
        self.slot = slot
        return slot
    }

    func start(in scene: UIWindowScene) async -> AgentUI? {
        do {
            let tools = ToolCentral()
            try await tools.registerHost(.init(namespace: "demometric", displayName: "Demo 指标",
                                               summary: "读取本地合成负载。", tools: [DemoMetricReadTool(source: source)]))
            let models = ModelProviderCentral()
            let model = DemoMetricModel()
            await models.register(name: model.name, provider: model)
            let agent = AIAgent(
                id: "workspace-live-metric-demo", profile: .init(autoPersist: false, registerBuiltInTools: false),
                toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "demo-metric/local"),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: storage
            )
            let session = await agent.createSession()
            source.session = session
            for await event in session.sendMessage("当前服务负载是多少？") {
                if case .error(let error) = event {
                    throw error
                }
            }
            guard let origin = session.messages.first(where: {
                $0.messageType == .toolResult
            }) else {
                throw SessionWorkspaceError("本地工具未返回来源消息。")
            }
            try AppAgentWorkspaceMetricSlot.prepare(in: session, slot: Self.slotName,
                                                     sourceMessageID: origin.id, toolCallID: DemoMetricModel.callID)
            let ui = try await AgentUI.start(in: scene, agent: agent)
            ui.workspace.configure(host: self)
            ui.show()
            try await openWorkspace(ui, session: session)
            status.text = "从 AppAgent 对话顶栏重新打开工作区。"
            if ProcessInfo.processInfo.arguments.contains("-verify-workspace-live-metric"), let slot {
                Task {
                    await DemoMetricVerification.run(ui: ui, session: session, slot: slot.metric, demo: self)
                }
            }
            return ui
        } catch {
            status.text = error.localizedDescription
            DemoMetricVerification.writeReport(["error": error.localizedDescription])
            return nil
        }
    }

    func openWorkspace(_ ui: AgentUI, session: AISession) async throws {
        // The launch scene can become active after the offline turn finishes.
        for _ in 0..<60 {
            do {
                try ui.switchView(to: .workspace, for: session, fullscreen: true, animated: false)
                return
            } catch AppAgentViewSwitchError.notForeground {
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        throw AppAgentViewSwitchError.notForeground
    }
}

@MainActor
final class DemoWorkspaceMetricSource: AppAgentWorkspaceMetricSource {
    weak var session: AISession?
    private(set) var latest = AppAgentWorkspaceMetricSample(value: 40, sampledAt: Date())
    private(set) var listeners: [UUID: @MainActor (AppAgentWorkspaceMetricSample) -> Void] = [:]
    private(set) var starts = 0
    private(set) var highWaterMark = 0

    func subscribe(
        for session: AISession, receive: @escaping @MainActor (AppAgentWorkspaceMetricSample) -> Void
    ) -> @MainActor () -> Void {
        guard self.session === session else {
            return {
            }
        }
        let id = UUID()
        listeners[id] = receive
        starts += 1
        highWaterMark = max(highWaterMark, listeners.count)
        receive(latest)
        return { [weak self] in
            self?.listeners.removeValue(forKey: id)
        }
    }

    func publish(_ value: Double) {
        emit(.init(value: value, sampledAt: Date()))
    }

    func emit(_ sample: AppAgentWorkspaceMetricSample) {
        if sample.sampledAt > latest.sampledAt {
            latest = sample
        }
        for receive in listeners.values {
            receive(sample)
        }
    }
}

@MainActor
private final class DemoMetricSlot: AppAgentWorkspaceSlotView {
    let view = UIView()
    let metric: AppAgentWorkspaceMetricSlot
    private let controls = UIStackView()
    private var controlsBottom: NSLayoutConstraint?

    init(source: DemoWorkspaceMetricSource) {
        metric = AppAgentWorkspaceMetricSlot(slotName: DemoWorkspaceLiveMetric.slotName, title: "服务负载 · 合成数据",
                                             unit: "%", freshFor: 2, source: source)
        let next = UIButton(type: .system)
        next.setTitle("发布 91%", for: .normal)
        next.accessibilityIdentifier = "demo-metric-publish"
        next.addAction(UIAction { _ in
            source.publish(91)
        }, for: .touchUpInside)
        let recover = UIButton(type: .system)
        recover.setTitle("恢复 37%", for: .normal)
        recover.accessibilityIdentifier = "demo-metric-recover"
        recover.addAction(UIAction { _ in
            source.publish(37)
        }, for: .touchUpInside)
        controls.distribution = .fillEqually
        controls.addArrangedSubview(next)
        controls.addArrangedSubview(recover)
        controls.backgroundColor = .secondarySystemGroupedBackground
        controls.layer.cornerRadius = 16
        controls.translatesAutoresizingMaskIntoConstraints = false
        metric.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(metric.view)
        view.addSubview(controls)
        let bottom = controls.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12)
        controlsBottom = bottom
        NSLayoutConstraint.activate([
            metric.view.topAnchor.constraint(equalTo: view.topAnchor),
            metric.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            metric.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            metric.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controls.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            controls.widthAnchor.constraint(equalToConstant: 236),
            controls.heightAnchor.constraint(equalToConstant: 44),
            bottom
        ])
    }

    func bind(session: AISession, content: [String: String], state: [String: String]) throws {
        try metric.bind(session: session, content: content, state: state)
    }

    func workspaceActivityDidChange(isActive: Bool) {
        metric.workspaceActivityDidChange(isActive: isActive)
    }

    func safeAreaDidChange(_ insets: UIEdgeInsets) {
        controlsBottom?.constant = -insets.bottom - 12
        metric.safeAreaDidChange(insets)
    }

    func unbind() {
        metric.unbind()
    }

    func dispose() {
        metric.dispose()
    }
}

private struct DemoMetricReadTool: ToolProtocol {
    let source: DemoWorkspaceMetricSource
    let name = "read"
    let description = "Read one simulated service load measurement."
    let parameters = Tool.Schema(properties: [:])
    let safetyLevel: Tool.SafetyLevel = .safe

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        await MainActor.run {
            guard source.session === session else {
                return .error("此会话未绑定指标数据源。")
            }
            return .text("模拟服务负载：\(Int(source.latest.value))%")
        }
    }
}

private struct DemoMetricModel: ModelProvider {
    static let callID = "demo-load"
    let name = "demo-metric"
    let baseURL = "local://metric-demo"
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "local")]
    let requestTimeout: TimeInterval = 5

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            if let message = messages.last, case .toolResult(let result)? = message.content.first {
                continuation.yield(.textDelta(result.content))
                continuation.yield(.done(stopReason: .endTurn))
            } else {
                continuation.yield(.toolCall(.init(id: Self.callID, name: "demometric_read", arguments: [:])))
                continuation.yield(.done(stopReason: .toolUse))
            }
            continuation.finish()
        }
    }
}

actor DemoMetricSessionStorage: SessionStorage {
    private let storage = FileSessionStorage(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("workspace-metric-sessions-\(UUID().uuidString)", isDirectory: true))
    private(set) var saves = 0

    func save(session: SessionSnapshot) async throws {
        try await storage.save(session: session)
        saves += 1
    }

    func load(id: String) async throws -> SessionSnapshot? {
        try await storage.load(id: id)
    }

    func loadAll() async throws -> [SessionSnapshot] {
        try await storage.loadAll()
    }

    func delete(id: String) async throws {
        try await storage.delete(id: id)
    }
}
