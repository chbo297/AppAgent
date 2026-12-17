import XCTest
@testable import AppAgent

final class AppAgentFailureDemoTests: XCTestCase {
    func testScriptRunsAllScenariosInOrderThroughRealExecutor() async throws {
        let demo = await AppAgentFailureDemo.make(stepDelay: 0)
        XCTAssertFalse(demo.agent.toolCentral === ToolCentral.default)
        XCTAssertFalse(demo.agent.providerCentral === ModelProviderCentral.default)
        XCTAssertFalse(demo.agent.profile.autoPersist)
        XCTAssertFalse(demo.agent.profile.registerBuiltInTools)
        XCTAssertNil(demo.agent.modelPolicy)
        XCTAssertEqual(Set(demo.session.installedTools.keys), ["demo_operation", "demo_tool_a", "demo_tool_b"])
        let stages: [AIAgentRunStage] = [
            .preparing, .requesting, .requesting, .tooling,
            .streaming, .requesting, .streaming, .finished, .finished, .tooling
        ]
        let attempts = RetryPolicy().maxRetries + 1
        let requests = [0, 1, attempts, 5, 1, attempts + 1, 1, 2, 2, 1]
        let scenarios = AppAgentFailureDemo.Scenario.allCases
        XCTAssertEqual(scenarios.count, stages.count)
        XCTAssertEqual(scenarios.count, requests.count)
        for (index, scenario) in scenarios.enumerated() {
            let turnID = index + 1
            await demo.prepare(scenario)
            var terminalCount = 0
            var outputDeltas = 0
            var declaredCalls: [AIAgentMessage.ToolCall] = []
            var completedIDs: [String] = []
            var sawCancellation = false
            for await event in demo.session.sendMessage(scenario.message) {
                switch event {
                case .completed: terminalCount += 1
                case .error(let error):
                    terminalCount += 1
                    if case .cancelled = error as? AIAgentError {
                        sawCancellation = true
                    }
                case .streamingContent: outputDeltas += 1
                case .toolCallStarted(let call): declaredCalls.append(call)
                case .toolCallCompleted(let id, _): completedIDs.append(id)
                default: break
                }
            }
            XCTAssertEqual(terminalCount, 1, scenario.rawValue)
            XCTAssertFalse(demo.session.isRunning)
            let record = try XCTUnwrap(demo.session.turnRecord(turnID: turnID))
            XCTAssertTrue(record.isFinished, scenario.rawValue)
            XCTAssertEqual(record.stage, stages[index], scenario.rawValue)
            XCTAssertEqual(demo.provider.requestCount, requests[index], scenario.rawValue)
            switch scenario {
            case .recoveredTool, .reversedToolResults:
                XCTAssertEqual(record.outcome, .answered)
            case .partialToolCancellation:
                XCTAssertTrue(sawCancellation)
                XCTAssertEqual(record.outcome, .cancelled)
            default:
                guard case .failed(let stage, let message) = record.outcome else {
                    XCTFail("场景未失败：\(scenario)"); continue
                }
                XCTAssertEqual(stage, stages[index])
                XCTAssertFalse(message.isEmpty)
            }
            if scenario == .reversedToolResults || scenario == .partialToolCancellation {
                XCTAssertEqual(declaredCalls.map(\.name), ["demo_tool_a", "demo_tool_b"])
                let first = try XCTUnwrap(declaredCalls.first?.id)
                let second = try XCTUnwrap(declaredCalls.dropFirst().first?.id)
                let cancelled = scenario == .partialToolCancellation
                let expectedReturns = cancelled ? [second] : [second, first]
                XCTAssertEqual(completedIDs, expectedReturns, "实时回执按返回顺序到达")
                let activity = try XCTUnwrap(demo.session.uiState.runActivities[turnID])
                let activityReturns = activity.events.compactMap { event -> String? in
                    if case .toolCompleted(let id, _) = event.value {
                        return id
                    }
                    return nil
                }
                XCTAssertEqual(activityReturns, expectedReturns)
                let turnMessages = demo.session.messages.filter {
                    $0.turnID == turnID
                }
                let storedResults = turnMessages.flatMap(\.content).compactMap { content -> AIAgentMessage.ToolCallResult? in
                    if case .toolResult(let result) = content {
                        return result
                    }
                    return nil
                }
                if cancelled {
                    XCTAssertTrue(storedResults.isEmpty, "取消时不提交未齐的结果")
                    XCTAssertTrue(turnMessages.flatMap(\.toolCalls).isEmpty, "取消时不留下没有配对结果的调用")
                } else {
                    XCTAssertEqual(storedResults.map(\.toolCallId), [first, second], "历史按原调用顺序保存")
                    XCTAssertEqual(storedResults.map(\.content), ["A", "B"])
                    XCTAssertEqual(turnMessages.last?.text, "模型收到的工具结果顺序为 A、B。")
                }
            }
            if scenario == .streamInterrupted {
                XCTAssertGreaterThan(outputDeltas, 0)
                let partial = demo.session.messages.filter {
                    $0.turnID == index + 1 && $0.role == .assistant
                }
                XCTAssertEqual(partial.count, 1)
                XCTAssertTrue(partial.first?.text.contains("这是一段已经收到的模型输出") == true,
                              "终局重建不能丢掉已经输出的半截正文")
                XCTAssertTrue(partial.allSatisfy { $0.toolCalls.isEmpty })
            }
        }
        XCTAssertEqual(demo.session.messages.filter(\.isGenuineUserInput).map(\.text),
                       AppAgentFailureDemo.Scenario.allCases.map(\.message))
        let results = demo.session.messages.flatMap { message in
            message.content.compactMap { block -> (Int?, Bool)? in
                guard case .toolResult(let result) = block else { return nil }
                return (message.turnID, result.isError)
            }
        }
        XCTAssertGreaterThanOrEqual(results.filter { $0.0 == 4 && $0.1 }.count, 2)
        XCTAssertEqual(results.filter { $0.0 == 6 && !$0.1 }.count, 1)
        XCTAssertEqual(results.filter { $0.0 == 8 && $0.1 }.count, 1)
        let stored = try await demo.agent.sessionManager.storage.loadAll()
        XCTAssertTrue(stored.isEmpty, "演示不保存会话")
    }

    func testCancellationDuringMockStreamEndsTheTurn() async throws {
        let demo = await AppAgentFailureDemo.make(stepDelay: 10_000_000_000)
        await demo.prepare(.firstRequest)
        let started = expectation(description: "executor started")
        let consumer = Task {
            for await event in demo.session.sendMessage("取消演示") {
                if case .started = event { started.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        demo.session.cancel()
        await consumer.value
        XCTAssertEqual(demo.session.turnRecord(turnID: 1)?.outcome, .cancelled)
        XCTAssertFalse(demo.session.isRunning)
    }
}
