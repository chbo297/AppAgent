import UIKit

/// A local pilot that uses the real AppAgent message, provider and tool interfaces.
@MainActor
final class DemoResultReferenceViewController: UIViewController {
    private let list = DemoResultList()
    private let rows = UIStackView()
    private let status = UILabel()
    private let versionButton = UIButton(type: .system)
    private let filterButton = UIButton(type: .system)
    private var replyVersion: UUID?
    private var agent: AIAgent?
    private var session: AISession?
    private var isSending = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "结果引用"
        view.backgroundColor = .systemBackground
        let scroll = UIScrollView()
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 12
        rows.axis = .vertical
        rows.spacing = 6
        status.numberOfLines = 0
        status.accessibilityIdentifier = "result-reference-status"
        status.text = "正在准备本地会话…"
        let instructions = UILabel()
        instructions.numberOfLines = 0
        instructions.text = "先选要回复的版本，再交换两个公园的位置。点「标记第二个」验证原版本，或直接点当前列表的某一行。"
        filterButton.addAction(UIAction { [weak self] _ in
            self?.list.toggleFilter()
            self?.render()
        }, for: .touchUpInside)
        versionButton.showsMenuAsPrimaryAction = true

        for row in [
            instructions, rows,
            button("交换两个公园", identifier: "result-reference-reorder") {
                $0.list.reorder()
                $0.render()
            },
            filterButton,
            button("替换东门结果") {
                $0.list.replaceEast()
                $0.render()
            },
            button("刷新列表版本") {
                $0.list.publish()
                $0.render()
            },
            versionButton,
            button("标记第二个", identifier: "result-reference-submit") {
                $0.send(version: $0.replyVersion, ordinal: 2, key: nil)
            },
            status
        ] {
            stack.addArrangedSubview(row)
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        let safeArea = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safeArea.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40)
        ])
        render()
        Task {
            await prepareSession()
        }
    }

    private func button(
        _ title: String, identifier: String? = nil,
        action: @escaping @MainActor (DemoResultReferenceViewController) -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { [weak self] _ in
            if let self {
                action(self)
            }
        }, for: .touchUpInside)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return button
    }

    private func render() {
        let current = list.current
        for row in rows.arrangedSubviews {
            row.removeFromSuperview()
        }
        let header = UILabel()
        header.text = "当前列表 · 版本 \(current.number)"
        header.font = .preferredFont(forTextStyle: .headline)
        rows.addArrangedSubview(header)
        for (index, key) in current.orderedKeys.enumerated() {
            let marker = list.markedKey == key ? " ✓" : ""
            rows.addArrangedSubview(button("\(index + 1). \(list.name(of: key))\(marker)") {
                $0.send(version: current.version, ordinal: index + 1, key: key)
            })
        }
        filterButton.setTitle(list.filterTitle, for: .normal)
        let selected = list.snapshots.first {
            $0.version == replyVersion
        }
        versionButton.setTitle(
            selected.map {
                "回复版本 \($0.number)"
            } ?? "选择要回复的列表版本", for: .normal
        )
        versionButton.menu = UIMenu(children: list.snapshots.reversed().map { snapshot in
            UIAction(
                title: "版本 \(snapshot.number)",
                subtitle: snapshot.orderedKeys.map {
                    list.name(of: $0)
                }.joined(separator: "、"),
                state: snapshot.version == replyVersion ? .on : .off
            ) { [weak self] _ in
                self?.replyVersion = snapshot.version
                self?.render()
            }
        })
    }

    private func prepareSession() async {
        let tools = ToolCentral()
        let models = ModelProviderCentral()
        let provider = DemoResultModel()
        do {
            try await tools.registerHost(.init(
                namespace: "demolist", displayName: "Demo 列表", summary: "标记用户选中的结果。",
                tools: [DemoMarkResultTool(list: list)]
            ))
        } catch {
            status.text = error.localizedDescription
            return
        }
        await models.register(name: provider.name, provider: provider)
        let agent = AIAgent(
            id: "result-reference-demo", profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "demo-list/local"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
        )
        self.agent = agent
        session = await agent.createSession()
        status.text = "本地会话已就绪。"
    }

    private func send(version: UUID?, ordinal: Int, key: String?) {
        guard let session, !isSending else {
            return
        }
        let reference: AIAgentResultReference
        do {
            reference = try list.resolve(version: version, ordinal: ordinal, clickedKey: key, sessionID: session.id)
        } catch {
            status.text = error.localizedDescription
            return
        }
        isSending = true
        status.text = "正在处理…"
        let stream = session.sendMessage(
            key == nil ? "标记第二个" : "标记这一项", resultReference: reference
        )
        Task { [weak self] in
            var response = "会话没有返回结果。"
            for await event in stream {
                switch event {
                case .completed(let finish): response = finish.text
                case .error(let error): response = error.localizedDescription
                default: break
                }
            }
            self?.status.text = response
            self?.isSending = false
            self?.render()
        }
    }
}

private struct DemoMarkResultTool: ToolProtocol {
    let list: DemoResultList
    let name = "mark"
    let description = "Mark the user's explicit result selection."
    let parameters = Tool.Schema(properties: [:])
    let safetyLevel: Tool.SafetyLevel = .moderate

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        await MainActor.run {
            guard let reference = session.activeResultReference else {
                return .error("请重新选择结果。")
            }
            do {
                return .text(try list.mark(reference, sessionID: session.id))
            } catch {
                return .error(error.localizedDescription)
            }
        }
    }
}

private struct DemoResultModel: ModelProvider {
    let name = "demo-list"
    let baseURL = "local://list-demo"
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "local")]
    let requestTimeout: TimeInterval = 5

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let turn = messages.last(where: \.isGenuineUserInput)
        let result = messages.last {
            $0.turnID == turn?.turnID && $0.messageType == .toolResult
        }
        return AsyncThrowingStream { continuation in
            if let result, case .toolResult(let output)? = result.content.first {
                continuation.yield(.textDelta(output.content))
                continuation.yield(.done(stopReason: .endTurn))
            } else if turn?.resultReference != nil {
                continuation.yield(.toolCall(.init(id: "mark", name: "demolist_mark", arguments: [:])))
                continuation.yield(.done(stopReason: .toolUse))
            } else {
                continuation.yield(.textDelta("请先选择列表或结果。"))
                continuation.yield(.done(stopReason: .endTurn))
            }
            continuation.finish()
        }
    }
}
