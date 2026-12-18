import XCTest
@testable import AppAgent

@MainActor
final class ConfirmedReplyTests: XCTestCase {
    func testOnlyOptedInToolsOfferCompletion() {
        let tool = PanelTool(variant: .single)
        XCTAssertNil(tool.parameters.properties[Tool.completionKey])
        XCTAssertNotNil(tool.modelParameters.properties[Tool.completionKey])
        XCTAssertFalse(tool.modelParameters.required.contains(Tool.completionKey))
        XCTAssertNil(PanelTool(variant: .unsupported).modelParameters.properties[Tool.completionKey])
    }

    func testHostCompletionMetadataAcrossProviders() throws {
        for variant in [Variant.single, .unsupported] {
            let tool = HostTool(base: PanelTool(variant: variant), namespace: "testhost")
            let segments: [ContentOrCacheControl<any ToolProtocol>] = [.content(tool)]
            let messages = try XCTUnwrap(AnthropicMapper.toAnthropicTools(segments).first)
            let chat = try XCTUnwrap(OpenAIChatCompletionsMapper.toTools(segments).first?["function"] as? [String: Any])
            let responses = try XCTUnwrap(OpenAIResponsesMapper.toTools(segments).first)
            for schema in [messages["input_schema"], chat["parameters"], responses["parameters"]] {
                let object = try XCTUnwrap(schema as? [String: Any])
                let fields = try XCTUnwrap(object["properties"] as? [String: Any])
                let flag = fields[Tool.completionKey] as? [String: Any]
                XCTAssertEqual(flag?["type"] as? String, variant == .single ? "boolean" : nil)
                XCTAssertEqual(object["required"] as? [String], [])
            }
        }
    }

    func testValueFormatControlsConfirmationWithoutChangingToolArguments() async throws {
        for variant in [Variant.values, .invalidFormat, .noFormat] {
            let (agent, session, provider) = try await prepare(variant)
            defer {
                _ = agent
            }
            for await _ in session.executor.run("Return the results") {
            }
            XCTAssertEqual(provider.calls, variant == .values ? 1 : 2)
            XCTAssertEqual(session.messages.last?.text, variant == .values ? "0/2" : "Summary.")
        }
    }

    func testHostReplyIsPersistedOnceAndNextTurnCanContinue() async throws {
        let (agent, session, provider) = try await prepare(.single)
        defer {
            _ = agent
        }
        for await _ in session.executor.run("Open panel") {
        }
        XCTAssertEqual(provider.calls, 1)
        XCTAssertEqual(session.messages.last?.text, "Opened.")
        XCTAssertEqual(session.messages.filter { message in
            message.text == "Opened."
        }.count, 1)
        let history = session.messages.flatMap(\.content)
        XCTAssertTrue(history.contains { part in
            if case .toolResult(let result) = part {
                return result.toolCallId == "first" && !result.isError
            }
            return false
        })
        for await _ in session.executor.run("Explain the result") {
        }
        XCTAssertEqual(provider.calls, 2)
        XCTAssertEqual(session.messages.last?.text, "Summary.")
    }

    func testLoadingOnlyTheRequestedGroupCanPrecedeConfirmedAction() async throws {
        for variant in [Variant.loaded, .unrelatedGroup, .failedLoad] {
            let (agent, session, provider) = try await prepare(variant)
            defer {
                _ = agent
            }
            for await _ in session.executor.run("Open panel") {
            }
            XCTAssertEqual(provider.calls, variant == .loaded ? 2 : 3)
            XCTAssertEqual(session.messages.last?.text, variant == .loaded ? "Opened." : "Summary.")
        }
    }

    func testAmbiguousOrIncompleteActionsContinue() async throws {
        for variant in [Variant.compound, .multiple, .submitted, .failed, .truncated, .priorText, .app, .blank, .missing, .invalid, .unsupported] {
            let (agent, session, provider) = try await prepare(variant)
            defer {
                _ = agent
            }
            let text = variant == .compound ? "Open panel and explain" : "Open panel"
            let request: LLMExecutor.Request = variant == .app ? .app(text, trigger: nil) : .user(text, attachments: [])
            for await _ in session.executor.run(request) {
            }
            XCTAssertEqual(provider.calls, 2, "\(variant)")
            XCTAssertEqual(session.messages.last?.text, "Summary.", "\(variant)")
        }
    }

    func testTwoStepsRequireVerifiedPreparationAndExplicitFinalFlag() async throws {
        for variant in [Variant.pair, .otherHost, .unsuccessful, .mismatch, .unmarked, .parallel, .partial, .legacy, .declined, .notJSON] {
            let (agent, session, provider) = try await prepare(variant)
            defer {
                _ = agent
            }
            for await _ in session.executor.run("Prepare and show the panel") {
            }
            XCTAssertEqual(provider.calls, variant == .pair ? 2 : 3, "\(variant)")
            XCTAssertEqual(session.messages.last?.text, variant == .pair ? "Displayed." : "Summary.", "\(variant)")
            if variant == .pair {
                let results = session.messages.flatMap(\.content).compactMap { item -> String? in
                    guard case .toolResult(let result) = item else {
                        return nil
                    }
                    return result.toolCallId
                }
                XCTAssertEqual(results, ["prepare", "show"])
                for await _ in session.executor.run("Explain") {
                }
                XCTAssertEqual(provider.calls, 3)
                XCTAssertEqual(session.messages.last?.text, "Summary.")
            }
        }
    }

    func testEmptyRetriesPreserveSingleAndPairedReceiptsWithoutReplayingTools() async throws {
        for (variant, failure, partial, expectedCalls, answer) in [
            (Variant.single, 1, false, 2, "Opened."),
            (.pair, 1, false, 3, "Displayed."),
            (.pair, 2, false, 3, "Displayed."),
            (.single, 1, true, 3, "Summary."),
            (.pair, 2, true, 4, "Summary."),
            (.mismatch, 2, false, 4, "Summary.")
        ] {
            let (agent, session, provider) = try await prepare(variant, failure: failure, partial: partial)
            defer {
                _ = agent
            }
            let executor = LLMExecutor(session: session, retryPolicy: RetryPolicy(baseDelay: 0, jitterFactor: 0))
            for await _ in executor.run("Show the panel") {
            }
            XCTAssertEqual(provider.calls, expectedCalls, "\(variant), failure \(failure)")
            XCTAssertEqual(session.messages.last?.text, answer)
            let results = session.messages.flatMap(\.content).compactMap { item -> String? in
                guard case .toolResult(let result) = item else {
                    return nil
                }
                return result.toolCallId
            }
            XCTAssertEqual(results.count, variant == .single ? 1 : 2)
            XCTAssertEqual(Set(results).count, results.count)
        }
    }

    private func prepare(_ variant: Variant, failure: Int? = nil, partial: Bool = false) async throws -> (AIAgent, AISession, ReplyProvider) {
        let provider = ReplyProvider(variant, failure: failure, partial: partial)
        let providers = ModelProviderCentral()
        await providers.register(name: "p", provider: provider)
        let tools = ToolCentral()
        if [.loaded, .unrelatedGroup, .failedLoad].contains(variant) {
            await tools.register(LoadToolsTool())
            await tools.registerDeferredGroup("panels", summary: "Panels")
        }
        try await tools.registerHost(HostToolSet(namespace: "testhost", displayName: "Test", summary: "Host",
                                                 tools: [PanelTool(variant: variant, partial: partial), PrepareTool(variant: variant)]))
        if variant == .otherHost {
            try await tools.registerHost(HostToolSet(namespace: "other", displayName: "Other", summary: "Host",
                                                     tools: [PrepareTool(variant: variant)]))
        }
        let agent = makeIsolatedAgent(profile: .init(registerBuiltInTools: false), toolCentral: tools,
                                      providerCentral: providers, modelPolicy: ModelPolicy(primary: "p/m"))
        return (agent, await agent.createSession(), provider)
    }
}

private enum Variant: Sendable {
    case values, invalidFormat, noFormat
    case loaded, unrelatedGroup, failedLoad
    case pair, otherHost, unsuccessful, mismatch, unmarked, parallel, partial, legacy, declined, notJSON
    case single, compound, multiple, submitted, failed, truncated, priorText, app, blank, missing, invalid, unsupported
}

private struct PrepareTool: ToolProtocol {
    let name = "prepare"
    var deferredGroup: String? {
        variant == .unrelatedGroup ? "panels" : nil
    }
    let description = "Prepare a panel."
    let parameters = Tool.Schema()
    let variant: Variant

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        if variant == .unsuccessful {
            return .error("Failed")
        }
        if variant == .notJSON {
            return .text("Ready")
        }
        return .json(.string(variant == .mismatch ? "Other" : "Ready"))
    }
}

private struct PanelTool: ToolProtocol {
    let name = "panel"
    var deferredGroup: String? {
        variant == .loaded ? "panels" : nil
    }
    let description = "Show a panel."
    var parameters: Tool.Schema {
        Tool.Schema(valueReply: [.values, .invalidFormat, .noFormat].contains(variant))
    }

    let variant: Variant
    var partial = false

    func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        XCTAssertTrue(arguments.isEmpty)
        return .safe
    }

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        XCTAssertTrue(arguments.isEmpty)
        XCTAssertEqual(Tool.canCompleteDirectly, !partial && [.single, .submitted, .failed, .blank, .loaded, .values, .invalidFormat].contains(variant), "\(variant)")
        if variant == .failed {
            return .error("failed")
        }
        return .text(variant == .submitted ? "submitted" : "visible")
    }

    var completionAfterResult: Tool.FollowUpHandler? {
        guard variant != .unsupported && variant != .legacy else {
            return nil
        }
        return { previous, arguments, output in
            guard previous.localName == "prepare", previous.receipt == .string("Ready"),
                  previous.arguments.isEmpty, arguments.isEmpty, output.stringValue == "visible" else {
                return .continueWithModel
            }
            return .confirmed(reply: "Displayed.")
        }
    }

    var directCompletion: Tool.CompletionHandler? {
        guard variant != .unsupported && variant != .pair else {
            return nil
        }
        return { arguments, result in
            guard arguments.isEmpty, result.stringValue == "visible" else {
                return .continueWithModel
            }
            if [.values, .invalidFormat, .noFormat].contains(variant) {
                return Tool.confirmValues([.number(0), .number(2)])
            }
            return .confirmed(reply: variant == .blank ? "  " : "Opened.")
        }
    }
}

private final class ReplyProvider: ModelProvider, @unchecked Sendable {
    let name = "reply-test"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "m")]
    let requestTimeout: TimeInterval = 5
    let variant: Variant
    @Locked private(set) var calls = 0

    let failure: Int?
    let partial: Bool

    init(_ variant: Variant, failure: Int?, partial: Bool) {
        self.failure = failure
        self.partial = partial
        self.variant = variant
    }

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let attempt = $calls.mutate { count in
            count += 1
            return count
        }
        let round = attempt - (attempt > (failure ?? Int.max) ? 1 : 0)
        return AsyncThrowingStream { continuation in
            if attempt == failure {
                if partial {
                    continuation.yield(.textDelta("Incomplete."))
                }
                continuation.finish(throwing: URLError(.timedOut))
                return
            }
            let twoSteps: [Variant] = [.pair, .otherHost, .unsuccessful, .mismatch, .unmarked, .parallel,
                                       .partial, .legacy, .declined, .notJSON]
            let loadsGroup = [Variant.loaded, .unrelatedGroup, .failedLoad].contains(variant)
            if loadsGroup, round == 1 {
                let arguments: [String: JSONValue] = ["group": .string(variant == .failedLoad ? "absent" : "panels")]
                continuation.yield(.toolCall(.init(id: "setup", name: "load_tools", arguments: arguments)))
                continuation.yield(.done(stopReason: .toolUse))
            } else if twoSteps.contains(variant), round <= 2 {
                if round == 1 {
                    let host = variant == .otherHost ? "other" : "testhost"
                    continuation.yield(.toolCall(.init(id: "prepare", name: "\(host)_prepare", arguments: [:])))
                    if variant == .parallel {
                        continuation.yield(.toolCall(.init(id: "also", name: "testhost_prepare", arguments: [:])))
                    }
                    if variant == .partial {
                        continuation.yield(.textDelta("Checking."))
                    }
                } else {
                    let flag: [String: JSONValue] = variant == .unmarked ? [:] : [Tool.completionKey: .bool(variant != .declined)]
                    continuation.yield(.toolCall(.init(id: "show", name: "testhost_panel", arguments: flag)))
                }
                continuation.yield(.done(stopReason: .toolUse))
            } else if round == (loadsGroup ? 2 : 1) {
                if variant == .priorText {
                    continuation.yield(.textDelta("Checking."))
                }
                let arguments: [String: JSONValue]
                switch variant {
                case .compound:
                    arguments = [Tool.completionKey: .bool(false)]
                case .missing, .noFormat:
                    arguments = [:]
                case .values:
                    arguments = [Tool.replyKey: .string("#/#")]
                case .invalidFormat:
                    arguments = [Tool.replyKey: .string("value #")]
                case .invalid:
                    arguments = [Tool.completionKey: .string("true")]
                default:
                    arguments = [Tool.completionKey: .bool(true)]
                }
                continuation.yield(.toolCall(.init(id: "first", name: "testhost_panel", arguments: arguments)))
                if variant == .multiple {
                    continuation.yield(.toolCall(.init(id: "second", name: "testhost_panel", arguments: [:])))
                }
                continuation.yield(.done(stopReason: variant == .truncated ? .maxTokens : .toolUse))
            } else {
                continuation.yield(.textDelta("Summary."))
                continuation.yield(.done(stopReason: .endTurn))
            }
            continuation.finish()
        }
    }
}
