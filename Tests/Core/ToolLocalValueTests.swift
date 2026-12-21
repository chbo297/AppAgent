import XCTest
@testable import AppAgent

private let identifier = String(repeating: "AB12CD34", count: 1500)

final class ToolLocalValueTests: XCTestCase {
    func testSplitTokensTypedValuesAndLiteralInsertion() throws {
        let store = ToolLocalValues()
        let first = try XCTUnwrap(store.insert(.string(identifier)))
        let second = try XCTUnwrap(store.insert(.string("literal" + first)))
        let payload: JSONValue = .object(["id": .number(5), "ok": .bool(true)])
        let ref = try XCTUnwrap(store.insert(payload))
        var renderer = ToolValueRenderer(store)
        let prose = "a{{code}}中\(first)，\(second)！"
        var shown = ""
        for ch in prose {
            shown += renderer.render(String(ch), final: false)
        }
        shown += renderer.render("")
        XCTAssertEqual(shown, "a{{code}}中\(identifier)，literal\(first)！")
        XCTAssertEqual(renderer.argument(.array([.string(ref)])), .array([payload]))
        XCTAssertFalse(renderer.invalid)
        var other = ToolValueRenderer(ToolLocalValues())
        _ = other.argument(.string(first))
        XCTAssertTrue(other.invalid)
        XCTAssertNil(Tool.localValueReference(.string(identifier)))
    }

    @MainActor
    func testExecutorRendersChatAndPassesRealArgumentsOnlyInsideThisTurn() async throws {
        let provider = LocalValueProvider()
        let providers = ModelProviderCentral()
        await providers.register(name: "p", provider: provider)
        let tools = ToolCentral()
        let fixture = LocalValueTool()
        await tools.register(fixture)
        let agent = makeIsolatedAgent(profile: .init(registerBuiltInTools: false), toolCentral: tools,
                                      providerCentral: providers, modelPolicy: ModelPolicy(primary: "p/m"))
        let session = await agent.createSession()
        var shown = ""
        for await event in session.executor.run("Read, use and show") {
            if case .streamingContent(let delta) = event {
                shown += delta
            }
        }
        let full = "值是 " + identifier + "。"
        XCTAssertEqual(shown, full)
        let reply = try XCTUnwrap(session.messages.last)
        XCTAssertEqual(reply.text, full)
        let restored = try JSONDecoder().decode(AIAgentMessage.self, from: JSONEncoder().encode(reply))
        XCTAssertEqual(restored.text, full)
        XCTAssertFalse(restored.forModel.text.contains(identifier))
        XCTAssertEqual(fixture.received.wrappedValue, ["prefix-" + identifier])
        for await _ in session.executor.run("Try previous reference") {
        }
        XCTAssertEqual(fixture.received.wrappedValue.count, 1)
        XCTAssertEqual(session.messages.last?.text, "Expired.")
        XCTAssertFalse(provider.sawRaw)
        XCTAssertEqual(provider.calls, 5)
        _ = agent
    }
}

private struct LocalValueTool: ToolProtocol {
    let name = "local_values"
    let description = "Read or consume a value"
    let parameters = Tool.Schema(properties: ["input": .string()])
    let received = Locked(wrappedValue: [String]())

    func preflightRejection(for arguments: [String: JSONValue], session: AISession) async -> String? {
        if let input = arguments["input"], input != .string("prefix-" + identifier) {
            return "Preflight received an unresolved value"
        }
        return nil
    }

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        if let input = arguments["input"]?.stringValue {
            received.mutate {
                $0.append(input)
            }
            return .text("ok")
        }
        return .text(Tool.localValueReference(.string(identifier)) ?? "unavailable")
    }
}

private final class LocalValueProvider: ModelProvider, @unchecked Sendable {
    let name = "local-test"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "m")]
    let requestTimeout: TimeInterval = 5
    @Locked var calls = 0
    @Locked var sawRaw = false
    @Locked var ref = ""

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        calls += 1
        if let data = try? JSONEncoder().encode(messages), String(decoding: data, as: UTF8.self).contains(identifier) {
            sawRaw = true
        }
        return AsyncThrowingStream { stream in
            switch calls {
            case 1:
                stream.yield(.toolCall(.init(id: "read", name: "local_values", arguments: [:])))
                stream.yield(.done(stopReason: .toolUse))
            case 2, 4:
                if calls == 2, case .toolResult(let result)? = messages.last?.content.first {
                    ref = result.content
                }
                let args: [String: JSONValue] = ["input": .string("prefix-" + ref)]
                stream.yield(.toolCall(.init(id: "use-\(calls)", name: "local_values", arguments: args)))
                stream.yield(.done(stopReason: .toolUse))
            case 3:
                stream.yield(.textDelta("值是 " + ref.prefix(6)))
                stream.yield(.textDelta(String(ref.dropFirst(6)) + "。"))
                stream.yield(.done(stopReason: .endTurn))
            default:
                let rejected = messages.contains { message in
                    message.content.contains { part in
                        if case .toolResult(let result) = part {
                            return result.toolCallId == "use-4" && result.isError
                        }
                        return false
                    }
                }
                stream.yield(.textDelta(rejected ? "Expired." : "Unexpected."))
                stream.yield(.done(stopReason: .endTurn))
            }
            stream.finish()
        }
    }
}
