import XCTest
@testable import AppAgent

final class CoreConcurrencyAuditTests: XCTestCase {
    func testContextInjectionPreservesMessageIdentityAndHostMetadata() async throws {
        let session = AISession(id: "context-metadata")
        let original = AIAgentMessage(
            role: .user, content: [.text("host question")], turnID: 1,
            messageType: .hostEvent, source: .app, displayPolicy: .hidden,
            trigger: "host-event", eventId: "event-1", causedByToolCallId: "call-1")
        let prepared = await session.executor.prepareMessagesForProvider(
            [original], session: session, turnID: 1, isFirstIteration: true)
        let wrapped = try XCTUnwrap(prepared.first)
        XCTAssertTrue(wrapped.text.contains("host question"))
        XCTAssertEqual(wrapped.text, original.text, "Context must not rewrite factual events or user requests")
        XCTAssertEqual(wrapped.id, original.id)
        XCTAssertEqual(wrapped.createdAt, original.createdAt)
        XCTAssertEqual(wrapped.turnID, original.turnID)
        XCTAssertEqual(wrapped.messageType, original.messageType)
        XCTAssertEqual(wrapped.source, original.source)
        XCTAssertEqual(wrapped.displayPolicy, original.displayPolicy)
        XCTAssertEqual(wrapped.trigger, original.trigger)
        XCTAssertEqual(wrapped.eventId, original.eventId)
        XCTAssertEqual(wrapped.causedByToolCallId, original.causedByToolCallId)
    }

    @MainActor
    func testExpiredBackgroundGrantPausesUntilForegroundAndIgnoresOldExpiry() async {
        let wake = Notification.Name(UUID().uuidString)
        let background = Locked(wrappedValue: true)
        let expire = Locked<(@Sendable () -> Void)?>(wrappedValue: nil)
        let ends = Locked(wrappedValue: 0)
        BackgroundActivity.installExpiring { _, unavailable in
            expire.wrappedValue = unavailable
            return { ends.mutate { $0 += 1 } }
        }
        defer { BackgroundActivity.install(nil) }
        let pauses = Locked(wrappedValue: 0)
        let run = BackgroundActivity.Run { pauses.mutate { $0 += 1 } }
        defer { run.release() }
        await run.waitIfNeeded(while: { background.wrappedValue }, wakeOn: wake)
        XCTAssertTrue(run.hasGrant)
        let first = expire.wrappedValue
        first?()
        let pending = Task {
            await run.waitIfNeeded(while: { background.wrappedValue }, wakeOn: wake)
        }
        for _ in 0..<100 where pauses.wrappedValue == 0 { await Task.yield() }
        XCTAssertEqual(ends.wrappedValue, 1)
        XCTAssertFalse(run.hasGrant)
        background.wrappedValue = false
        NotificationCenter.default.post(name: wake, object: nil)
        await pending.value
        first?()
        XCTAssertTrue(run.hasGrant)
        background.wrappedValue = true
        expire.wrappedValue?()
        let cancelled = Task {
            await run.waitIfNeeded(while: { background.wrappedValue }, wakeOn: wake)
        }
        for _ in 0..<100 where pauses.wrappedValue == 1 { await Task.yield() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(pauses.wrappedValue, 2)
        XCTAssertEqual(ends.wrappedValue, 2)
        XCTAssertFalse(run.hasGrant)
    }

    func testSupersededBeforePreparationReportsCancellation() async {
        let firstEntered = expectation(description: "First run has not prepared")
        let firstGate = DispatchSemaphore(value: 0)
        let begins = Locked(wrappedValue: 0)
        BackgroundActivity.install { _ in
            let count = begins.mutate { $0 += 1; return $0 }
            if count == 1 {
                firstEntered.fulfill()
                firstGate.wait()
            }
            return {}
        }
        defer { BackgroundActivity.install(nil) }
        let agent = AIAgent(
            id: "early-cancel", profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
        let session = await agent.sessionManager.createSession(provider: AuditReplyProvider(), modelId: "audit")
        let first = session.sendMessage("superseded before preparation")
        await fulfillment(of: [firstEntered], timeout: 2)
        let replacement = session.sendMessage("replacement")
        firstGate.signal()
        var cancellations = 0
        for await event in first {
            if case .error(let error) = event, case .cancelled = error as? AIAgentError {
                cancellations += 1
            }
        }
        XCTAssertEqual(cancellations, 1, "Expected cancellation must not become runEndedWithoutResult")
        for await _ in replacement {}
    }

    func testConcurrentUserMessageAppendsDoNotLoseHistory() {
        let session = AISession(id: "concurrent-history", title: "Fixed")
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            session.addUserMessage("question-\(index)")
        }
        XCTAssertEqual(session.messages.count, 200)
        XCTAssertEqual(Set(session.messages.compactMap(\.turnID)).count, 200)
        XCTAssertEqual(session.currentTurnID, 200)
    }

    func testRepeatedReadEvidenceResetsAfterChangeOrMutation() {
        var detector = ToolLoopDetector()
        for count in 1...5 {
            XCTAssertEqual(detector.repeatedRead(name: "read", text: "same"), count == 3)
        }
        XCTAssertFalse(detector.repeatedRead(name: "read", text: "new"))
        XCTAssertFalse(detector.repeatedRead(name: "read", text: "new"))
        XCTAssertFalse(detector.repeatedRead(name: "write", text: nil))
        XCTAssertFalse(detector.repeatedRead(name: "read", text: "new"))
    }

    func testLoopDetectionTreatsNestedObjectKeyOrderAsEqual() {
        var detector = ToolLoopDetector()
        let fields = (0..<20).map { ("key-\($0)", JSONValue.number(Double($0))) }
        var criticalCount = 0
        for iteration in 0..<12 {
            let nested = Dictionary(uniqueKeysWithValues: iteration.isMultiple(of: 2) ? fields : fields.reversed())
            let result = detector.record(name: "repeat", arguments: ["nested": .object(nested)])
            if case .critical = result { criticalCount += 1 }
        }
        XCTAssertEqual(criticalCount, 8, "Equivalent nested objects must count as consecutive repeats")
    }

    func testPingPongDetectionRequiresConsistentAlternation() {
        var detector = ToolLoopDetector(config: .init(repeatThreshold: 100, criticalThreshold: 100))
        for name in ["a", "b", "b", "a", "a", "b", "b", "a"] {
            guard case .ok = detector.record(name: name, arguments: [:]) else {
                return XCTFail("Adjacent reversed pairs are not an A-B-A-B loop")
            }
        }
    }

    func testSimultaneousSessionStartsRespectTopLevelLimit() async {
        let gate = ReadySignal()
        let agent = AIAgent(
            id: "run-limit", profile: .init(autoPersist: false, registerBuiltInTools: false),
            context: AIAgentContext(
                promptBuilders: [PromptBuilder("hold-run") { _ in
                    await gate.wait()
                    return nil
                }]),
            toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
        let provider = AuditReplyProvider()
        var sessions: [AISession] = []
        for _ in 0..<48 {
            sessions.append(await agent.sessionManager.createSession(title: "Concurrent", provider: provider, modelId: "audit"))
        }
        let candidates = sessions
        let streams = Locked(wrappedValue: [AsyncStream<AIAgentEvent>]())
        DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
            let stream = candidates[index].sendMessage("start")
            streams.mutate { $0.append(stream) }
        }
        XCTAssertEqual(agent.sessionManager.runningSessionCount, agent.sessionManager.governor.limit,
                       "Admission must reserve the run synchronously with its limit check")
        await gate.signal()
        for stream in streams.wrappedValue {
            for await _ in stream {}
        }
    }

#if canImport(UIKit)
    @MainActor
    func testSwitchingSessionsRestoresStopButtonAndKeepsBackgroundRunAlive() async throws {
        let aGate = ReadySignal()
        let aFinish = ReadySignal()
        let backgroundWrite = expectation(description: "A updated its workspace while B was visible")
        let bGate = ReadySignal()
        let aEntered = expectation(description: "A is preparing")
        let bEntered = expectation(description: "B is preparing")
        let agent = makeIsolatedAgent(
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            context: AIAgentContext(promptBuilders: [PromptBuilder("hold") { session in
                if session.title == "A" {
                    aEntered.fulfill()
                    await aGate.wait()
                    try? session.updateSlotState(["owner": "A"], slot: "map")
                    backgroundWrite.fulfill()
                    await aFinish.wait()
                } else {
                    bEntered.fulfill()
                    await bGate.wait()
                }
                return nil
            }])
        )
        let a = await agent.sessionManager.createSession(title: "A", provider: AuditReplyProvider(), modelId: "audit")
        let b = await agent.sessionManager.createSession(title: "B", provider: AuditReplyProvider(), modelId: "audit")
        let panel = AppAgentViewController()
        panel.agent = agent
        panel.switchSession(to: a.id)
        panel.loadViewIfNeeded()
        panel.sendMessage(text: "A")
        await fulfillment(of: [aEntered], timeout: 3)
        panel.switchSession(to: b.id)
        panel.sendMessage(text: "B")
        await fulfillment(of: [bEntered], timeout: 3)
        panel.switchSession(to: a.id)
        XCTAssertEqual(panel.inputBar.trailingAction, .stop)
        panel.switchSession(to: b.id)
        panel.stopCurrentRun()
        XCTAssertTrue(a.isRunning)
        XCTAssertFalse(b.isRunning)
        await bGate.signal()
        await aGate.signal()
        await fulfillment(of: [backgroundWrite], timeout: 3)
        XCTAssertTrue(panel.currentSession === b)
        XCTAssertNil(b.slotState(slot: "map")["owner"])
        panel.switchSession(to: a.id)
        XCTAssertEqual(panel.inputBar.trailingAction, .stop)
        await aFinish.signal()
        for _ in 0..<300 {
            if !a.isRunning, b.turnRecord(turnID: 1)?.isFinished == true, panel.inputBar.trailingAction == .plus {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(a.turnRecord(turnID: 1)?.outcome, .answered)
        XCTAssertEqual(b.turnRecord(turnID: 1)?.outcome, .cancelled)
        XCTAssertNil(b.slotState(slot: "map")["owner"])
        XCTAssertEqual(panel.inputBar.trailingAction, .plus)
        panel.switchSession(to: b.id)
        panel.switchSession(to: a.id)
        XCTAssertEqual(a.slotState(slot: "map")["owner"], "A")
        XCTAssertEqual(panel.inputBar.trailingAction, .plus)
        XCTAssertEqual(panel.chatMessages.last?.text, "complete")
    }
#endif

    func testCancellingSupersededOutputStreamDoesNotClearReplacementUI() async {
        let firstEntered = expectation(description: "First run is preparing")
        let secondEntered = expectation(description: "Replacement is preparing")
        let firstGate = ReadySignal()
        let secondGate = ReadySignal()
        let provider = AuditReplyProvider()
        let agent = AIAgent(
            id: "stale-stream", profile: .init(autoPersist: false, registerBuiltInTools: false),
            context: AIAgentContext(
                promptBuilders: [PromptBuilder("gate") { session in
                    if session.currentTurnID == 1 {
                        firstEntered.fulfill()
                        await firstGate.wait()
                    } else {
                        secondEntered.fulfill()
                        await secondGate.wait()
                    }
                    return nil
                }]),
            toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
        let session = await agent.sessionManager.createSession(provider: provider, modelId: "audit")
        let firstStream = session.sendMessage("first")
        let firstDrain = Task { for await _ in firstStream {} }
        await fulfillment(of: [firstEntered], timeout: 2)
        let secondStream = session.sendMessage("second")
        let secondDrain = Task { for await _ in secondStream {} }
        await fulfillment(of: [secondEntered], timeout: 2)

        firstDrain.cancel()
        await firstDrain.value
        XCTAssertTrue(session.isRunning)
        XCTAssertTrue(session.uiState.isStreaming, "A stale stream must not clear the active run's UI")
        XCTAssertNil(session.turnRecord(turnID: 2)?.outcome)

        await firstGate.signal()
        await secondGate.signal()
        await secondDrain.value
    }

    func testCompressionPreservesCompleteSessionHistoryOnSuccessAndFailure() async {
        for failAfterTool in [false, true] {
            let provider = AuditReplyProvider(failAfterTool: failAfterTool, usesTool: true)
            let agent = AIAgent(
                id: "compression", profile: .init(autoPersist: false, registerBuiltInTools: false),
                toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
            let session = await agent.sessionManager.createSession(provider: provider, modelId: "audit")
            var original: [AIAgentMessage] = []
            for turn in 1...8 {
                original.append(.user("question-\(turn) " + String(repeating: "x", count: 400), turnID: turn))
                original.append(.init(role: .assistant, content: [.text("answer-\(turn)")], turnID: turn))
            }
            session.updateMessages(original)
            var terminalCount = 0
            for await event in session.sendMessage("latest question") {
                switch event {
                case .completed, .error: terminalCount += 1
                default: break
                }
            }
            XCTAssertEqual(terminalCount, 1)
            XCTAssertEqual(Array(session.messages.prefix(original.count)).map(\.id), original.map(\.id),
                           "Compression must only change the provider's view, including on a failed turn")
            XCTAssertEqual(provider.requests.count, 2)
            XCTAssertTrue(provider.requests.allSatisfy { $0.count < original.count })
            XCTAssertFalse(session.messages.contains { $0.text.contains("[CONTEXT COMPACTED:") })
            XCTAssertEqual(session.turnRecord(turnID: 9)?.isFinished, true)
        }
    }
}

private final class AuditReplyProvider: ModelProvider, @unchecked Sendable {
    let name = "audit"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "audit", contextWindow: 200)]
    let requestTimeout: TimeInterval = 5
    @Locked private(set) var requests: [[AIAgentMessage]] = []
    private let failAfterTool: Bool
    private let usesTool: Bool

    init(failAfterTool: Bool = false, usesTool: Bool = false) {
        self.failAfterTool = failAfterTool
        self.usesTool = usesTool
    }

    func streamCompletion(messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
                          tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String)
        -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let iteration = $requests.mutate { $0.append(messages); return $0.count }
        return AsyncThrowingStream { continuation in
            if usesTool && iteration == 1 {
                continuation.yield(.toolCall(.init(id: "call-audit", name: "missing-tool", arguments: [:])))
                continuation.yield(.done(stopReason: .toolUse))
            } else if failAfterTool {
                continuation.yield(.done(stopReason: .unknown))
            } else {
                continuation.yield(.textDelta("complete"))
                continuation.yield(.done(stopReason: .endTurn))
            }
            continuation.finish()
        }
    }
}
