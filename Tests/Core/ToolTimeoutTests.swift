import XCTest
@testable import AppAgent

/// 硬超时：工具不返回也不响应取消时，超时必须按失败返回，不能拖住整轮。
final class ToolTimeoutTests: XCTestCase {
    func testHungToolIsCutByHardTimeout() async {
        let tools = ToolCentral()
        await tools.register(HungTool())
        let providers = ModelProviderCentral()
        await providers.register(name: "p", provider: HungToolProvider())
        let profile = AIAgentProfile(toolTimeout: 0.1, autoPersist: false, registerBuiltInTools: false)
        let agent = AIAgent(
            id: "timeout-\(UUID().uuidString)", profile: profile,
            toolCentral: tools, providerCentral: providers,
            modelPolicy: ModelPolicy(primary: "p/m"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession(title: "Timeout")

        let started = Date()
        for await _ in session.sendMessage("go") {
        }
        let elapsed = Date().timeIntervalSince(started)

        let results = session.messages.flatMap(\.content).compactMap { content -> AIAgentMessage.ToolCallResult? in
            if case .toolResult(let result) = content {
                return result
            }
            return nil
        }
        XCTAssertEqual(results.first?.isError, true)
        XCTAssertTrue(
            results.first?.content.contains("timed out") ?? false,
            "超时工具的结果应如实上报超时：\(results.first?.content ?? "(none)")"
        )
        XCTAssertLessThan(elapsed, 10, "卡死的工具不能把整轮拖过超时点太多（实耗 \(elapsed)s）")
    }
}

/// 同步阻塞、不响应取消：模拟做同步调用的宿主工具。迟到的结果应被丢弃。
private struct HungTool: ToolProtocol {
    let name = "hung"
    let description = "Blocks synchronously and never responds to cancellation."
    let parameters = Tool.Schema(properties: [:], required: [])

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        // 永不恢复的挂起，也不响应取消：模拟挂死的宿主工具。迟到的结果应被丢弃。
        await withCheckedContinuation { (_: CheckedContinuation<Tool.Output, Never>) in
        }
        return .text("done")
    }
}

private struct HungToolProvider: ModelProvider {
    let name = "timeout-provider"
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
        let call = ProviderStreamEvent.toolCall(.init(
            id: UUID().uuidString, name: "hung", arguments: [:]
        ))
        return AsyncThrowingStream {
            if shouldCall {
                $0.yield(call)
                $0.yield(.done(stopReason: .toolUse))
            } else {
                $0.yield(.textDelta("done"))
                $0.yield(.done(stopReason: .endTurn))
            }
            $0.finish()
        }
    }
}
