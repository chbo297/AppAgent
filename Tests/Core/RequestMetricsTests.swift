import XCTest
@testable import AppAgent

final class RequestMetricsTests: XCTestCase {
    func testProgressBelongsOnlyToCurrentRequestAndAdvancesOncePerPhase() throws {
        let ui = SessionUIState()
        let run = UUID()
        ui.beginRunActivity(runID: run)
        ui.openRunActivity(runID: run, turnID: 1, startedAt: Date())
        ui.beginRequest(.init(id: "a", retry: 0), runID: run, turnID: 1)
        let phases = Locked(wrappedValue: [StreamIdleGuard.Activity.Phase]())
        let activity = StreamIdleGuard.Activity { phase in
            phases.mutate {
                $0.append(phase)
            }
            ui.advanceRequest(phase, requestID: "a")
        }
        activity.uploaded(total: 0, expected: 10)
        activity.uploaded(total: 1, expected: 10)
        activity.uploaded(total: 5, expected: 10)
        activity.uploaded(total: 10, expected: 10)
        activity.uploaded(total: 10, expected: 10)
        XCTAssertNotNil(activity.state.wrappedValue.metrics.uploadFinished)
        activity.receivedArguments("")
        activity.receivedArguments("first")
        activity.receivedArguments("next")
        XCTAssertEqual(phases.wrappedValue, [.uploading, .sent, .arguments])
        ui.advanceRequest(.receiving, requestID: "a")
        XCTAssertEqual(ui.runActivity?.requestProgress?.phase, .arguments)
        ui.beginRequest(.init(id: "b", retry: 1), runID: run, turnID: 1)
        ui.advanceRequest(.backoff, requestID: "a")
        XCTAssertEqual(ui.runActivity?.requestProgress?.phase, .requesting)
        ui.finishRunActivity(runID: run)
        ui.advanceRequest(.arguments, requestID: "b")
        XCTAssertNil(ui.runActivity?.requestProgress)
        XCTAssertTrue(ui.runActivity?.events.isEmpty == true)
    }

    func testResponsesObservationsAreScopedToOneRequest() throws {
        let activity = StreamIdleGuard.Activity()
        var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [
            0: (id: "example", name: "read", arguments: "")
        ]
        try StreamIdleGuard.Activity.$current.withValue(activity) {
            let first = SSEEvent(event: "", data: #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{"}"#)
            let last = SSEEvent(event: "", data: #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"}"}"#)
            _ = try OpenAIResponsesMapper.parseSSEEvent(first, activeToolCalls: &calls)
            let start = try XCTUnwrap(activity.state.wrappedValue.metrics.firstArguments)
            _ = try OpenAIResponsesMapper.parseSSEEvent(last, activeToolCalls: &calls)
            XCTAssertEqual(activity.state.wrappedValue.metrics.firstArguments, start)
            let done = SSEEvent(event: "", data: #"{"type":"response.completed","response":{"usage":{"input_tokens":420,"output_tokens":91,"input_tokens_details":{"cached_tokens":110,"cache_write_tokens":80,"cache_write_tokens_details":{"ttl_12h_tokens":17}},"output_tokens_details":{"reasoning_tokens":16}}}}"#)
            _ = try OpenAIResponsesMapper.parseSSEEvent(done, activeToolCalls: &calls)
        }
        let metrics = activity.state.wrappedValue.metrics
        XCTAssertEqual(metrics.inputTokens, 420)
        XCTAssertEqual(metrics.outputTokens, 91)
        XCTAssertEqual(metrics.cachedTokens, 110)
        XCTAssertEqual(metrics.cacheWriteTokens, 80)
        XCTAssertEqual(metrics.longWriteTokens, 17)
        let summary = metrics.summary(iterationStarted: metrics.started, firstText: nil, streamEnded: nil, toolBatchMs: nil)
        XCTAssertTrue(summary.contains("cacheWriteTokens=80 cacheWrite12hTokens=17"))
        XCTAssertEqual(metrics.reasoningTokens, 16)
        XCTAssertNil(StreamIdleGuard.Activity.current)
        XCTAssertNil(StreamIdleGuard.Activity().state.wrappedValue.metrics.firstArguments)
    }

    func testMalformedOptionalDetailsDoNotBreakCompletionOrInventZeroUsage() throws {
        let activity = StreamIdleGuard.Activity()
        var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [:]
        let done = SSEEvent(event: "", data: #"{"type":"response.completed","response":{"usage":{"output_tokens":0,"input_tokens_details":"unsupported","output_tokens_details":{"reasoning_tokens":"?"}}}}"#)
        let events = try StreamIdleGuard.Activity.$current.withValue(activity) {
            try OpenAIResponsesMapper.parseSSEEvent(done, activeToolCalls: &calls)
        }
        guard case .done(.endTurn)? = events.last else {
            return XCTFail("Expected the original terminal event")
        }
        let metrics = activity.state.wrappedValue.metrics
        let summary = metrics.summary(iterationStarted: metrics.started, firstText: nil, streamEnded: metrics.started + 1, toolBatchMs: nil)
        XCTAssertEqual(summary, "iterationStartMs=\(Int(metrics.started * 1000)) prepareMs=0 providerMs=1000 outputTokens=0")
    }

    func testCacheCountersDistinguishZeroFromMissingOrMalformedDetails() throws {
        let data = Data(#"{"cached_tokens":0,"cache_write_tokens":0,"cache_write_tokens_details":{"ttl_12h_tokens":0}}"#.utf8)
        let zero = try JSONDecoder().decode(OpenAITokenDetails.self, from: data)
        XCTAssertEqual(zero.cached, 0)
        XCTAssertEqual(zero.cacheWrite, 0)
        XCTAssertEqual(zero.longWrite, 0)
        let malformed = Data(#"{"cached_tokens":5,"cache_write_tokens":"unknown","cache_write_tokens_details":[]}"#.utf8)
        let partial = try JSONDecoder().decode(OpenAITokenDetails.self, from: malformed)
        XCTAssertEqual(partial.cached, 5)
        XCTAssertNil(partial.cacheWrite)
        XCTAssertNil(partial.longWrite)
    }

    func testChatCompletionUsageAndTimeOrigin() throws {
        let activity = StreamIdleGuard.Activity()
        var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [:]
        let event = SSEEvent(event: "", data: #"{"choices":[],"usage":{"prompt_tokens":80,"completion_tokens":21,"prompt_tokens_details":{"cached_tokens":0},"completion_tokens_details":{"reasoning_tokens":7}}}"#)
        _ = try StreamIdleGuard.Activity.$current.withValue(activity) {
            try OpenAIChatCompletionsMapper.parseSSEEvent(event, activeToolCalls: &calls)
        }
        var metrics = activity.state.wrappedValue.metrics
        metrics.networkStarted = metrics.started + 0.5
        metrics.headersReceived = metrics.started + 1.5
        let summary = metrics.summary(iterationStarted: metrics.started - 1, firstText: metrics.started + 2,
                                      streamEnded: metrics.started + 3, toolBatchMs: 20)
        XCTAssertEqual(summary, "iterationStartMs=\(Int((metrics.started - 1) * 1000)) prepareMs=1000 headersMs=1000 "
                       + "firstTextMs=2000 providerMs=3000 toolBatchMs=20 inputTokens=80 outputTokens=21 cachedTokens=0 reasoningTokens=7")
    }

    func testResponseProgressDistinguishesHeartbeatFromDataWithoutExtendingDeadline() async throws {
        for hasData in [false, true] {
            let activity = StreamIdleGuard.Activity()
            activity.state.mutate {
                $0.networkStarted = true
                $0.metrics.networkStarted = $0.metrics.started
            }
            let trace = ProviderWireTrace(requestID: "timing", apiProtocol: .openaiResponses, secrets: [])
            var decoder = ProviderSSEStreamDecoder(apiProtocol: .openaiResponses, trace: trace)
            let created = #"{"type":"response.created"}"#
            let body = ": heartbeat\n\n" + (hasData ? "data: \(created)\n\n" : "")
            let bytes = AsyncStream<UInt8> { continuation in
                for byte in body.utf8 {
                    continuation.yield(byte)
                }
                continuation.finish()
            }
            do {
                try await StreamIdleGuard.Activity.$current.withValue(activity) {
                    try await decoder.consume(bytes) { _ in
                        XCTFail("No content expected")
                    }
                }
                XCTFail("Missing terminal event")
            } catch {
                XCTAssertEqual(ErrorClassifier.classify(error).reason, .transport)
            }
            let snapshot = activity.state.wrappedValue
            let summary = snapshot.metrics.summary(iterationStarted: snapshot.metrics.started, firstText: nil,
                                                   streamEnded: nil, toolBatchMs: nil)
            XCTAssertTrue(summary.contains("firstBodyByteMs="))
            XCTAssertEqual(summary.contains("firstSSEMs="), hasData)
            XCTAssertNil(snapshot.firstContentAt)
            XCTAssertNil(snapshot.lastEventAt)
            XCTAssertEqual(snapshot.deadlineInterval(idleLimit: 25), 45)
        }
    }

    func testToolHistoryUsesStableObjectOrderAndPreservesArrays() {
        let arguments: [String: JSONValue] = ["z": .object(["b": .bool(true), "a": .null]), "a": .array([.number(3), .number(1)])]
        XCTAssertEqual(ToolSchemaMapper.argumentsJSONString(arguments), #"{"a":[3,1],"z":{"a":null,"b":true}}"#)
    }
}
