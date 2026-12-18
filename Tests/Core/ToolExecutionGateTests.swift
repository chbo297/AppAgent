import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import AppAgent

final class ToolExecutionGateTests: XCTestCase {
    func testWorkspaceModeReachesHostReadsButIsNotABusinessArgument() async throws {
        let tool = HostTool(base: CanvasTool(), namespace: "host")
        XCTAssertNotNil(tool.modelParameters.properties["workspaceMode"])
        XCTAssertNil(GateTool().modelParameters.properties["workspaceMode"])
        for mode in [nil, "new", "continue", "unknown"] {
            let gate = GateProbe()
            var arguments = ["op": JSONValue.string("draw")]
            arguments["workspaceMode"] = mode.map(JSONValue.string)
            let (agent, session, responder) = await Self.makeSession(tool: tool, gate: gate, arguments: arguments)
            defer {
                _ = agent
                _ = responder
            }
            try session.updateWorkspace { value in
                value.h5.files["index.html"] = "old page"
                value.slots["canvas"] = .init(isShown: true, content: ["drawing": "old"])
            }
            await Self.run(session, text: "allow writes")
            let checks = await gate.checks
            XCTAssertFalse(checks.isEmpty)
            XCTAssertTrue(checks.allSatisfy {
                $0.arguments["workspaceMode"] == nil
            })
            let expected = mode == "unknown" ? "old" : mode == "continue" ? "old+" : "+"
            XCTAssertEqual(session.slotContent(slot: "canvas")["drawing"], expected)
            XCTAssertEqual(session.workspace.h5.files.isEmpty, mode == nil || mode == "new")
            XCTAssertEqual(results(session).first?.isError, mode == "unknown")
        }
    }

    func testReadsDoNotCrossWritesOrUIActions() {
        let calls = ["read1", "read2", "write", "read3", "ui", "write", "read4", "read5"]
        let batches = LLMExecutor.executionBatches(calls) {
            $0.hasPrefix("read")
        }
        XCTAssertEqual(batches, [["read1", "read2"], ["write"], ["read3"], ["ui"], ["write"], ["read4", "read5"]])
        XCTAssertEqual(batches.flatMap(\.self), calls)
    }

    func testOrderingAndVisualEvidenceGuidance() throws {
        let profile = AIAgentProfile()
        XCTAssertNil(profile.toolInstructions(for: []))
        let instructions = try XCTUnwrap(profile.toolInstructions(for: [ScreenshotTool()])).text
        XCTAssertTrue(instructions.contains("independent reads"))
        XCTAssertTrue(instructions.contains("approval pauses"))
        XCTAssertTrue(instructions.contains("ambiguous or conflicting"))
    }

    func testRejectionSkipsExecutionAndAuthorizationWithFullArguments() async throws {
        let gate = GateProbe()
        let tool = GateTool()
        let arguments: [String: JSONValue] = [
            "op": .string("write"),
            "target": .object(["path": .string("workspace/item")]),
            "_why": .string("model explanation")
        ]
        let (agent, session, responder) = await Self.makeSession(tool: tool, gate: gate, arguments: arguments)
        defer {
            _ = agent
        }
        session.uiState.appendUnique("\(tool.name):write", forKey: "approvedToolOps")
        await Self.run(session, text: "read only")
        XCTAssertEqual(tool.executions, 0)
        XCTAssertEqual(responder.asked, 0)
        let results = results(session)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.isError, true)
        XCTAssertTrue(results.first?.content.contains("permission ceiling") == true)
        let checks = await gate.checks
        XCTAssertEqual(checks.count, 1)
        XCTAssertEqual(checks.first?.arguments, arguments.filter {
            $0.key != "_why"
        })
        XCTAssertEqual(checks.first?.turnID, 1)
        XCTAssertEqual(session.turnRecords[1]?.outcome, .answered)
    }

    func testPrimaryActionSurvivesLaterOperationsOnlyInItsOwnTurn() throws {
        let session = AISession(id: "action-priority")
        let run = UUID()
        session.openTurnRecord(turnID: 1, modelRef: nil, runID: run)
        func attach(_ name: String, primary: Bool = false, turn: Int = 1) {
            let action = ChatAction(toolName: name, arguments: [:], content: ChatActionContent(title: name, isPrimary: primary))
            session.attachChatAction(action, turnID: turn, runID: run)
        }
        attach("first")
        attach("second")
        XCTAssertEqual(session.turnRecords[1]?.chatAction?.toolName, "second")
        attach("result", primary: true)
        attach("revision", primary: true)
        attach("later")
        let saved = try XCTUnwrap(session.turnRecords[1]?.chatAction)
        XCTAssertEqual(saved.toolName, "revision")
        XCTAssertEqual(try JSONDecoder().decode(ChatAction.self, from: JSONEncoder().encode(saved)), saved)

        session.openTurnRecord(turnID: 2, modelRef: nil, runID: run)
        attach("other", turn: 2)
        XCTAssertEqual(session.turnRecords[2]?.chatAction?.toolName, "other")
        XCTAssertEqual(session.turnRecords[1]?.chatAction, saved)
    }

    func testRepeatActionRestoresWithoutExecutionAndRechecksCurrentGateOnTap() async throws {
        let gate = GateProbe()
        let tool = GateTool()
        let arguments: [String: JSONValue] = ["op": .string("write")]
        let hostTool = HostTool(base: tool, namespace: "host")
        let (agent, session, responder) = await Self.makeSession(tool: hostTool, gate: gate, arguments: arguments)
        defer {
            _ = agent
            _ = responder
        }
        await Self.run(session, text: "allow writes")
        XCTAssertEqual(tool.executions, 1, results(session).first?.content ?? "")
        let record = try XCTUnwrap(session.turnRecords[1])
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: JSONEncoder().encode(session.toSnapshot()))
        let action = try XCTUnwrap(snapshot.turnRecords?.first?.chatAction)
        var expectedReplay = arguments
        expectedReplay["target"] = .string("executed")
        XCTAssertEqual(action.arguments, expectedReplay)
        XCTAssertEqual(action.toolName, hostTool.name)
        XCTAssertEqual(tool.executions, 1)
        let ids = session.messages.map(\.id)
        let error = await LLMExecutor.performChatAction(action, session: session)
        XCTAssertNil(error)
        XCTAssertEqual(tool.executions, 2)
        await gate.revoke()
        let denied = await LLMExecutor.performChatAction(action, session: session)
        XCTAssertTrue(denied?.contains("permission ceiling") == true)
        XCTAssertEqual(tool.executions, 2)
        XCTAssertEqual(session.messages.map(\.id), ids)
        XCTAssertEqual(session.turnRecords[1], record)
        session.toolPolicy = .init(excludedNames: [action.toolName])
        let unavailable = await LLMExecutor.performChatAction(action, session: session)
        XCTAssertEqual(unavailable, "此入口已不可用")
        XCTAssertEqual(tool.executions, 2)
    }

    #if canImport(UIKit)
    @MainActor
    func testReopeningChatAndDoubleTappingResultExecutesOnlyOneExtraCall() async throws {
        let tool = GateTool()
        let (agent, session, _) = await Self.makeSession(tool: tool, gate: GateProbe(), arguments: ["op": .string("read")])
        await Self.run(session, text: "open")
        XCTAssertEqual(session.turnRecords[1]?.chatAction?.content.title, "Repeat")
        tool.actionTitle = "Open"
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        let controller = ui.viewController
        controller.reloadFromSession(forceScrollToBottom: true, reason: .browsing)
        let list = controller.chatPanelView.listView
        XCTAssertEqual(list.messages.count, 2)
        let table = try XCTUnwrap(list.subviews.compactMap { view in
            view as? UITableView
        }.first)
        let index = IndexPath(row: 1, section: 0)
        table.scrollToRow(at: index, at: .middle, animated: false)
        table.layoutIfNeeded()
        let button = try XCTUnwrap((table.cellForRow(at: index) as? ChatMessageCell)?.actionButton)
        XCTAssertEqual(tool.executions, 1)
        XCTAssertTrue(button.isEnabled)
        let configuration = try XCTUnwrap(button.configuration)
        XCTAssertEqual(configuration.title, "Open")
        XCTAssertEqual(configuration.baseForegroundColor, .systemBlue)
        XCTAssertEqual(configuration.cornerStyle, .fixed)
        XCTAssertEqual(configuration.background.cornerRadius, 0)
        XCTAssertEqual(configuration.contentInsets.leading, 0)
        XCTAssertEqual(configuration.imagePlacement, .trailing)
        XCTAssertNotNil(configuration.image)
        button.sendActions(for: .touchUpInside)
        button.sendActions(for: .touchUpInside)
        await controller.chatActionTask?.value
        XCTAssertEqual(tool.executions, 2)
        XCTAssertEqual(session.currentTurnID, 1)
        controller.reloadFromSession(reason: .browsing)
        XCTAssertEqual(list.messages.count, 2)
        XCTAssertEqual(tool.executions, 2)
    }
    #endif

    func testReadsPassAndPolicyUsesEachCurrentUserTurn() async {
        let gate = GateProbe()
        let tool = GateTool()
        let (agent, session, responder) = await Self.makeSession(
            tool: tool, gate: gate, arguments: ["op": .string("read")]
        )
        defer {
            _ = agent
        }
        await Self.run(session, text: "read only")
        XCTAssertEqual(tool.executions, 1)
        XCTAssertEqual(responder.asked, 0)
        XCTAssertEqual(results(session).first?.isError, false)

        let (writeAgent, writeSession, writeResponder) = await Self.makeSession(
            tool: tool, gate: gate, arguments: ["op": .string("write")]
        )
        defer {
            _ = writeAgent
        }
        await Self.run(writeSession, text: "allow writes")
        await Self.run(writeSession, text: "read only")
        XCTAssertEqual(tool.executions, 2, "Only the first user turn allows writes")
        XCTAssertEqual(writeResponder.asked, 1)
        XCTAssertEqual(results(writeSession).map(\.isError), [false, true])
    }

    func testGateRechecksAfterAsynchronousAuthorization() async {
        let gate = GateProbe()
        let tool = GateTool()
        let (agent, session, responder) = await Self.makeSession(
            tool: tool, gate: gate, arguments: ["op": .string("write")], revokeOnApproval: true
        )
        defer {
            _ = agent
        }
        await Self.run(session, text: "allow writes")
        XCTAssertEqual(responder.asked, 1)
        XCTAssertEqual(tool.executions, 0)
        XCTAssertEqual(results(session).first?.isError, true)
        let checks = await gate.checks
        XCTAssertEqual(checks.count, 2)
    }

    func testTemporaryDelegationDoesNotPersistItsOwnTurn() {
        let parent = AISession(id: "parent")
        let child = AISession(id: "child", agentMask: parent.agentMask, delegationDepth: 1)
        XCTAssertFalse(child.executionPolicy.autoPersist)
        XCTAssertTrue(parent.executionPolicy.autoPersist)
    }

    func testDelegationInheritsGateAndPreparesBeforeGeneratedUserTurn() async throws {
        let gate = GateProbe()
        let tool = GateTool()
        let (agent, parent, responder) = await Self.makeSession(
            tool: tool, gate: gate, arguments: ["op": .string("write")]
        )
        defer {
            _ = agent
        }
        parent.addUserMessage("read only")
        let output = try await DelegateTaskTool().execute(
            arguments: ["goal": .string("allow writes")], session: parent
        )
        guard case .json = output else {
            return XCTFail("Child should answer after its tool rejection: \(output)")
        }
        let preparations = await gate.preparations
        XCTAssertEqual(preparations, 1)
        let childWasEmpty = await gate.childWasEmpty
        XCTAssertTrue(childWasEmpty, "The ceiling must be bound before sendMessage")
        let checks = await gate.checks
        XCTAssertEqual(checks.count, 1)
        XCTAssertNotEqual(checks.first?.sessionID, parent.id)
        XCTAssertEqual(checks.first?.turnID, 1)
        XCTAssertEqual(tool.executions, 0, "A generated goal must not elevate the parent's ceiling")
        XCTAssertEqual(responder.asked, 0)
    }

    func testAllowingGateDoesNotOverrideReadOnly() async {
        let tool = GateTool()
        let (agent, session, responder) = await Self.makeSession(
            tool: tool, gate: GateProbe(), arguments: ["op": .string("write")], readOnly: true
        )
        defer {
            _ = agent
        }
        await Self.run(session, text: "allow writes")
        XCTAssertEqual(tool.executions, 0)
        XCTAssertEqual(responder.asked, 0)
        XCTAssertTrue(results(session).first?.content.contains("read-only") == true)
    }

    func testDirectRuntimeMutationUsesInstalledToolAndFailsClosedWhenMissing() async throws {
        let gate = GateProbe()
        let tool = GateTool()
        let (agent, session, responder) = await Self.makeSession(
            tool: tool, gate: gate, arguments: ["op": .string("read")]
        )
        defer {
            _ = agent
        }
        session.addUserMessage("read only")
        for name in [tool.name, "missing_runtime_tool"] {
            do {
                _ = try await HostInspectionAccess.context(
                    arguments: ["op": .string("write"), "scope": .string("all")],
                    session: session, tool: name, isMutation: true
                )
                XCTFail("Direct mutation must be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(
                    name == tool.name ? "permission ceiling" : "unavailable"
                ))
            }
        }
        XCTAssertEqual(responder.asked, 0)
        XCTAssertEqual(tool.executions, 0)
        let checks = await gate.checks
        XCTAssertEqual(checks.count, 1)
        XCTAssertEqual(checks.first?.arguments["scope"], .string("all"))
    }

    private static func run(_ session: AISession, text: String) async {
        for await _ in session.sendMessage(text) {
        }
    }

    private func results(_ session: AISession) -> [AIAgentMessage.ToolCallResult] {
        session.messages.flatMap(\.content).compactMap {
            if case .toolResult(let result) = $0 {
                return result
            }
            return nil
        }
    }

    private static func makeSession(
        tool: any ToolProtocol, gate: GateProbe, arguments: [String: JSONValue],
        revokeOnApproval: Bool = false, readOnly: Bool = false
    ) async -> (AIAgent, AISession, GateResponder) {
        let tools = ToolCentral()
        await tools.register(tool)
        let providers = ModelProviderCentral()
        await providers.register(name: "p", provider: GateProvider(tool: tool.name, arguments: arguments))
        let agent = AIAgent(
            id: "gate-\(UUID().uuidString)",
            profile: AIAgentProfile(
                autoPersist: false, toolMutationPolicy: readOnly ? .readOnly : .allowed,
                toolExecutionGate: gate, registerBuiltInTools: false
            ),
            toolCentral: tools, providerCentral: providers,
            modelPolicy: ModelPolicy(primary: "p/m"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession(title: "Gate")
        let responder = GateResponder(gate: gate, revokeOnApproval: revokeOnApproval)
        let registry = DecisionResponderCentral()
        registry.register(responder)
        session.decisionResponders = registry
        return (agent, session, responder)
    }
}

private actor GateProbe: ToolExecutionGate {
    struct Check: Sendable {
        let sessionID: String
        let turnID: Int
        let arguments: [String: JSONValue]
    }

    var checks: [Check] = []
    var preparations = 0
    var childWasEmpty = false
    private var ceilings: [String: Bool] = [:]
    private var revoked = false

    func revoke() {
        revoked = true
    }

    func prepareDelegation(from parent: AISession, to child: AISession) async {
        preparations += 1
        childWasEmpty = child.messages.isEmpty && child.currentTurnID == 0
        ceilings[child.id] = allowsWrites(parent)
    }

    func rejection(
        for tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) async -> String? {
        checks.append(Check(sessionID: session.id, turnID: session.currentTurnID, arguments: arguments))
        if arguments["op"]?.stringValue == "read" {
            return nil
        }
        return allowsWrites(session) ? nil : "Host permission ceiling rejects this operation."
    }

    private func allowsWrites(_ session: AISession) -> Bool {
        let input = session.messages.last {
            $0.isGenuineUserInput && $0.turnID == session.currentTurnID
        }
        return !revoked && (ceilings[session.id] ?? (input?.text == "allow writes"))
    }
}

private final class GateResponder: DecisionResponder, @unchecked Sendable {
    @Locked private(set) var asked = 0
    let gate: GateProbe
    let revokeOnApproval: Bool

    init(gate: GateProbe, revokeOnApproval: Bool) {
        self.gate = gate
        self.revokeOnApproval = revokeOnApproval
    }

    func respond(to request: DecisionRequest, session: AISession) async -> DecisionOutcome? {
        $asked.mutate {
            $0 += 1
        }
        if revokeOnApproval {
            await gate.revoke()
        }
        return .allowForSession
    }
}

private final class GateTool: ToolProtocol, @unchecked Sendable {
    let name = "gate_probe"
    let description = "Gate regression probe"
    let parameters = Tool.Schema(properties: ["op": .string(description: "Operation")], required: ["op"])
    let safetyLevel: Tool.SafetyLevel = .sensitive
    @Locked private(set) var executions = 0

    @Locked var actionTitle = "Repeat"

    func chatActionArguments(for arguments: [String: JSONValue], result: Tool.Output) -> [String: JSONValue]? {
        guard case .text(let target) = result else {
            return nil
        }
        var replay = arguments
        replay["target"] = .string(target)
        return replay
    }

    func chatAction(for arguments: [String: JSONValue]) -> ChatActionContent? {
        ChatActionContent(title: actionTitle)
    }

    func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        arguments["op"]?.stringValue == "read" ? .safe : .sensitive
    }

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        $executions.mutate {
            $0 += 1
        }
        return .text("executed")
    }
}

private struct GateProvider: ModelProvider {
    let tool: String
    let arguments: [String: JSONValue]
    let name = "gate-provider"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "m")]
    let requestTimeout: TimeInterval = 5

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let shouldCall = messages.last?.isGenuineUserInput == true
        return AsyncThrowingStream {
            if shouldCall {
                $0.yield(.toolCall(.init(id: UUID().uuidString, name: tool, arguments: arguments)))
                $0.yield(.done(stopReason: .toolUse))
            } else {
                $0.yield(.textDelta("done"))
                $0.yield(.done(stopReason: .endTurn))
            }
            $0.finish()
        }
    }
}

private struct CanvasTool: WorkspaceContentTool {
    let name = "canvas"
    let description = "Draw"
    let parameters = Tool.Schema(properties: ["op": .string()], required: ["op"])

    func workspaceMode(for arguments: [String: JSONValue]) -> WorkspaceMode? {
        .new
    }

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        guard arguments["workspaceMode"] == nil else {
            return .error("unexpected metadata")
        }
        let content = session.slotContent(slot: "canvas")["drawing"] ?? ""
        try session.updateWorkspace { data in
            data.slots["canvas"] = .init(isShown: true, content: ["drawing": content + "+"])
        }
        return .text("done")
    }
}
