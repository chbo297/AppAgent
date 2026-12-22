import XCTest
@testable import AppAgent

final class RequestContextTests: XCTestCase {
    func testResultReferenceScopesProviderAndToolToTheRequestAndPersistsVerbatimInput() async throws {
        let provider = ContextModel()
        let models = ModelProviderCentral()
        await models.register(name: provider.name, provider: provider)
        let tool = ResultReferenceProbeTool()
        let tools = ToolCentral()
        await tools.register(tool)
        let agent = AIAgent(
            id: "result-reference", profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "context-model/m"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession()
        let reference = AIAgentResultReference(
            sessionID: session.id, listID: "demo.places", version: UUID(), itemKey: "east@1",
            expiresAt: Date().addingTimeInterval(120), ordinal: 2
        )

        for await _ in session.sendMessage("第二个", resultReference: reference) {
        }
        let toolReference = await tool.reference
        XCTAssertEqual(toolReference, reference)
        XCTAssertNil(session.activeResultReference, "A reader outside the executing task must not inherit a selection.")
        XCTAssertEqual(provider.requests.count, 2)
        for request in provider.requests {
            let input = try XCTUnwrap(request.last(where: \.isGenuineUserInput))
            XCTAssertEqual(input.resultReference, reference)
            XCTAssertTrue(input.text.contains("\"itemKey\":\"east@1\""))
            XCTAssertEqual(input.text.components(separatedBy: "[App-provided result reference").count, 2)
        }
        let input = try XCTUnwrap(session.messages.first(where: \.isGenuineUserInput))
        XCTAssertEqual(input.text, "第二个")
        let restored = try JSONDecoder().decode(AIAgentMessage.self, from: JSONEncoder().encode(input))
        XCTAssertEqual(restored.resultReference, reference)
        XCTAssertEqual(restored.text, "第二个")
        let legacy = try JSONDecoder().decode(
            AIAgentMessage.self, from: JSONEncoder().encode(AIAgentMessage.user("旧消息"))
        )
        XCTAssertNil(legacy.resultReference)

        for await _ in session.sendMessage("新的问题") {
        }
        let ordinary = try XCTUnwrap(provider.requests.last)
        XCTAssertFalse(ordinary.contains {
            $0.resultReference != nil || $0.text.contains("east@1")
        })

        let other = await agent.createSession()
        let expired = AIAgentResultReference(
            sessionID: session.id, listID: reference.listID, version: reference.version,
            itemKey: reference.itemKey, expiresAt: .distantPast, ordinal: 2
        )
        for (target, value, expected) in [
            (other, reference, AIAgentResultReferenceError.wrongSession),
            (session, expired, AIAgentResultReferenceError.expired)
        ] {
            var terminalErrors: [AIAgentResultReferenceError] = []
            for await event in target.sendMessage("第二个", resultReference: value) {
                if case .error(let error) = event, let typed = error as? AIAgentResultReferenceError {
                    terminalErrors.append(typed)
                }
            }
            XCTAssertEqual(terminalErrors, [expected])
            XCTAssertNil(target.messages.last(where: \.isGenuineUserInput)?.resultReference)
        }
        XCTAssertEqual(provider.requests.count, 3, "Invalid references must stop before inference.")
    }

    func testSkillSelectionReachesFirstRequestAndExpiresWithTurn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let manager = SkillsManager(bundledSkillsURL: root.appendingPathComponent("bundle"), userSkillsURL: root)
        try await manager.createSkill(name: "guide", content: """
        ---
        name: guide
        description: summarize a book
        user-invocable: false
        ---
        BODY-AUTO
        """)
        try await manager.createSkill(name: "manual", content: """
        ---
        name: manual
        description: only by selection
        disable-model-invocation: true
        ---
        BODY-MANUAL
        """)
        let provider = ContextModel(toolCallOnFirstRequest: false, outputLimitOnFirstRequest: true)
        let models = ModelProviderCentral()
        await models.register(name: provider.name, provider: provider)
        let tools = ToolCentral()
        await tools.register(SkillTool())
        let agent = AIAgent(
            id: "skill-request", profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "context-model/m"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage(),
            skillsManager: manager
        )
        let session = await agent.createSession()
        let choices = await session.userInvocableSkills()
        XCTAssertEqual(choices.map(\.name), ["design-to-page", "manual"])
        for await _ in session.sendMessage("summarize this", skillName: "manual") {
        }
        XCTAssertEqual(provider.requests.count, 2, "Includes one continuation of the selected turn")
        for request in provider.requests {
            let notes = request.filter { message in
                message.text.contains("BODY-MANUAL")
            }
            XCTAssertEqual(notes.count, 1)
            XCTAssertEqual(notes.first?.role, .user)
            XCTAssertEqual(notes.first?.displayPolicy, .hidden)
        }
        XCTAssertEqual(provider.requests.first?.last?.text, "summarize this")
        for await _ in session.sendMessage("new question") {
        }
        let ordinary = try XCTUnwrap(provider.requests.last).map(\.text).joined()
        XCTAssertTrue(ordinary.contains("summarize a book"))
        XCTAssertFalse(ordinary.contains("BODY-AUTO"))
        XCTAssertFalse(ordinary.contains("design-to-page"))
        XCTAssertFalse(ordinary.contains("BODY-MANUAL"))
        XCTAssertFalse(ordinary.contains("only by selection"))
        for await _ in session.sendMessage("try to select hidden entry", skillName: "guide") {
        }
        XCTAssertEqual(provider.requests.count, 3)
        XCTAssertEqual(session.turnRecord(turnID: 3)?.failedStage, .preparing)
    }

    func testOnDemandSkillAndLinkedReferenceStayOutOfUnrelatedRequests() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let folder = root.appendingPathComponent("inspect")
        let references = folder.appendingPathComponent("references")
        try FileManager.default.createDirectory(at: references, withIntermediateDirectories: true)
        try """
        ---
        name: inspect
        description: Optional analysis instructions
        listed-in-request-index: false
        ---
        PROCEDURE-MARKER
        """.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try "REFERENCE-MARKER".write(to: references.appendingPathComponent("topic.md"), atomically: true, encoding: .utf8)
        let manager = SkillsManager(bundledSkillsURL: root, userSkillsURL: root.appendingPathComponent("user"))
        let index = await manager.modelSkillIndex()
        XCTAssertNil(index)
        let listed = await manager.listSkills()
        XCTAssertTrue(listed.contains {
            $0.name == "inspect" && $0.modelInvocable && $0.userInvocable
        })

        let provider = ContextModel(toolCallOnFirstRequest: false)
        provider.skillLoadAttempts = [2, 5]
        let models = ModelProviderCentral()
        await models.register(name: provider.name, provider: provider)
        let tools = ToolCentral()
        await tools.register(SkillTool())
        var profile = AIAgentProfile(autoPersist: false, registerBuiltInTools: false)
        let legacy = try JSONDecoder().decode(AIAgentExecutionPolicy.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.defersHistoricalSkillReferences)
        profile.executionPolicy.defersHistoricalSkillReferences = true
        let encoded = try JSONEncoder().encode(profile.executionPolicy)
        XCTAssertTrue(try JSONDecoder().decode(AIAgentExecutionPolicy.self, from: encoded).defersHistoricalSkillReferences)
        let agent = AIAgent(
            id: "on-demand", profile: profile,
            toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "context-model/m"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage(), skillsManager: manager
        )
        let session = await agent.createSession()
        for request in ["ordinary", "analyze", "other topic", "analyze again"] {
            for await _ in session.sendMessage(request) {
            }
        }
        func receipts(_ messages: [AIAgentMessage]) -> [String] {
            messages.flatMap(\.content).compactMap { part in
                guard case .toolResult(let receipt) = part else {
                    return nil
                }
                return receipt.content
            }
        }
        XCTAssertEqual(provider.requests.count, 6)
        for (i, messages) in provider.requests.enumerated() {
            XCTAssertFalse(messages.contains {
                $0.text.contains("Optional analysis instructions")
            })
            for token in ["PROCEDURE-MARKER", "REFERENCE-MARKER"] {
                XCTAssertEqual(receipts(messages).filter {
                    $0.contains(token)
                }.count, [2, 5].contains(i) ? 1 : 0, "request \(i)")
            }
        }
        XCTAssertEqual(receipts(session.messages).filter {
            $0.contains("REFERENCE-MARKER")
        }.count, 2)
        let ordinary = SimpleContextCompressor.compactingEarlierSkillLoads(session.messages, currentTurnID: 5)
        XCTAssertEqual(receipts(ordinary).filter {
            $0.contains("REFERENCE-MARKER")
        }.count, 2, "Other hosts retain their default behavior")
    }

    func testLoadedSkillBodyOnlyTravelsWithinItsTurn() throws {
        let call = AIAgentMessage.ToolCall(id: "design", name: "skill", arguments: [
            "op": .string("load"), "name": .string("design-to-page")
        ])
        let result = AIAgentMessage.ToolCallResult(toolCallId: call.id, content: "Full design instructions")
        let history = [
            AIAgentMessage(role: .assistant, content: [.toolUse(call)], turnID: 1),
            AIAgentMessage(role: .user, content: [.toolResult(result)], turnID: 1)
        ]
        func sentBody(for turn: Int) throws -> String {
            let view = SimpleContextCompressor.compactingEarlierSkillLoads(history, currentTurnID: turn)
            guard case .toolResult(let result)? = view.last?.content.first else {
                XCTFail("Expected a tool result")
                return ""
            }
            return result.content
        }
        XCTAssertEqual(try sentBody(for: 1), result.content)
        XCTAssertEqual(try sentBody(for: 2), "Loaded skill: design-to-page. Reload if needed.")
    }

    func testSkillReuseRequiresTheFullResultInTheLiveTurn() throws {
        func load(_ id: String, turn: Int = 1) -> AIAgentMessage {
            let call = AIAgentMessage.ToolCall(id: id, name: "skill", arguments: [
                "op": .string("load"), "name": .string("guide"), "file_path": .string("SKILL.md")
            ])
            return AIAgentMessage(role: .assistant, content: [.toolUse(call)], turnID: turn)
        }
        let body = Tool.Output.json(.object([
            "name": .string("guide"), "content": .string(String(repeating: "step ", count: 2000))
        ])).stringValue
        func result(_ id: String, _ text: String, turn: Int = 1, error: Bool = false) -> AIAgentMessage {
            let receipt = AIAgentMessage.ToolCallResult(toolCallId: id, content: text, isError: error)
            return AIAgentMessage(role: .user, content: [.toolResult(receipt)], turnID: turn)
        }
        let latest = result("b", body)
        func projected(_ previous: [AIAgentMessage]) throws -> String {
            let message = SimpleContextCompressor.reusingSkillLoads(latest, in: previous + [load("b")])
            guard case .toolResult(let output)? = message.content.first else {
                XCTFail("Missing tool result")
                return ""
            }
            XCTAssertEqual(output.toolCallId, "b")
            return output.content
        }
        let first = [load("a"), result("a", body)]
        let reused = try projected(first)
        XCTAssertLessThan(reused.utf8.count, 100)
        XCTAssertTrue(reused.contains("guide/SKILL.md"))
        XCTAssertEqual(try projected([]), body)
        XCTAssertEqual(try projected([load("a"), result("a", body + "changed")]), body)
        XCTAssertEqual(try projected([load("a"), result("a", body, error: true)]), body)
        XCTAssertEqual(try projected([load("a", turn: 0), result("a", body, turn: 0)]), body)
        let history = SimpleContextCompressor.compactingEarlierSkillLoads(first, currentTurnID: 2)
        guard case .toolResult(let compact)? = history.last?.content.first else {
            return XCTFail("Missing historical result")
        }
        XCTAssertEqual(compact.content, "Loaded skill: guide. Reload if needed.")
    }

    func testSharedRegistryRoutesSkillLoadsToEachOwningAgent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let registry = ToolCentral()
        func agent(named id: String) async throws -> AIAgent {
            let manager = SkillsManager(bundledSkillsURL: root.appendingPathComponent("bundle"),
                                        userSkillsURL: root.appendingPathComponent(id))
            try await manager.createSkill(name: "shared-name", content: "body owned by \(id)")
            let owner = AIAgent(id: id, toolCentral: registry, memoryStorage: InMemoryMemoryStorage(),
                                sessionStorage: InMemorySessionStorage(), skillsManager: manager)
            await owner.ensureReady()
            return owner
        }
        let first = try await agent(named: "first")
        let second = try await agent(named: "second")
        for owner in [first, second] {
            let session = await owner.createSession()
            let tool = try XCTUnwrap(session.tool(named: "skill"))
            let output = try await tool.execute(arguments: ["op": .string("load"), "name": .string("shared-name")],
                                                session: session)
            XCTAssertTrue(output.stringValue.contains("body owned by \(owner.id)"))
        }
    }

    func testFixedPrefixIsStableWhileRuntimeInputsChange() async throws {
        let context = AIAgentContext(promptBuilders: [PromptBuilder("dynamic rule one")])
        let agent = AIAgent(
            id: "context-prefix", profile: .init(identity: "fixed agent", registerBuiltInTools: false),
            hostProfile: .init(name: "test app", definition: "fixed host"), context: context,
            toolCentral: ToolCentral(), sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession()
        session.context.promptParts = [.content(SystemPrompt("local one"))]
        let before = await session.executor.assembleSystemPrompt(session: session, offer: .init(tools: []))
        context.promptBuilders = [PromptBuilder("dynamic rule two")]
        session.context.promptParts = [.content(SystemPrompt("local two"))]
        agent.hostProfile.definition = "later host profile"
        let after = await session.executor.assembleSystemPrompt(session: session, offer: .init(tools: []))
        func fixed(_ parts: [ContentOrCacheControl<SystemPrompt>]) -> [String] {
            var result: [String] = []
            for part in parts {
                switch part {
                case .cacheControl:
                    return result
                case .content(let prompt):
                    result.append(prompt.text)
                }
            }
            return result
        }
        XCTAssertEqual(fixed(before), fixed(after))
        XCTAssertTrue(fixed(after).joined().contains("fixed host"))
        XCTAssertFalse(fixed(after).joined().contains("dynamic rule"))

        let fields = OpenAIResponsesMapper.promptFields(
            system: after, messages: [.user("current")], explicitCaching: false
        )
        let input = try XCTUnwrap(fields["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 2)
        XCTAssertEqual(input.first?["content"] as? String, fixed(after).joined(separator: "\n\n"))
        XCTAssertEqual(fields["instructions"] as? String, "dynamic rule two\n\nlocal two")
    }

    func testRestorePreservesHostDefinitionAndReconnectsCurrentContext() async throws {
        let storage = InMemorySessionStorage()
        let original = AIAgent(
            id: "context-restore",
            profile: .init(maxIterations: 7, autoPersist: false, registerBuiltInTools: false),
            hostProfile: .init(name: "test app", definition: "original host"),
            toolCentral: ToolCentral(), sessionStorage: storage
        )
        let session = await original.createSession()
        try await original.sessionManager.saveSession(session)
        let hostProfile = HostAppProfile(name: "test app", definition: "current host")
        let context = AIAgentContext(promptBuilders: [PromptBuilder("current runtime rule")])
        let agent = AIAgent(
            id: original.id,
            profile: .init(maxIterations: 19, autoPersist: false, registerBuiltInTools: false),
            hostProfile: hostProfile, context: context,
            toolCentral: ToolCentral(), sessionStorage: storage
        )
        try await agent.restoreAll()
        let restored = try XCTUnwrap(agent.session(id: session.id))
        XCTAssertEqual(restored.agentMask?.hostProfile, hostProfile)
        XCTAssertEqual(restored.agentMask?.executionPolicy.maxIterations, 7)
        XCTAssertTrue(restored.context.defaultContext === context)
        let parts = await restored.executor.assembleSystemPrompt(session: restored, offer: .init(tools: []))
        let prompt = SystemPrompt.joinedText(parts)
        XCTAssertTrue(prompt.contains("current host"))
        XCTAssertTrue(prompt.contains("current runtime rule"))
        XCTAssertFalse(prompt.contains("original host"))
    }

    func testContextMessagesPreserveOriginsAndExplicitRemoval() throws {
        let sameLabel = "city"
        let before = MessageContextSnapshot(scopes: [
            "agent": [.init(label: sameLabel, value: "北京")],
            "session": [.init(label: sameLabel, value: "上海")]
        ])
        let full = try XCTUnwrap(MessageContextFormatter.message(before, previous: nil, turnID: 1))
        XCTAssertTrue(full.text.contains("北京"))
        XCTAssertTrue(full.text.contains("上海"))
        XCTAssertFalse(full.opensTurn)
        XCTAssertNil(MessageContextFormatter.message(before, previous: before, turnID: 1))
        let after = MessageContextSnapshot(scopes: ["agent": before.scopes["agent"] ?? [], "session": []])
        let change = try XCTUnwrap(MessageContextFormatter.message(after, previous: before, turnID: 1))
        XCTAssertTrue(change.text.contains("\"session\":[]"))
        XCTAssertFalse(change.text.contains("北京"))
    }

    func testToolContinuationRetainsFullContextAndAddsOnlyChangedScope() async throws {
        let facts = ContextFacts()
        let hostState = HostStateStore()
        hostState.setField("before", forKey: "page")
        let provider = ContextModel()
        let tools = ToolCentral()
        await tools.register(ContextChangeTool(facts: facts, hostState: hostState))
        let models = ModelProviderCentral()
        await models.register(name: "context-model", provider: provider)
        let agent = AIAgent(
            id: "context-loop", profile: .init(autoPersist: false, registerBuiltInTools: false),
            context: .init(messageContextProviders: [facts], hostStateProvider: hostState),
            toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "context-model/m"),
            sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession()
        session.context.messageContextProviders = [ClosureMessageContextProvider {
            [.init(label: "task", value: "local")]
        }]
        for await _ in session.sendMessage("request") {
        }
        let requests = provider.requests
        XCTAssertEqual(requests.count, 2)
        guard requests.count == 2 else {
            return
        }
        let first = requests[0].filter { message in
            message.messageType == .context
        }
        let second = requests[1].filter { message in
            message.messageType == .context
        }
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 2)
        guard first.count == 1, second.count == 2 else {
            return
        }
        XCTAssertEqual(first[0].id, second[0].id, "Do not mutate the committed prefix")
        XCTAssertTrue(second[0].text.contains("before"))
        XCTAssertTrue(second[1].text.contains("after"))
        XCTAssertFalse(second[1].text.contains("local"))
        XCTAssertEqual(requests[0].last?.text, "request")
        XCTAssertEqual(requests[0].map(\.messageType), [.context, .hostState, .user])
        let hostFrames = requests[1].filter { message in
            message.isHostContext
        }
        XCTAssertEqual(hostFrames.count, 2)
        XCTAssertEqual(try XCTUnwrap(hostFrames.first).id, try XCTUnwrap(requests[0].dropFirst().first).id)
        let resultIndex = try XCTUnwrap(requests[1].firstIndex { message in
            message.messageType == .toolResult
        })
        XCTAssertEqual(try XCTUnwrap(requests[1].prefix(resultIndex).last).messageType, .toolCall)
        let following = Array(requests[1].dropFirst(resultIndex + 1).prefix(2))
        XCTAssertEqual(following.map(\.messageType), [.context, .hostStateChange])
        let savedHostFrames = session.messages.filter { message in
            message.isHostContext
        }
        XCTAssertEqual(savedHostFrames.map(\.id), hostFrames.map(\.id))
        let observations = session.messages.filter { message in
            message.messageType == .context
        }
        XCTAssertEqual(observations.count, 2, "Successful observations remain in the canonical message history")
        XCTAssertTrue(observations.allSatisfy { message in
            message.displayPolicy == .hidden && !message.opensTurn
        })
        for protocolName in APIProtocol.allCases.prefix(3) {
            switch protocolName {
            case .anthropicMessages:
                let wire = AnthropicMapper.toAnthropicMessages(requests[1])
                XCTAssertFalse(wire.isEmpty)
            case .openaiCompletions:
                let wire = OpenAIChatCompletionsMapper.toMessages(requests[1], system: [.content(SystemPrompt("fixed"))])
                XCTAssertEqual(wire.first?["role"] as? String, "system")
            case .openaiResponses:
                XCTAssertFalse(OpenAIResponsesMapper.toInput(requests[1]).isEmpty)
            default:
                break
            }
        }
    }

    func testRemovedHostSourceClearsLiveAndRestoredHistoryOnlyAfterSuccessfulRetry() async throws {
        for restoresSession in [false, true] {
            let hostState = HostStateStore()
            hostState.setField("before", forKey: "page")
            let provider = ContextModel(toolCallOnFirstRequest: false, failingRequests: [2])
            let models = ModelProviderCentral()
            await models.register(name: "context-model", provider: provider)
            let storage = InMemorySessionStorage()
            let agentID = "context-removal-\(UUID().uuidString)"
            func makeAgent(context: AIAgentContext) -> AIAgent {
                AIAgent(
                    id: agentID, profile: .init(autoPersist: false, registerBuiltInTools: false),
                    context: context, toolCentral: ToolCentral(), providerCentral: models,
                    modelPolicy: .init(primary: "context-model/m"),
                    memoryStorage: InMemoryMemoryStorage(), sessionStorage: storage
                )
            }
            var agent = makeAgent(context: .init(hostStateProvider: hostState))
            var session = await agent.createSession()
            for await _ in session.sendMessage("initial request") {
            }
            XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)
            XCTAssertEqual(provider.requests.count, 1)
            let initialHistory = session.messages
            let initialHostFrame = try XCTUnwrap(initialHistory.first { message in
                message.isHostContext
            })
            XCTAssertEqual(initialHostFrame.hostContextPayloads, [.state(HostState(fields: ["page": "before"]))])
            XCTAssertTrue(provider.requests.first?.contains { message in
                message.id == initialHostFrame.id
            } ?? false)

            agent.context.hostStateProvider = nil
            if restoresSession {
                try await agent.sessionManager.saveSession(session)
                let restoredAgent = makeAgent(context: .init())
                try await restoredAgent.restoreAll()
                session = try XCTUnwrap(restoredAgent.session(id: session.id))
                agent = restoredAgent
                XCTAssertEqual(session.messages.map(\.id), initialHistory.map(\.id))
            }
            XCTAssertNil(agent.context.hostStateProvider)
            XCTAssertTrue(session.context.defaultContext === agent.context)

            // 先让清空请求失败，直接检查尚未成功时的完整会话历史。
            let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
            var failures = 0
            for await event in executor.run("retry request") {
                if case .error = event {
                    failures += 1
                }
            }
            XCTAssertEqual(failures, 1)
            XCTAssertEqual(provider.requests.count, 2)
            let failedRequest = try XCTUnwrap(provider.requests.last)
            let failedClear = try XCTUnwrap(failedRequest.last { message in
                message.isHostContext
            })
            XCTAssertEqual(failedClear.hostContextPayloads, [.state(HostState(fields: [:]))])
            XCTAssertEqual(Array(failedRequest.suffix(3)).map(\.messageType), [.context, .hostState, .user])
            XCTAssertEqual(failedRequest.last?.text, "retry request")
            XCTAssertEqual(Array(failedRequest.prefix(initialHistory.count)).map(\.id), initialHistory.map(\.id))
            XCTAssertEqual(session.messages.map(\.messageType), initialHistory.map(\.messageType) + [.user])
            XCTAssertEqual(Array(session.messages.prefix(initialHistory.count)).map(\.id), initialHistory.map(\.id))
            let failedObservations = failedRequest.filter { message in
                message.turnID == 2 && (message.messageType == .context || message.isHostContext)
            }
            XCTAssertEqual(failedObservations.count, 2)
            XCTAssertFalse(session.messages.contains { message in
                failedObservations.contains { observation in
                    observation.id == message.id
                }
            }, "A failed request must not commit either context or host observations")

            // 用户重新请求成功：失败帧不重放，也不能用请求视图覆盖完整隐藏历史。
            for await _ in executor.run("retry request") {
            }
            XCTAssertEqual(session.turnRecord(turnID: 3)?.outcome, .answered)
            XCTAssertEqual(provider.requests.count, 3)
            let retryRequest = try XCTUnwrap(provider.requests.last)
            let committedClear = try XCTUnwrap(retryRequest.last { message in
                message.isHostContext
            })
            XCTAssertEqual(committedClear.hostContextPayloads, failedClear.hostContextPayloads)
            XCTAssertNotEqual(committedClear.id, failedClear.id)
            XCTAssertEqual(Array(retryRequest.suffix(3)).map(\.messageType), [.context, .hostState, .user])
            XCTAssertEqual(retryRequest.last?.text, "retry request")
            XCTAssertFalse(retryRequest.contains { message in
                failedObservations.contains { observation in
                    observation.id == message.id
                }
            })
            XCTAssertEqual(Array(session.messages.prefix(initialHistory.count)).map(\.id), initialHistory.map(\.id))
            XCTAssertEqual(session.messages.filter { message in
                message.isGenuineUserInput
            }.map(\.text), ["initial request", "retry request", "retry request"])
            let savedHostFrames = session.messages.filter { message in
                message.isHostContext
            }
            XCTAssertEqual(savedHostFrames.map(\.id), [initialHostFrame.id, committedClear.id])
            XCTAssertTrue(savedHostFrames.allSatisfy { message in
                message.displayPolicy == .hidden && !message.opensTurn
            })
            XCTAssertFalse(session.messages.contains { message in
                failedObservations.contains { observation in
                    observation.id == message.id
                }
            })
            let clearIndex = try XCTUnwrap(session.messages.firstIndex { message in
                message.id == committedClear.id
            })
            let afterClear = Array(session.messages.dropFirst(clearIndex + 1))
            XCTAssertEqual(afterClear.map(\.messageType), [.user, .assistant])
            XCTAssertEqual(afterClear.first?.turnID, 3)
        }
    }

    func testHostSourceChangedWhileFactsAreSuspendedUsesLatestSource() async throws {
        for removesSource in [false, true] {
            let oldSource = HostStateStore()
            oldSource.setField("committed old state", forKey: "page")
            let provider = ContextModel(toolCallOnFirstRequest: false)
            let models = ModelProviderCentral()
            await models.register(name: "context-model", provider: provider)
            let agent = AIAgent(
                id: "context-source-change-\(UUID().uuidString)",
                profile: .init(autoPersist: false, registerBuiltInTools: false),
                context: .init(hostStateProvider: oldSource),
                toolCentral: ToolCentral(), providerCentral: models,
                modelPolicy: .init(primary: "context-model/m"),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
            )
            let session = await agent.createSession()
            for await _ in session.executor.run("initial request") {
            }
            XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)
            let initialHistory = session.messages

            oldSource.setField("stale pending state", forKey: "page")
            let entered = expectation(description: "Facts are suspended before source change")
            let gate = ReadySignal()
            agent.context.messageContextProviders = [ClosureMessageContextProvider {
                entered.fulfill()
                await gate.wait()
                return [.init(label: "fact", value: "current fact")]
            }]
            let stream = session.executor.run("current request")
            let drain = Task {
                for await _ in stream {
                }
            }
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(provider.requests.count, 1)
            let expectedFields: [String: String]
            if removesSource {
                agent.context.hostStateProvider = nil
                expectedFields = [:]
            } else {
                let newSource = HostStateStore()
                newSource.setField("new source state", forKey: "page")
                agent.context.hostStateProvider = newSource
                expectedFields = ["page": "new source state"]
            }
            await gate.signal()
            await drain.value

            XCTAssertEqual(provider.requests.count, 2, "Source changes must not duplicate the model request")
            let request = try XCTUnwrap(provider.requests.last)
            let currentFrames = request.filter { message in
                message.turnID == 2 && message.isHostContext
            }
            XCTAssertEqual(currentFrames.count, 1)
            let frame = try XCTUnwrap(currentFrames.first)
            XCTAssertEqual(frame.hostContextPayloads, [.state(HostState(fields: expectedFields))],
                           "The request must use the source selected after facts resume, not the old preparation")
            XCTAssertFalse(frame.text.contains("stale pending state"))
            XCTAssertEqual(Array(request.suffix(3)).map(\.messageType), [.context, .hostState, .user])
            XCTAssertEqual(Array(session.messages.prefix(initialHistory.count)).map(\.id), initialHistory.map(\.id))
            XCTAssertTrue(session.messages.contains { message in
                message.id == frame.id
            }, "The latest host observation must commit with the answer")
            let modelSeenFields = await session.hostStateReporter.currentModelSeenFields()
            XCTAssertEqual(modelSeenFields, expectedFields)
            XCTAssertEqual(session.turnRecord(turnID: 2)?.outcome, .answered)
            XCTAssertNil(session.uiState.lastError)
        }
    }

    func testCancelledOrReplacedRunDoesNotRequestModelAfterContextResumes() async throws {
        for replacesRun in [false, true] {
            let entered = expectation(description: "External context provider is suspended")
            let gate = ReadySignal()
            let facts = ClosureMessageContextProvider {
                entered.fulfill()

                // ReadySignal deliberately does not resume in response to task cancellation.
                await gate.wait()
                return [.init(label: "fact", value: "old observation")]
            }
            let hostState = HostStateStore()
            hostState.setField("before", forKey: "page")
            let provider = ContextModel(toolCallOnFirstRequest: false)
            let models = ModelProviderCentral()
            await models.register(name: "context-model", provider: provider)
            let agent = AIAgent(
                id: "context-cancel-\(UUID().uuidString)",
                profile: .init(autoPersist: false, registerBuiltInTools: false),
                context: .init(hostStateProvider: hostState),
                toolCentral: ToolCentral(), providerCentral: models,
                modelPolicy: .init(primary: "context-model/m"),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
            )
            let session = await agent.createSession()
            if replacesRun {
                session.context.messageContextProviders = [facts]
            } else {
                agent.context.messageContextProviders = [facts]
            }
            let oldStream = session.executor.run("old request")
            let oldDrain = Task {
                var events: [AIAgentEvent] = []
                for await event in oldStream {
                    events.append(event)
                }
                return events
            }
            await fulfillment(of: [entered], timeout: 2)
            XCTAssertTrue(provider.requests.isEmpty)
            XCTAssertNil(session.turnRecord(turnID: 1)?.outcome)
            let uncommittedFields = await session.hostStateReporter.currentModelSeenFields()
            XCTAssertNil(uncommittedFields)

            if replacesRun {
                session.context.messageContextProviders = []
                for await _ in session.executor.run("replacement request") {
                }
                XCTAssertEqual(session.turnRecord(turnID: 2)?.outcome, .answered)
                XCTAssertEqual(provider.requests.count, 1)
            } else {
                session.executor.cancel()
            }
            let historyBeforeRelease = session.messages.map(\.id)
            let fieldsBeforeRelease = await session.hostStateReporter.currentModelSeenFields()
            await gate.signal()
            let events = await oldDrain.value

            let terminals = events.filter { event in
                switch event {
                case .completed, .error:
                    return true
                default:
                    return false
                }
            }
            XCTAssertEqual(terminals.count, 1)
            if case .error(let error) = terminals.first {
                XCTAssertTrue(ErrorClassifier.isCancellation(error), "Expected cancellation, got \(error)")
            } else {
                XCTFail("The superseded run must terminate with cancellation")
            }
            XCTAssertEqual(provider.requests.count, replacesRun ? 1 : 0,
                           "Resuming stale context must not start an old model request")
            XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .cancelled)
            XCTAssertEqual(session.messages.map(\.id), historyBeforeRelease,
                           "The old run must not overwrite the replacement's history")
            XCTAssertFalse(session.messages.contains { message in
                message.turnID == 1 && (message.messageType == .context || message.isHostContext)
            }, "Cancelled observations must not enter the original session's history")
            let fieldsAfterRelease = await session.hostStateReporter.currentModelSeenFields()
            XCTAssertEqual(fieldsAfterRelease, fieldsBeforeRelease)
            XCTAssertNil(session.uiState.lastError)
        }
    }

    func testSuccessfulObservationsSurviveToolWaitCancellationAndReplacement() async throws {
        for (continuesOutput, replacesRun) in [(false, false), (false, true), (true, false), (true, true)] {
            let entered = expectation(description: "Tool or output continuation waits after a successful response")
            let gate = ReadySignal()
            let hostState = HostStateStore()
            hostState.setField("observed page", forKey: "page")
            let provider = ContextModel(
                toolCallOnFirstRequest: !continuesOutput, outputLimitOnFirstRequest: continuesOutput,
                requestGate: continuesOutput ? gate : nil, requestIssued: continuesOutput ? entered : nil,
                gatedRequest: 2
            )
            let tools = ToolCentral()
            await tools.register(ContextWaitingTool(entered: entered, gate: gate))
            let models = ModelProviderCentral()
            await models.register(name: "context-model", provider: provider)
            let agent = AIAgent(
                id: "context-success-cancel-\(UUID().uuidString)",
                profile: .init(autoPersist: false, registerBuiltInTools: false),
                context: .init(messageContextProviders: [ContextFacts()], hostStateProvider: hostState),
                toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "context-model/m"),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
            )
            let session = await agent.createSession()
            let event = HostEvent(eventId: "consumed-event", trigger: "test", action: "observed action")
            await session.hostStateReporter.post(event)
            let stream = session.executor.run("old request")
            let drain = Task {
                var terminals = 0
                for await event in stream {
                    if case .error = event {
                        terminals += 1
                    }
                    if case .completed = event {
                        terminals += 1
                    }
                }
                return terminals
            }
            await fulfillment(of: [entered], timeout: 2)
            let request = try XCTUnwrap(provider.requests.first)
            let observations = request.filter { message in
                message.messageType == .context || message.isHostContext
            }
            XCTAssertEqual(observations.count, 2)
            let pending = await session.hostStateReporter.pendingEvents()
            XCTAssertTrue(pending.isEmpty, "The successful response already consumed the event")
            XCTAssertTrue(observations.allSatisfy { observation in
                session.messages.contains { message in
                    message.id == observation.id
                }
            }, "Successful observations must be saved before awaiting tools")
            XCTAssertFalse(session.messages.contains { message in
                message.messageType == .toolCall
            }, "Do not persist an unresolved tool call without its adjacent result")
            if continuesOutput {
                XCTAssertTrue(session.messages.last?.isAgentNote ?? false)
                XCTAssertTrue(session.messages.contains { message in
                    message.role == .assistant && message.text == "partial"
                })
            }

            if replacesRun {
                for await _ in session.executor.run("replacement request") {
                }
                XCTAssertEqual(session.turnRecord(turnID: 2)?.outcome, .answered)
                let replacement = try XCTUnwrap(provider.requests.last)
                XCTAssertTrue(observations.allSatisfy { observation in
                    replacement.contains { message in
                        message.id == observation.id
                    }
                }, "A new run must carry already consumed observations, even from a cancelled tool wait")
            } else {
                session.executor.cancel()
            }
            let historyBeforeRelease = session.messages.map(\.id)
            await gate.signal()
            let terminals = await drain.value
            XCTAssertEqual(terminals, 1)
            XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .cancelled)
            XCTAssertEqual(session.messages.map(\.id), historyBeforeRelease,
                           "A late old run must neither overwrite the new run nor duplicate observations")
            XCTAssertTrue(observations.allSatisfy { observation in
                session.messages.contains { message in
                    message.id == observation.id
                }
            })
            let hostFrame = try XCTUnwrap(session.messages.first { message in
                message.turnID == 1 && message.isHostContext
            })
            XCTAssertTrue(hostFrame.hostContextPayloads.contains(.event(event)))
            XCTAssertEqual(provider.requests.count, (continuesOutput ? 2 : 1) + (replacesRun ? 1 : 0))
        }
    }

    func testLateTurnCommitRequiresSurvivingMessageIdentityAfterHistoryClear() throws {
        for clearsHistory in [false, true] {
            let session = AISession(id: UUID().uuidString, title: "History identity test")
            let oldTurnID = session.addUserMessage("old request")
            let oldRequest = try XCTUnwrap(session.messages.last)
            let oldAnswer = AIAgentMessage.assistant("old answer", turnID: oldTurnID)
            session.commitTurnMessages([oldRequest, oldAnswer], turnID: oldTurnID)
            let observation = try XCTUnwrap(MessageContextFormatter.message(
                MessageContextSnapshot(scopes: ["session": [.init(label: "fact", value: "old fact")]]),
                previous: nil, turnID: oldTurnID
            ))
            let oldAccepted = [observation, oldRequest, oldAnswer]

            if clearsHistory {
                session.clearHistory()
            }
            let newTurnID = session.addUserMessage("new request")
            let newRequest = try XCTUnwrap(session.messages.last)
            let newAnswer = AIAgentMessage.assistant("new answer", turnID: newTurnID)
            session.commitTurnMessages([newRequest, newAnswer], turnID: newTurnID)
            let historyBeforeLateCommit = session.messages.map(\.id)
            XCTAssertNotEqual(oldRequest.id, newRequest.id)

            session.commitTurnMessages(oldAccepted, turnID: oldTurnID)
            if clearsHistory {
                XCTAssertEqual(newTurnID, oldTurnID, "Clearing history reuses the old turn number")
                XCTAssertEqual(session.messages.map(\.id), historyBeforeLateCommit,
                               "Reused turnID without a surviving accepted ID must reject the entire old commit")
                XCTAssertFalse(session.messages.contains { message in
                    message.id == observation.id
                })
            } else {
                XCTAssertGreaterThan(newTurnID, oldTurnID)
                XCTAssertEqual(session.messages.map(\.id),
                               [observation.id, oldRequest.id, oldAnswer.id, newRequest.id, newAnswer.id],
                               "A surviving old turn still accepts its late facts without touching the new turn")
            }
        }
    }

    func testHostSourceChangedDuringIssuedRequestSeparatesFactAndHostCommit() async throws {
        for responseFails in [false, true] {
            let issued = expectation(description: "The first model request is already issued")
            let gate = ReadySignal()
            let oldSource = HostStateStore()
            oldSource.setField("old source", forKey: "page")
            let facts = ContextFacts()
            let provider = ContextModel(
                failingRequests: responseFails ? [1] : [], requestGate: gate, requestIssued: issued
            )
            let tools = ToolCentral()
            await tools.register(ContextChangeTool(facts: facts, hostState: oldSource))
            let models = ModelProviderCentral()
            await models.register(name: "context-model", provider: provider)
            let agent = AIAgent(
                id: "context-issued-source-\(UUID().uuidString)",
                profile: .init(autoPersist: false, registerBuiltInTools: false),
                context: .init(messageContextProviders: [facts], hostStateProvider: oldSource),
                toolCentral: tools, providerCentral: models, modelPolicy: .init(primary: "context-model/m"),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
            )
            let session = await agent.createSession()
            let originalHistory: [AIAgentMessage] = [.user("earlier input"), .assistant("earlier answer")]
            session.updateMessages(originalHistory)
            let executor = LLMExecutor(
                session: session, retryPolicy: RetryPolicy(maxRetries: 0),
                compressor: ContextHistoryCompressor(omittedIDs: Set(originalHistory.map(\.id)))
            )
            let stream = executor.run("request")
            let drain = Task {
                for await _ in stream {
                }
            }
            await fulfillment(of: [issued], timeout: 2)
            let first = try XCTUnwrap(provider.requests.first)
            XCTAssertFalse(first.contains { message in
                originalHistory.contains { original in
                    message.id == original.id
                }
            }, "Exercise a genuinely compressed provider view")
            let ordinaryFrame = try XCTUnwrap(first.first { message in
                message.messageType == .context
            })
            let staleHostFrame = try XCTUnwrap(first.first { message in
                message.isHostContext
            })
            let newSource = HostStateStore()
            newSource.setField("new source", forKey: "page")
            agent.context.hostStateProvider = newSource
            await gate.signal()
            await drain.value
            XCTAssertFalse(session.messages.contains { message in
                message.id == staleHostFrame.id
            })
            XCTAssertEqual(session.messages.contains { message in
                message.id == ordinaryFrame.id
            }, !responseFails, "Host rejection must not reject a successful ordinary context frame")
            if responseFails {
                XCTAssertEqual(provider.requests.count, 1)
                XCTAssertEqual(session.messages.map(\.messageType), [.user, .assistant, .user])
                for await _ in executor.run("retry request") {
                }
            }
            XCTAssertEqual(provider.requests.count, 2)
            let next = try XCTUnwrap(provider.requests.last)
            XCTAssertFalse(next.contains { message in
                originalHistory.contains { original in
                    message.id == original.id
                }
            }, "Host commit rejection must not rebuild the provider view from full history")
            XCTAssertEqual(Array(session.messages.prefix(originalHistory.count)).map(\.id),
                           originalHistory.map(\.id), "Neither success nor failure may overwrite complete history")
            XCTAssertFalse(next.contains { message in
                message.id == staleHostFrame.id
            })
            let fullHost = try XCTUnwrap(next.last { message in
                message.isHostContext
            })
            XCTAssertEqual(fullHost.hostContextPayloads, [.state(HostState(fields: ["page": "new source"]))])
            let frames = next.filter { message in
                message.messageType == .context
            }
            if !responseFails {
                XCTAssertEqual(frames.count, 2)
                XCTAssertEqual(frames.first?.id, ordinaryFrame.id)
                XCTAssertTrue(try XCTUnwrap(frames.last).text.contains("after"))
                XCTAssertFalse(try XCTUnwrap(frames.last).text.contains("context_state"),
                               "The successful ordinary snapshot must advance independently")
                let resultIndex = try XCTUnwrap(next.firstIndex { message in
                    message.messageType == .toolResult
                })
                XCTAssertEqual(try XCTUnwrap(next.prefix(resultIndex).last).messageType, .toolCall)
                XCTAssertEqual(Array(next.dropFirst(resultIndex + 1).prefix(2)).map(\.messageType),
                               [.context, .hostState])
            } else {
                XCTAssertFalse(next.contains { message in
                    message.id == ordinaryFrame.id
                })
                XCTAssertTrue(try XCTUnwrap(frames.last).text.contains("context_state"))
            }
            XCTAssertTrue(session.messages.contains { message in
                message.id == fullHost.id
            })
        }
    }

    func testAnthropicCacheBudgetAndResponsesOptInBoundary() {
        XCTAssertFalse(ModelSpec(id: "compatible").supportsExplicitPromptCaching)
        var system = (0..<6).map { index -> [String: Any] in
            ["type": "text", "text": String(index), "cache_control": ["type": "ephemeral"]]
        }
        var tools: [[String: Any]] = [["name": "tool", "cache_control": ["type": "ephemeral"]]]
        var messages: [[String: Any]] = [["role": "user", "content": "current"]]
        AnthropicMapper.applyCacheBreakpoints(system: &system, tools: &tools, messages: &messages)
        XCTAssertEqual(system.filter { block in
            block["cache_control"] != nil
        }.count, 2)
        let blocks = messages.last?["content"] as? [[String: Any]]
        XCTAssertNotNil(blocks?.last?["cache_control"])
    }
}

private actor ResultReferenceProbeTool: ToolProtocol {
    let name = "change_context"
    let description = "Capture the typed reference visible to this tool."
    let parameters = Tool.Schema(properties: [:])
    private(set) var reference: AIAgentResultReference?

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        reference = session.activeResultReference
        return .text("Probe done")
    }
}

private actor ContextFacts: MessageContextProvider {
    var value = "before"
    func update() {
        value = "after"
    }

    func messageContext() -> [MessageContextEntry] {
        [.init(label: "fact", value: value)]
    }
}

private struct ContextChangeTool: ToolProtocol {
    let facts: ContextFacts
    let hostState: HostStateStore
    let name = "change_context"
    let description = "Change request facts"
    let parameters = Tool.Schema(properties: [:])
    let safetyLevel: Tool.SafetyLevel = .safe
    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        await facts.update()
        hostState.setField("after", forKey: "page")
        return .text("changed")
    }
}

private struct ContextWaitingTool: ToolProtocol {
    let entered: XCTestExpectation
    let gate: ReadySignal
    let name = "change_context"
    let description = "Wait for controlled cancellation"
    let parameters = Tool.Schema(properties: [:])
    let safetyLevel: Tool.SafetyLevel = .safe

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        entered.fulfill()
        await gate.wait()
        return .text("released")
    }
}

private struct ContextHistoryCompressor: ContextCompressor {
    let omittedIDs: Set<String>

    func estimateTokens(messages: [AIAgentMessage]) -> Int {
        messages.contains { message in
            omittedIDs.contains(message.id)
        } ? 1_000_000 : 0
    }

    func compress(messages: [AIAgentMessage], targetTokens: Int) async -> [AIAgentMessage] {
        messages.filter { message in
            !omittedIDs.contains(message.id)
        }
    }
}

private final class ContextModel: ModelProvider, @unchecked Sendable {
    let name = "context-model"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "m")]
    let requestTimeout: TimeInterval = 1
    @Locked var skillLoadAttempts: Set<Int> = []
    let toolCallOnFirstRequest: Bool
    let outputLimitOnFirstRequest: Bool
    let failingRequests: Set<Int>
    let requestGate: ReadySignal?
    let requestIssued: XCTestExpectation?
    let gatedRequest: Int
    @Locked var requests: [[AIAgentMessage]] = []

    init(
        toolCallOnFirstRequest: Bool = true, failingRequests: Set<Int> = [],
        outputLimitOnFirstRequest: Bool = false, requestGate: ReadySignal? = nil,
        requestIssued: XCTestExpectation? = nil, gatedRequest: Int = 1
    ) {
        self.toolCallOnFirstRequest = toolCallOnFirstRequest
        self.outputLimitOnFirstRequest = outputLimitOnFirstRequest
        self.failingRequests = failingRequests
        self.requestGate = requestGate
        self.requestIssued = requestIssued
        self.gatedRequest = gatedRequest
    }

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let attempt = $requests.mutate { requests in
            requests.append(messages)
            return requests.count
        }
        return AsyncThrowingStream { continuation in
            if attempt == gatedRequest, let requestGate {
                requestIssued?.fulfill()
                Task {
                    await requestGate.wait()
                    self.respond(attempt: attempt, continuation: continuation)
                }
                return
            }
            respond(attempt: attempt, continuation: continuation)
        }
    }

    private func respond(
        attempt: Int, continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) {
        if failingRequests.contains(attempt) {
            continuation.finish(throwing: ModelError.httpError(statusCode: 503, body: "context request failed"))
            return
        }
        if skillLoadAttempts.contains(attempt) {
            for (key, path) in ["SKILL.md", "references/topic.md"].enumerated() {
                continuation.yield(.toolCall(.init(id: "skill-\(attempt)-\(key)", name: "skill", arguments: [
                    "op": .string("load"), "name": .string("inspect"), "file_path": .string(path)
                ])))
            }
            continuation.yield(.done(stopReason: .toolUse))
        } else if attempt == 1 && toolCallOnFirstRequest {
            continuation.yield(.toolCall(.init(id: "change", name: "change_context", arguments: [:])))
            continuation.yield(.done(stopReason: .toolUse))
        } else if attempt == 1 && outputLimitOnFirstRequest {
            continuation.yield(.textDelta("partial"))
            continuation.yield(.done(stopReason: .maxTokens))
        } else {
            continuation.yield(.textDelta("done"))
            continuation.yield(.done(stopReason: .endTurn))
        }
        continuation.finish()
    }
}
