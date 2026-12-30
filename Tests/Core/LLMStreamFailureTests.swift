import XCTest
@testable import AppAgent

final class LLMStreamFailureTests: XCTestCase {
    func testHTTPErrorBodyPreservesNewlinesAndBoundsLongLines() async throws {
        let limit = 64 * 1024
        for text in ["第一行\n第二行", String(repeating: "a", count: limit), String(repeating: "错误", count: limit / 4)] {
            let stream = AsyncStream<UInt8> { continuation in
                for byte in text.utf8 {
                    continuation.yield(byte)
                }
                continuation.finish()
            }
            let body = try await AnthropicProvider.errorBody(stream)
            if text.utf8.count <= limit {
                XCTAssertEqual(body, text)
            } else {
                XCTAssertTrue(body.hasSuffix("\n[truncated]"))
                XCTAssertLessThan(body.utf8.count, limit + 20)
            }
        }
    }

    func testDuplicateToolCallIDsRejectTheBatchBeforeExecution() async throws {
        let tool = ToolCallIDProbe()
        func call(_ id: String, _ value: String) -> ProviderStreamEvent {
            .toolCall(.init(id: id, name: tool.name, arguments: ["value": .string(value)]))
        }
        let provider = ScriptedProvider(steps: [
            .events([call("shared", "first"), call("shared", "second"), .done(stopReason: .toolUse)]),
            .events([call("shared", "retry A"), call("other", "retry B"), .done(stopReason: .toolUse)]),
            .events([.textDelta("完成"), .done(stopReason: .endTurn)])
        ])
        let central = ModelProviderCentral()
        await central.register(name: "p", provider: provider)
        let agent = makeAgent(central: central, policy: .init(primary: "p/m"))
        await agent.toolCentral.register(tool)
        let session = await agent.createSession()
        let executor = LLMExecutor(
            session: session,
            retryPolicy: RetryPolicy(maxRetries: 1, baseDelay: 0, jitterFactor: 0)
        )
        var completions = 0
        var errors = 0
        for await event in executor.run("测试") {
            switch event {
            case .completed: completions += 1
            case .error: errors += 1
            default: break
            }
        }
        XCTAssertEqual(tool.executedValues.sorted(), ["retry A", "retry B"])
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(errors, 0)
        XCTAssertEqual(provider.requests.count, 3)
        let retryRequest = try XCTUnwrap(provider.requests.dropFirst().first)
        XCTAssertTrue(retryRequest.flatMap(\.toolCalls).isEmpty)
        let storedCalls = session.messages.flatMap(\.toolCalls)
        XCTAssertEqual(storedCalls.map(\.id), ["shared", "other"])
        let results = session.messages.flatMap(\.content).compactMap { content -> AIAgentMessage.ToolCallResult? in
            guard case .toolResult(let result) = content else {
                return nil
            }
            return result
        }
        XCTAssertEqual(results.map(\.toolCallId), ["shared", "other"])
        XCTAssertEqual(results.map(\.content), ["retry A", "retry B"])
    }

    func testLoopTerminationKeepsEveryToolCallAnsweredForLaterRequests() async throws {
        let tool = ToolCallIDProbe()
        let repeated: [ScriptedProvider.Step] = (1...5).map { index in
            .events([
                .toolCall(.init(id: "loop-\(index)", name: tool.name, arguments: ["value": .string("same")])),
                .done(stopReason: .toolUse)
            ])
        }
        let provider = ScriptedProvider(steps: repeated + [.events([.textDelta("完成"), .done(stopReason: .endTurn)])])
        let central = ModelProviderCentral()
        await central.register(name: "p", provider: provider)
        let agent = makeAgent(central: central, policy: .init(primary: "p/m"))
        await agent.toolCentral.register(tool)
        let session = await agent.createSession()
        let executor = LLMExecutor(
            session: session,
            retryPolicy: RetryPolicy(maxRetries: 0, baseDelay: 0, jitterFactor: 0)
        )
        var loopErrors = 0
        for await event in executor.run("测试") {
            if case .error(let error) = event, case .toolLoopDetected = error as? AIAgentError {
                loopErrors += 1
            }
        }
        XCTAssertEqual(loopErrors, 1)
        XCTAssertEqual(provider.requests.count, 5)
        assertEveryToolCallAnswered(session.messages)

        var completions = 0
        for await event in executor.run("继续") {
            if case .completed = event {
                completions += 1
            }
        }
        XCTAssertEqual(completions, 1)
        let followUp = try XCTUnwrap(provider.requests.last)
        XCTAssertTrue(followUp.flatMap(\.toolCalls).contains { call in
            call.id == "loop-5"
        })
        assertEveryToolCallAnswered(followUp)
    }

    private func assertEveryToolCallAnswered(
        _ messages: [AIAgentMessage], file: StaticString = #filePath, line: UInt = #line
    ) {
        for (index, message) in messages.enumerated() where !message.toolCalls.isEmpty {
            let next = messages.indices.contains(index + 1) ? messages[index + 1] : nil
            let answered = Set(next?.content.compactMap { part -> String? in
                guard case .toolResult(let result) = part else {
                    return nil
                }
                return result.toolCallId
            } ?? [])
            XCTAssertEqual(Set(message.toolCalls.map(\.id)), answered, file: file, line: line)
        }
    }

    func testCoreActivitySurvivesUnobservedRunAndRejectsLateUpdates() async throws {
        let provider = ScriptedProvider(steps: [
            .events([
                .reasoningDelta("先分析"),
                .toolCall(.init(id: "missing", name: "missing_tool", arguments: [:])),
                .done(stopReason: .toolUse)
            ]),
            .events([.reasoningDelta("继续分析"), .textDelta("答案"), .done(stopReason: .endTurn)])
        ])
        let central = ModelProviderCentral()
        await central.register(name: "p", provider: provider)
        let agent = makeAgent(central: central, policy: .init(primary: "p/m"))
        let session = await agent.createSession()
        XCTAssertNil(session.uiState.onChange)
        for await _ in session.sendMessage("测试") {
            // 没有 UI 消费逻辑：Core 必须自行累积 reasoning 和工具失败。
        }
        let activity = try XCTUnwrap(session.uiState.runActivity)
        XCTAssertEqual(activity.turnID, 1)
        XCTAssertEqual(activity.startedAt, session.turnRecord(turnID: 1)?.startedAt)
        XCTAssertEqual(activity.events.count, 4)
        guard case .reasoning("先分析") = activity.events[0].value,
              case .toolStarted(let call) = activity.events[1].value,
              case .toolFailed("missing", "missing_tool", _) = activity.events[2].value,
              case .reasoning("继续分析") = activity.events[3].value else {
            return XCTFail("Reasoning/tool order must survive without VC")
        }
        XCTAssertEqual(call.id, "missing")
        let sameID = AISession(id: session.id)
        XCTAssertNil(sameID.uiState.runActivity, "Temporary contents belong to the Session instance")
        session.uiState.appendRunActivity(.reasoning("late"), runID: activity.runID, turnID: 1)
        XCTAssertEqual(session.uiState.runActivity?.events.count, 4, "Terminal run rejects late updates")

        let nextID = UUID()
        session.uiState.beginRunActivity(runID: nextID)
        session.uiState.openRunActivity(runID: nextID, turnID: 2, startedAt: Date())
        session.uiState.appendRunActivity(.reasoning("new"), runID: nextID, turnID: 2)
        session.uiState.openRunActivity(runID: activity.runID, turnID: 1, startedAt: activity.startedAt)
        session.uiState.appendRunActivity(.reasoning("old run"), runID: activity.runID, turnID: 2)
        session.uiState.appendRunActivity(.reasoning("old turn"), runID: nextID, turnID: 1)
        session.uiState.finishRunActivity(runID: activity.runID)
        XCTAssertEqual(session.uiState.runActivity?.runID, nextID)
        XCTAssertEqual(session.uiState.runActivity?.events.count, 1)
        XCTAssertEqual(session.uiState.runActivities[1]?.events.count, 4, "New run must retain the old Session-owned contents")

        // 重建磁盘数据不会重复恢复一份 reasoning 历史。
        let storage = InMemorySessionStorage()
        try await storage.save(session: session.toSnapshot())
        let restored = AIAgent(id: agent.id, profile: .init(registerBuiltInTools: false), sessionStorage: storage)
        try await restored.restoreAll()
        XCTAssertNil(restored.session(id: session.id)?.uiState.runActivity)
        session.clearHistory()
        XCTAssertTrue(session.uiState.runActivities.isEmpty)
    }

    func testProtocolFailuresAreNotLoggedAsSuccessAndCarryRequestID() async throws {
        let previousEnabled = AppAgentDebugLog.shared.isEnabled
        AppAgentDebugLog.shared.isEnabled = true
        defer {
            AppAgentDebugLog.shared.isEnabled = previousEnabled
        }
        let reasons: [ProviderStreamEvent.StopReason?] = [.endTurn, .unknown, nil]
        for reason in reasons {
            let provider = PartialFailureProvider(failures: 0, finishReason: reason)
            let central = ModelProviderCentral()
            await central.register(name: "p", provider: provider)
            let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m"))
            let session = await agent.createSession(title: "协议日志回归")
            let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
            for await _ in executor.run("测试") {
                // 通过真实执行器生成请求与终态摘要。
            }
            let records = AppAgentDebugLog.shared.snapshot().filter {
                $0.sessionId == session.id
            }
            XCTAssertEqual(records.map(\.kind), [.request, reason == .endTurn ? .success : .failure])
            let requestID = try XCTUnwrap(records.first?.requestId)
            XCTAssertEqual(records.last?.requestId, requestID)
            XCTAssertEqual(provider.requestIDs, [requestID])
            if reason != .endTurn {
                XCTAssertEqual(records.last?.reason, "stream_protocol")
            }
        }
    }

    func testRawResponseSurvivesLongFrameUnknownFormatAndEOFFlush() throws {
        let oldEnabled = Logger.isEnabled
        let oldLevel = Logger.minimumLevel
        let oldHandler = Logger.handler
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wire-log-test-\(UUID().uuidString)", isDirectory: true)
        let runLog = AppAgentRunLog(directory: dir)
        let oldPayloads = Logger.logsProviderPayloads
        Logger.isEnabled = true
        Logger.minimumLevel = .debug
        Logger.logsProviderPayloads = true
        Logger.handler = { _, message in
            runLog.append(message)
        }
        defer {
            Logger.logsProviderPayloads = oldPayloads
            Logger.handler = oldHandler
            Logger.minimumLevel = oldLevel
            Logger.isEnabled = oldEnabled
            runLog.flush()
            try? FileManager.default.removeItem(at: dir)
        }
        let prefix = String(repeating: "附近🍜", count: 1200)
        let payload = #"{"type":"response.failed","response":{"id":"resp-test","error":{"message":""#
            + prefix + #"尾部错误详情","code":"server_error"}}}"#
        let trace = ProviderWireTrace(requestID: "wire-test", apiProtocol: .openaiResponses, secrets: [])
        var decoder = ProviderSSEStreamDecoder(apiProtocol: .openaiResponses, trace: trace)
        XCTAssertTrue(try decoder.processLine("unexpected gateway text").isEmpty)
        XCTAssertTrue(try decoder.processLine("event: response.failed").isEmpty)
        XCTAssertTrue(try decoder.processLine("data: \(payload)").isEmpty)
        XCTAssertThrowsError(try decoder.finish { _ in XCTFail("Unexpected tail event") }) { error in
            guard case ModelError.upstreamError(_, let code, let message) = error else {
                return XCTFail("EOF 必须传播缓存的原始上游错误")
            }
            XCTAssertEqual(code, "server_error")
            XCTAssertEqual(message, prefix + "尾部错误详情")
        }
        let log = runLog.exportText()
        XCTAssertTrue(log.contains("unexpected gateway text"))
        XCTAssertTrue(log.contains("phase=sse_flush"))
        let pieces = try log.components(separatedBy: "\n").filter {
            $0.contains("phase=response_line seq=3 ")
        }.map { line -> String in
            let range = try XCTUnwrap(line.range(of: " payload="))
            return try JSONDecoder().decode(String.self, from: Data(line[range.upperBound...].utf8))
        }
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertEqual(pieces.joined(), "data: \(payload)")
    }

    /// 默认不逐行记录响应和请求体（真机上会拖慢对话），错误与结束路径照常记录。
    func testPayloadPhasesAreSkippedUnlessPayloadLoggingIsOn() throws {
        let oldEnabled = Logger.isEnabled
        let oldLevel = Logger.minimumLevel
        let oldHandler = Logger.handler
        let oldPayloads = Logger.logsProviderPayloads
        let lines = Locked<[String]>(wrappedValue: [])
        Logger.isEnabled = true
        Logger.minimumLevel = .debug
        Logger.logsProviderPayloads = false
        Logger.handler = { _, message in
            lines.mutate {
                $0.append(message)
            }
        }
        defer {
            Logger.logsProviderPayloads = oldPayloads
            Logger.handler = oldHandler
            Logger.minimumLevel = oldLevel
            Logger.isEnabled = oldEnabled
        }
        let trace = ProviderWireTrace(requestID: "gate-test", apiProtocol: .openaiCompletions, secrets: [])
        trace.record(phase: "request", payload: "{}")
        trace.record(phase: "response_line", sequence: 1, payload: "data: {}")
        trace.record(phase: "sse", sequence: 1, payload: "event=")
        trace.record(phase: "http_error_body", sequence: 1, payload: "bad gateway")
        trace.record(phase: "eof", payload: "lines=1")
        XCTAssertEqual(lines.wrappedValue.count, 2)
        XCTAssertTrue(lines.wrappedValue.contains { line in
            line.contains("phase=http_error_body")
        })
        XCTAssertTrue(lines.wrappedValue.contains { line in
            line.contains("phase=eof")
        })
    }

    func testRetryOnlyPersistsFinalAttemptTextAndNeverUnexecutedCalls() async throws {
        for failures in [1, 2] {
            let provider = PartialFailureProvider(failures: failures)
            let central = ModelProviderCentral()
            await central.register(name: "p", provider: provider)
            let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m"))
            let session = await agent.createSession(title: "流失败回归")
            let executor = LLMExecutor(
                session: session,
                retryPolicy: RetryPolicy(maxRetries: 1, baseDelay: 0, jitterFactor: 0)
            )
            var terminals = 0
            for await event in executor.run("测试") {
                switch event {
                case .completed, .error: terminals += 1
                default: break
                }
            }
            XCTAssertEqual(terminals, 1)
            XCTAssertEqual(provider.requests.count, 2)
            XCTAssertTrue(provider.requests.allSatisfy { request in
                !request.contains { $0.role == .assistant }
            }, "失败尝试的半截正文和未执行调用不能进入重试请求")
            let replies = session.messages.filter { $0.role == .assistant }
            XCTAssertEqual(replies.map(\.text), [failures == 1 ? "完整回答" : "半截回答 2"])
            XCTAssertTrue(replies.allSatisfy { $0.toolCalls.isEmpty })
            XCTAssertEqual(replies.first?.turnID, 1)
            let observations = session.messages.filter { message in
                message.messageType == .context
            }
            XCTAssertEqual(observations.count, failures == 1 ? 1 : 0,
                           "Only a complete successful attempt may commit its context frame")
            if let observation = observations.first {
                XCTAssertTrue(provider.requests.last?.contains { message in
                    message.id == observation.id
                } ?? false)
                XCTAssertFalse(provider.requests.first?.contains { message in
                    message.id == observation.id
                } ?? false, "The failed attempt must not be recorded as model-observed context")
            }
            let record = try XCTUnwrap(session.turnRecord(turnID: 1))
            XCTAssertTrue(record.isFinished)
            if failures == 1 {
                XCTAssertEqual(record.outcome, .answered)
                let activity = try XCTUnwrap(session.uiState.runActivity)
                XCTAssertTrue(activity.events.isEmpty, "Discarded attempts must not leak reasoning/tools into final answer")
            } else {
                XCTAssertEqual(record.failedStage, .streaming)
            }
        }
    }

    func testFallbackDoesNotPersistFailedProvidersPartialText() async throws {
        let central = ModelProviderCentral()
        let primary = PartialFailureProvider(failures: 1)
        let fallback = PartialFailureProvider(name: "fallback", failures: 0)
        await central.register(name: "p", provider: primary)
        await central.register(name: "q", provider: fallback)
        let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m", fallbacks: ["q/m"]))
        let session = await agent.createSession(title: "流回退回归")
        let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
        for await _ in executor.run("测试") {}
        XCTAssertEqual(primary.requests.count, 1)
        // 候选先做一次真实可用性探测，再用同一模型重放原始请求。
        XCTAssertEqual(fallback.requests.count, 2)
        XCTAssertFalse(fallback.requests.flatMap { $0 }.contains { $0.role == .assistant })
        XCTAssertEqual(session.messages.filter { $0.role == .assistant }.map(\.text), ["完整回答"])
        XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)
    }

    /// 换模型后重建请求视图：用户原文不变，事实上下文独立重发全量。
    func testFallbackReplaysPreparedProviderViewNotRawHistory() async throws {
        let central = ModelProviderCentral()
        let primary = PartialFailureProvider(failures: 1)
        let fallback = PartialFailureProvider(name: "fallback", failures: 0)
        await central.register(name: "p", provider: primary)
        await central.register(name: "q", provider: fallback)
        let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m", fallbacks: ["q/m"]))
        let session = await agent.createSession(title: "回退视图")
        let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
        for await _ in executor.run("测试") {}

        let primaryUser = try XCTUnwrap(primary.requests.first?.last { $0.role == .user })
        let replayUser = try XCTUnwrap(fallback.requests.last?.last { $0.role == .user })
        XCTAssertEqual(primaryUser.text, "测试")
        XCTAssertEqual(replayUser.text, primaryUser.text)
        XCTAssertTrue(fallback.requests.last?.contains { message in
            message.messageType == .context && message.text.contains("context_state")
        } ?? false)
    }

    func testTextOnlyFallbackOmitsHistoricalToolImagesFromProbeAndReply() async throws {
        let central = ModelProviderCentral()
        let primary = PartialFailureProvider(failures: 1)
        let fallback = PartialFailureProvider(name: "text", failures: 0, inputModalities: ["text"])
        await central.register(name: "p", provider: primary)
        await central.register(name: "q", provider: fallback)
        let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m", fallbacks: ["q/m"]))
        let session = await agent.createSession(title: "截图回退")
        let capture = AIAgentMessage.ImageAttachment(base64: "AQID", mediaType: "image/png")
        session.updateMessages([
            .user("看一下页面", turnID: 1),
            .init(role: .assistant, content: [
                .toolUse(.init(id: "capture", name: "screenshot", arguments: [:]))
            ], turnID: 1),
            .init(role: .user, content: [
                .toolResult(.init(toolCallId: "capture", content: "截图已保存", images: [capture]))
            ], turnID: 1),
            .init(role: .assistant, content: [.text("完成")], turnID: 1)
        ])
        let upload = AIAgentMessage.Attachment.image(jpegData: Data([1, 2, 3]))
        let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
        for await _ in executor.run("接着看", attachments: [upload]) {
        }

        func toolResult(in messages: [AIAgentMessage]) -> AIAgentMessage.ToolCallResult? {
            messages.flatMap(\.content).compactMap { part -> AIAgentMessage.ToolCallResult? in
                guard case .toolResult(let result) = part, result.toolCallId == "capture" else {
                    return nil
                }
                return result
            }.first
        }

        XCTAssertEqual(try XCTUnwrap(toolResult(in: XCTUnwrap(primary.requests.first))).images, [capture])
        XCTAssertEqual(fallback.requests.count, 2)
        for request in fallback.requests {
            let result = try XCTUnwrap(toolResult(in: request))
            XCTAssertTrue(result.images.isEmpty)
            XCTAssertTrue(result.content.contains("当前模型不支持图片"))
            XCTAssertTrue(request.flatMap(\.attachments).isEmpty)
        }
        XCTAssertEqual(try XCTUnwrap(toolResult(in: session.messages)).images, [capture])
        XCTAssertEqual(session.turnRecord(turnID: 2)?.outcome, .answered)
    }

    func testSSEErrorsPreserveProtocolDetailsAndRetryOnlyKnownTransientFailures() throws {
        let cases: [(APIProtocol, String, String?, String?, FailoverReason, Bool)] = [
            (.anthropicMessages, #"{"type":"error","error":{"type":"overloaded_error","message":"原始错误"}}"#,
             "overloaded_error", nil, .overloaded, true),
            (.anthropicMessages, #"{"type":"error","error":{"type":"too_many_requests","message":"原始错误"}}"#,
             "too_many_requests", nil, .rateLimited, true),
            (.openaiCompletions, #"{"error":{"type":"rate_limit_error","code":"insufficient_quota","message":"原始错误"}}"#,
             "rate_limit_error", "insufficient_quota", .billing, false),
            (.openaiResponses, #"{"type":"response.failed","response":{"error":{"code":"server_error","message":"原始错误"}}}"#,
             "response.failed", "server_error", .serverError, true),
            (.openaiResponses, #"{"type":"error","code":"rate_limit_exceeded","message":"原始错误"}"#,
             "error", "rate_limit_exceeded", .rateLimited, true),
            (.anthropicMessages, #"{"type":"error","error":{"type":"authentication_error","message":"原始错误"}}"#,
             "authentication_error", nil, .authError, false),
            (.openaiResponses, #"{"type":"error","code":"invalid_request","message":"原始错误"}"#,
             "error", "invalid_request", .formatError, false),
            (.openaiResponses, #"{"type":"error","code":"future_error","message":"原始错误"}"#,
             "error", "future_error", .unknown, false)
        ]
        for (apiProtocol, payload, expectedType, expectedCode, reason, retryable) in cases {
            let trace = ProviderWireTrace(requestID: "error-test", apiProtocol: apiProtocol, secrets: [])
            var decoder = ProviderSSEStreamDecoder(apiProtocol: apiProtocol, trace: trace)
            _ = try decoder.processLine("data: \(payload)")
            XCTAssertThrowsError(try decoder.processLine("")) { error in
                guard case ModelError.upstreamError(let type, let code, let message) = error else {
                    return XCTFail("必须抛出结构化流错误")
                }
                XCTAssertEqual(type, expectedType)
                XCTAssertEqual(code, expectedCode)
                XCTAssertEqual(message, "原始错误")
                let classified = ErrorClassifier.classify(error)
                XCTAssertEqual(classified.reason, reason)
                XCTAssertEqual(classified.retryable, retryable)
                XCTAssertTrue(classified.shouldFallback)
            }
        }
    }

    func testResponsesFailuresUseBoundedRetryAndFallbackWithoutExecutingTools() async throws {
        let cases = [
            (code: "server_error", failures: 1, fallback: false, attempts: 2),
            (code: "server_error", failures: 2, fallback: false, attempts: 2),
            (code: "future_error", failures: 2, fallback: false, attempts: 1),
            (code: "invalid_api_key", failures: 2, fallback: false, attempts: 1),
            (code: "server_error", failures: 2, fallback: true, attempts: 2)
        ]
        for scenario in cases {
            let message = "Our servers are currently overloaded. Please try again later."
            let failure = #"data: {"type":"response.failed","response":{"error":{"code":""#
                + scenario.code + #"","message":""# + message + #""}}}"#
            // 无正文的失败也必须能在重试耗尽后回退。
            let prefix = scenario.fallback ? [] : [
                #"data: {"type":"response.output_text.delta","delta":"半截正文"}"#, "",
                #"data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"pending","name":"never_execute","arguments":"{}"}}"#, ""
            ]
            let primary = PartialFailureProvider(failures: scenario.failures, failureLines: prefix + [failure])
            let fallback = PartialFailureProvider(failures: 0)
            let central = ModelProviderCentral()
            await central.register(name: "p", provider: primary)
            await central.register(name: "q", provider: fallback)
            let agent = makeAgent(central: central, policy: ModelPolicy(
                primary: "p/m", fallbacks: scenario.fallback ? ["q/m"] : []
            ))
            let session = await agent.createSession(title: "Responses 流回归")
            let executor = LLMExecutor(
                session: session, retryPolicy: RetryPolicy(maxRetries: 1, baseDelay: 0, jitterFactor: 0)
            )
            var terminals = 0
            var failureMessage: String?
            for await event in executor.run("测试") {
                switch event {
                case .completed:
                    terminals += 1
                case .error(let error):
                    terminals += 1
                    failureMessage = error.localizedDescription
                case .toolCallStarted, .toolCallCompleted:
                    XCTFail("失败响应中的调用不得进入工具执行")
                default:
                    break
                }
            }
            XCTAssertEqual(terminals, 1)
            XCTAssertEqual(primary.requests.count, scenario.attempts)
            XCTAssertEqual(fallback.requests.count, scenario.fallback ? 2 : 0)
            XCTAssertFalse((primary.requests + fallback.requests).flatMap {
                $0
            }.contains {
                $0.role == .assistant
            })
            let replies = session.messages.filter {
                $0.role == .assistant
            }
            XCTAssertTrue(replies.allSatisfy {
                $0.toolCalls.isEmpty
            })
            if scenario.failures == 1 || scenario.fallback {
                XCTAssertNil(failureMessage)
                XCTAssertEqual(replies.map(\.text), ["完整回答"])
                XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)
            } else {
                XCTAssertTrue(try XCTUnwrap(failureMessage).contains(scenario.code))
                XCTAssertTrue(try XCTUnwrap(failureMessage).contains(message))
                XCTAssertEqual(replies.map(\.text), ["半截正文"])
                XCTAssertEqual(session.turnRecord(turnID: 1)?.failedStage, .streaming)
            }
        }
    }

    func testWireFramingPreservesMultilineDataAndRequiresTerminal() throws {
        let wire = "\u{feff}: heartbeat\r\n\r\nevent: response.output_text.delta\rdata: {\"type\":\"response.output_text.delta\",\ndata: \"delta\":\"地图\"}\r\n\r\n"
        var lines = SSELineBuffer()
        var decoder = ProviderSSEStreamDecoder(apiProtocol: .openaiResponses,
            trace: ProviderWireTrace(requestID: "fixture", apiProtocol: .openaiResponses, secrets: []))
        var output = ""
        for byte in wire.utf8 {
            if let line = lines.append(byte) {
                for case .textDelta(let text) in try decoder.processLine(line) {
                    output += text
                }
            }
        }
        XCTAssertEqual(output, "地图")
        XCTAssertThrowsError(try decoder.finish { _ in XCTFail("Unexpected tail event") }) { error in
            XCTAssertEqual(ErrorClassifier.classify(error).reason, .transport)
        }
    }

    func testWireFramingPreservesPlainTextUpstreamErrorAtEOF() throws {
        let message = "\u{0301}上游错误"
        let wire = "event:error\r\ndata:\(message)"
        let trace = ProviderWireTrace(requestID: "fixture", apiProtocol: .openaiResponses, secrets: [])
        var lines = SSELineBuffer()
        var decoder = ProviderSSEStreamDecoder(apiProtocol: .openaiResponses, trace: trace)
        for byte in wire.utf8 {
            if let line = lines.append(byte) {
                XCTAssertTrue(try decoder.processLine(line).isEmpty)
            }
        }
        XCTAssertTrue(try decoder.processLine(XCTUnwrap(lines.finish())).isEmpty)
        XCTAssertThrowsError(try decoder.finish { _ in XCTFail("Unexpected tail event") }) { error in
            guard case ModelError.upstreamError(let type, let code, let rawMessage) = error else {
                return XCTFail("Expected upstreamError, received \(error)")
            }
            XCTAssertEqual(type, "error")
            XCTAssertNil(code)
            XCTAssertEqual(rawMessage, message)
        }
    }

    func testEOFPreservesFinalTextInFailedTurn() async throws {
        let provider = PartialFailureProvider(failures: 1, failureLines: [
            #"data: {"type":"response.output_text.delta","delta":"最后一段正文"}"#
        ])
        let central = ModelProviderCentral()
        await central.register(name: "p", provider: provider)
        let agent = makeAgent(central: central, policy: .init(primary: "p/m"))
        let session = await agent.createSession()
        let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
        var sequence: [String] = []
        for await event in executor.run("测试") {
            switch event {
            case .streamingContent(let text): sequence.append(text)
            case .completed: sequence.append("completed")
            case .error(let error):
                XCTAssertEqual(ErrorClassifier.classify(error).reason, .transport)
                sequence.append("error")
            default: break
            }
        }
        XCTAssertEqual(sequence, ["最后一段正文", "error"])
        XCTAssertEqual(session.messages.filter { $0.role == .assistant }.map(\.text), ["最后一段正文"])
        XCTAssertEqual(session.turnRecord(turnID: 1)?.failedStage, .streaming)
    }

    func testResponsesFirstArgumentsCountOnceEvenWithoutDeltas() throws {
        let added = #"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"a","name":"probe","arguments":""}}"#
        let delta = #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{}"}"#
        let arguments = #"{"type":"response.function_call_arguments.done","output_index":0,"arguments":"{}"}"#
        let item = #"{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"a","name":"probe","arguments":"{}"}}"#
        for frames in [[delta, arguments, item], [arguments, item], [item]] {
            let activity = StreamIdleGuard.Activity()
            try StreamIdleGuard.Activity.$current.withValue(activity) {
                var calls: [Int: OpenAIResponsesMapper.ActiveToolCall] = [:]

                func parse(_ data: String) throws -> [ProviderStreamEvent] {
                    try OpenAIResponsesMapper.parseSSEEvent(.init(event: "", data: data), activeToolCalls: &calls)
                }

                XCTAssertTrue(try parse(added).isEmpty)
                XCTAssertNil(activity.state.wrappedValue.firstContentAt)
                for frame in frames {
                    XCTAssertTrue(try parse(frame).isEmpty)
                    XCTAssertNotNil(activity.state.wrappedValue.firstContentAt)
                    XCTAssertEqual(activity.state.wrappedValue.argumentFragments, 1)
                }
                let events = try parse(#"{"type":"response.completed"}"#)
                XCTAssertEqual(events.count, 2)
                guard case .toolCall(let call) = events.first else {
                    return XCTFail("Missing completed tool call")
                }
                XCTAssertEqual(call.name, "probe")
            }
        }
    }

    func testResponsesFinalArgumentsAndItemsAreAuthoritative() throws {
        var calls: [Int: OpenAIResponsesMapper.ActiveToolCall] = [
            0: (id: "a", name: "first", arguments: "{")
        ]
        let frames = [
            #"{"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\"value\":1}"}"#,
            #"{"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","call_id":"b","name":"second","arguments":"{}"}}"#
        ]
        for frame in frames {
            let events = try OpenAIResponsesMapper.parseSSEEvent(.init(event: "", data: frame), activeToolCalls: &calls)
            XCTAssertTrue(events.isEmpty)
        }
        let terminal = SSEEvent(event: "", data: #"{"type":"response.completed"}"#)
        let events = try OpenAIResponsesMapper.parseSSEEvent(terminal, activeToolCalls: &calls)
        let results = events.compactMap { event -> AIAgentMessage.ToolCall? in
            if case .toolCall(let call) = event {
                return call
            }
            return nil
        }
        XCTAssertEqual(results.map(\.id), ["a", "b"])
        XCTAssertEqual(results.first?.arguments["value"], .number(1))
        XCTAssertTrue(calls.isEmpty)

        let output = #"{"type":"response.completed","response":{"output":[{"type":"tool_search_call","arguments":{}},{"type":"function_call","call_id":"c","name":"final","arguments":"{}"}]}}"#
        calls[0] = (id: "stale", name: "stale", arguments: "{")
        let final = try OpenAIResponsesMapper.parseSSEEvent(.init(event: "", data: output), activeToolCalls: &calls)
        guard case .toolCall(let call) = final.first else {
            return XCTFail("Expected the completed response's function call")
        }
        XCTAssertEqual(call.id, "c")
        XCTAssertEqual(final.count, 2)
    }

    func testModelProbeRequiresCompletedTextAndValidToolCall() async {
        let candidate = AppAgentModelCandidate(modelId: "m", apiProtocol: .anthropicMessages)
        let empty = ScriptedProvider(steps: [.events([.done(stopReason: .endTurn)])])
        let none = await AppAgentModelDiscovery.measure(candidate: candidate, provider: empty, timeout: 1)
        XCTAssertFalse(none.isAvailable)
        XCTAssertNil(none.firstTokenLatency)
        XCTAssertEqual(empty.requests.count, 1)

        let text: ScriptedProvider.Step = .events([.textDelta("OK"), .done(stopReason: .endTurn)])
        let tool: ScriptedProvider.Step = .events([
            .toolCall(.init(id: "t", name: "confirm_connection", arguments: [:])), .done(stopReason: .toolUse)
        ])
        for (second, expected) in [(tool, true), (text, false)] {
            let provider = ScriptedProvider(steps: [text, second])
            let result = await AppAgentModelDiscovery.measure(candidate: candidate, provider: provider, timeout: 1)
            XCTAssertTrue(result.isAvailable)
            XCTAssertNotNil(result.firstTokenLatency)
            switch result.toolCheck {
            case .verified:
                XCTAssertTrue(expected)
            case .unconfirmed:
                XCTAssertFalse(expected)
            case .untested:
                XCTFail("Text-capable models must receive a tool probe")
            }
        }
    }

    func testHTTPRetryAdviceAndConnectionClassification() throws {
        func classified(_ status: Int, _ headers: [String: String], body: String = "") throws -> ClassifiedError {
            let response = try XCTUnwrap(HTTPURLResponse(url: URL(fileURLWithPath: "/"), statusCode: status,
                                                        httpVersion: nil, headerFields: headers))
            return ErrorClassifier.classify(ModelError.httpError(statusCode: status, body: body,
                                                                advice: HTTPRetryAdvice(response)))
        }
        XCTAssertEqual(try classified(429, ["retry-after-ms": "1500"]).retryDelay, 1.5)
        XCTAssertFalse(try classified(503, ["Retry-After": "120"]).retryable)
        XCTAssertFalse(try classified(503, ["x-should-retry": "false"]).retryable)
        XCTAssertTrue(try classified(409, [:]).retryable)
        XCTAssertTrue(try classified(408, [:]).retryable)
        let quota = try classified(429, [:], body: #"{"error":{"type":"rate_limit_error","code":"insufficient_quota"}}"#)
        XCTAssertEqual(quota.reason, .billing)
        XCTAssertFalse(quota.retryable)
        XCTAssertEqual(ErrorClassifier.classify(URLError(.cannotFindHost)).reason, .dns)
        XCTAssertFalse(ErrorClassifier.classify(URLError(.notConnectedToInternet)).retryable)
    }

    func testResponsesOnlyReleaseCompleteValidToolCalls() throws {
        let terminals = [
            #"{"type":"response.failed","response":{"error":{"code":"server_error","message":"failed"}}}"#,
            #"{"type":"response.failed","response":{"error":null}}"#,
            #"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#,
            #"{"type":"response.completed","response":{"status":"completed"}}"#,
            "[DONE]"
        ]
        for terminal in terminals {
            var calls: [Int: OpenAIResponsesMapper.ActiveToolCall] = [
                0: (id: "pending", name: "never_execute", arguments: #"{"unfinished":"#)
            ]
            let event = SSEEvent(event: "", data: terminal)
            if terminal == "[DONE]" {
                XCTAssertTrue(try OpenAIResponsesMapper.parseSSEEvent(event, activeToolCalls: &calls).isEmpty)
            } else if terminal.contains("max_output_tokens") {
                // 撞输出上限：半截调用丢弃，交给执行器续写。
                let events = try OpenAIResponsesMapper.parseSSEEvent(event, activeToolCalls: &calls)
                XCTAssertFalse(events.contains { if case .toolCall = $0 { return true }; return false })
                XCTAssertTrue(events.contains { if case .done(.maxTokens) = $0 { return true }; return false })
            } else {
                XCTAssertThrowsError(try OpenAIResponsesMapper.parseSSEEvent(event, activeToolCalls: &calls))
            }
            XCTAssertTrue(calls.isEmpty)
        }
    }

    /// Anthropic 在 max_tokens 截断时仍会发 content_block_stop：半截参数先挂起，按 stop_reason 定性。
    func testAnthropicTruncatedToolCallIsDiscardedOnlyWhenOutputLimitHit() throws {
        for (stop, shouldThrow) in [("max_tokens", false), ("tool_use", true), ("end_turn", true)] {
            var state = AnthropicMapper.StreamState()
            let lines: [(String, String)] = [
                ("content_block_start", #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"file"}}"#),
                ("content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"a"}}"#),
                ("content_block_stop", #"{"type":"content_block_stop","index":0}"#)
            ]
            for (name, data) in lines {
                XCTAssertTrue(try AnthropicMapper.parseSSEEvent(SSEEvent(event: name, data: data), state: &state).isEmpty)
            }
            let delta = SSEEvent(event: "message_delta", data: #"{"type":"message_delta","delta":{"stop_reason":""# + stop + #""}}"#)
            if shouldThrow {
                XCTAssertThrowsError(try AnthropicMapper.parseSSEEvent(delta, state: &state))
            } else {
                let events = try AnthropicMapper.parseSSEEvent(delta, state: &state)
                XCTAssertEqual(events.count, 2)
                guard case .discardedToolCall("file") = events.first, case .done(.maxTokens) = events.last else {
                    return XCTFail("应报被丢弃的调用名 + maxTokens，交给执行器续写")
                }
            }
            XCTAssertTrue(state.activeToolCalls.isEmpty)
        }
    }

    /// 单次输出撞上限：保留已输出部分，插一句不展示的续写指令，最多续 3 次，正文直接接上。
    func testOutputLimitAutoContinuesWithHiddenNoteAndJoinsText() async throws {
        for (limitHits, expectedRequests, expectedText) in [(1, 2, "前半后半"), (9, 4, "段段段段")] {
            let steps: [ScriptedProvider.Step] = (0..<limitHits).map { _ in
                .events([.textDelta(limitHits == 1 ? "前半" : "段"), .done(stopReason: .maxTokens)])
            } + [.events([.textDelta("后半"), .done(stopReason: .endTurn)])]
            let provider = ScriptedProvider(steps: steps)
            let central = ModelProviderCentral()
            await central.register(name: "p", provider: provider)
            let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m"))
            let session = await agent.createSession(title: "输出上限续写")
            let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
            var finalText: String?
            for await event in executor.run("写长文") {
                if case .completed(let finish) = event { finalText = finish.text }
            }
            XCTAssertEqual(provider.requests.count, expectedRequests)
            XCTAssertEqual(finalText, expectedText)
            let note = try XCTUnwrap(provider.requests.last?.last)
            XCTAssertTrue(note.isAgentNote)
            XCTAssertEqual(note.displayPolicy, .hidden)
            XCTAssertTrue(note.text.contains("Output token limit hit"))
            XCTAssertFalse(note.isGenuineUserInput)
            let record = try XCTUnwrap(session.turnRecord(turnID: 1))
            XCTAssertEqual(record.outcome, .answered)
            XCTAssertEqual(record.notices?.count, expectedRequests == 2 ? 1 : 4, "每次续写一条提示，超限再一条")
        }
    }

    /// 续写重复了断点前的几个字（实测 DeepSeek）：接缝只留一份；无重叠或只重叠 1 个字时原样拼接。
    func testContinuationJoinDropsRepeatedSeam() {
        XCTAssertEqual(AIAgentMessage.joiningContinuation("中午路上少见行人，只有", "只有知了在唱"), "中午路上少见行人，只有知了在唱")
        XCTAssertEqual(AIAgentMessage.joiningContinuation("整条街都醉醺醺", "醉醺醺的。"), "整条街都醉醺醺的。")
        XCTAssertEqual(AIAgentMessage.joiningContinuation("周而复始", "地转着"), "周而复始地转着")
        XCTAssertEqual(AIAgentMessage.joiningContinuation("哈", "哈哈"), "哈哈哈")
        XCTAssertEqual(AIAgentMessage.joiningContinuation("", "开头"), "开头")
    }

    /// 推理模型把额度全花在思考上、续写也是空的：连续两次空就停，不把 3 次续写都烧完。
    func testOutputLimitStopsAfterTwoEmptyContinuations() async throws {
        let provider = ScriptedProvider(steps: [
            .events([.textDelta("前半"), .done(stopReason: .maxTokens)]),
            .events([.reasoningDelta("想"), .done(stopReason: .maxTokens)])
        ])
        let central = ModelProviderCentral()
        await central.register(name: "p", provider: provider)
        let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m"))
        let session = await agent.createSession(title: "空续写")
        let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(maxRetries: 0))
        var finalText: String?
        for await event in executor.run("写长文") {
            if case .completed(let finish) = event { finalText = finish.text }
        }
        XCTAssertEqual(provider.requests.count, 3)
        XCTAssertEqual(finalText, "前半")
        XCTAssertTrue(session.turnRecord(turnID: 1)?.notices?.last?.contains("思考过程") ?? false)
    }

    /// 上下文超长报错：压缩一次再试；还超就收尾，不把同一个超长请求反复发。
    func testContextOverflowCompactsOnceInsteadOfBlindRetry() async throws {
        let overflow = ModelError.httpError(statusCode: 413, body: "prompt is too long")
        for (failures, expectedRequests, answered) in [(1, 2, true), (5, 2, false)] {
            let steps: [ScriptedProvider.Step] = Array(repeating: .fail(overflow), count: failures)
                + [.events([.textDelta("好"), .done(stopReason: .endTurn)])]
            let provider = ScriptedProvider(steps: steps)
            let central = ModelProviderCentral()
            await central.register(name: "p", provider: provider)
            let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m"))
            let session = await agent.createSession(title: "超长压缩")
            let executor = LLMExecutor(
                session: session, retryPolicy: RetryPolicy(maxRetries: 3, baseDelay: 0, jitterFactor: 0)
            )
            for await _ in executor.run("测试") {}
            XCTAssertEqual(provider.requests.count, expectedRequests)
            let record = try XCTUnwrap(session.turnRecord(turnID: 1))
            XCTAssertEqual(record.outcome == .answered, answered)
            XCTAssertEqual(record.notices?.count, 1)
        }
    }

    /// App 代发的请求：作为这一轮的请求发给模型，但不算用户发言，也不给会话起标题；
    /// 之后用户真的提问时照常起标题、开下一轮。
    func testAppRequestOpensHiddenTurnWithoutTitlingSession() async throws {
        let provider = ScriptedProvider(steps: [
            .events([.textDelta("推荐好了"), .done(stopReason: .endTurn)]),
            .events([.textDelta("好的"), .done(stopReason: .endTurn)])
        ])
        let central = ModelProviderCentral()
        await central.register(name: "p", provider: provider)
        let agent = makeAgent(central: central, policy: ModelPolicy(primary: "p/m"))
        let session = await agent.createSession(title: "New Chat")
        for await _ in session.sendAppRequest("用户近况摘要", trigger: "app_launch") {}

        let request = try XCTUnwrap(provider.requests.first?.last)
        XCTAssertTrue(request.isAppRequest)
        XCTAssertTrue(request.opensTurn)
        XCTAssertFalse(request.isGenuineUserInput)
        XCTAssertEqual(request.displayPolicy, .hidden)
        XCTAssertEqual(request.trigger, "app_launch")
        XCTAssertTrue(request.text.contains("用户近况摘要"))
        XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)
        XCTAssertEqual(session.title, "New Chat")

        for await _ in session.sendMessage("帮我导航去公司") {}
        XCTAssertEqual(session.turnRecord(turnID: 2)?.outcome, .answered)
        XCTAssertEqual(session.title, "帮我导航去公司")
        XCTAssertEqual(session.turnRecord(turnID: 2)?.modelRef, "p/m")
    }

    private func makeAgent(central: ModelProviderCentral, policy: ModelPolicy) -> AIAgent {
        AIAgent(
            id: "stream-failure-\(UUID().uuidString)",
            profile: AIAgentProfile(autoPersist: false, registerBuiltInTools: false),
            toolCentral: ToolCentral(),
            providerCentral: central,
            modelPolicy: policy,
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: InMemorySessionStorage()
        )
    }
}

private final class ToolCallIDProbe: ToolProtocol, @unchecked Sendable {
    let name = "tool_call_id_probe"
    let description = "Records which test arguments were executed"
    let parameters = Tool.Schema()
    @Locked private(set) var executedValues: [String] = []

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        guard case .string(let value) = arguments["value"] else {
            return .error("Missing value")
        }
        $executedValues.mutate {
            $0.append(value)
        }
        return .text(value)
    }
}

private final class ScriptedProvider: ModelProvider, @unchecked Sendable {
    enum Step {
        case events([ProviderStreamEvent])
        case fail(Error)
    }

    let name = "scripted"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "m", contextWindow: 10_000)]
    let requestTimeout: TimeInterval = 5
    let steps: [Step]
    @Locked private(set) var requests: [[AIAgentMessage]] = []

    init(steps: [Step]) {
        self.steps = steps
    }

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let index = $requests.mutate { requests in
            requests.append(messages)
            return requests.count - 1
        }
        let step = steps[min(index, steps.count - 1)]
        return AsyncThrowingStream { continuation in
            switch step {
            case .events(let events):
                events.forEach { continuation.yield($0) }
                continuation.finish()
            case .fail(let error):
                continuation.finish(throwing: error)
            }
        }
    }
}

private final class PartialFailureProvider: ModelProvider, @unchecked Sendable {
    let name: String
    let baseURL = ""
    let apiKey = ""
    var apiProtocol: APIProtocol {
        failureLines == nil ? .anthropicMessages : .openaiResponses
    }
    let customHeaders: [String: String] = [:]
    let models: [ModelSpec]
    let requestTimeout: TimeInterval = 5
    let failures: Int
    let finishReason: ProviderStreamEvent.StopReason?
    let failureLines: [String]?
    @Locked private(set) var requests: [[AIAgentMessage]] = []
    @Locked private(set) var requestIDs: [String?] = []

    init(
        name: String = "partial-failure",
        failures: Int,
        finishReason: ProviderStreamEvent.StopReason? = .endTurn,
        failureLines: [String]? = nil,
        inputModalities: [String]? = nil
    ) {
        self.name = name
        self.failures = failures
        self.finishReason = finishReason
        self.failureLines = failureLines
        self.models = [ModelSpec(id: "m", inputModalities: inputModalities)]
    }

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        $requestIDs.mutate {
            $0.append(ModelRequestLogContext.requestID)
        }
        let attempt = $requests.mutate { requests in
            requests.append(messages)
            return requests.count
        }
        return AsyncThrowingStream { continuation in
            if attempt <= failures {
                if let failureLines {
                    let trace = ProviderWireTrace(requestID: "fixture", apiProtocol: apiProtocol, secrets: [])
                    var decoder = ProviderSSEStreamDecoder(apiProtocol: apiProtocol, trace: trace)
                    do {
                        for line in failureLines {
                            for event in try decoder.processLine(line) {
                                continuation.yield(event)
                            }
                        }
                        try decoder.finish { event in
                            continuation.yield(event)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                    return
                }
                continuation.yield(.textDelta("半截回答 \(attempt)"))
                continuation.yield(.reasoningDelta("discarded thinking \(attempt)"))
                continuation.yield(.toolCall(.init(id: "unexecuted", name: "never_execute", arguments: [:])))
                continuation.finish(throwing: ModelError.httpError(statusCode: 503, body: "流中断"))
            } else {
                continuation.yield(.textDelta("完整回答"))
                if let finishReason {
                    continuation.yield(.done(stopReason: finishReason))
                }
                continuation.finish()
            }
        }
    }
}
