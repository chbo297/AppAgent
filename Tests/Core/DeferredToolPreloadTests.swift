import XCTest
@testable import AppAgent

final class DeferredToolPreloadTests: XCTestCase {
    func testHostPreloadsOnlyEligibleGroupsForDiagnosticSessionsFirstRequest() async {
        let tools = ToolCentral()
        await tools.register(LoadToolsTool())
        await tools.register(ProbeTool(name: "diagnostic_probe", deferredGroup: ToolGroups.debug))
        await tools.registerDeferredGroup("excluded", summary: "Excluded by session policy")
        await tools.register(ProbeTool(name: "excluded_probe", deferredGroup: "excluded"))
        await tools.registerDeferredGroup("disabled", summary: "Has no enabled tools")
        await tools.register(ProbeTool(name: "disabled_probe", deferredGroup: "disabled", enabled: false))
        await tools.register(ProbeTool(name: "unregistered_probe", deferredGroup: "unregistered"))
        let provider = RecordingProvider()
        let providers = ModelProviderCentral()
        await providers.register(name: provider.name, provider: provider)
        let agent = makeIsolatedAgent(
            profile: .init(autoPersist: false, toolMutationPolicy: .readOnly, registerBuiltInTools: false),
            toolCentral: tools,
            providerCentral: providers,
            modelPolicy: .init(primary: "preload-test/model")
        )
        let diagnostic = await agent.createSession(toolPolicy: .init(excludedNames: ["excluded_probe"]))
        let ordinary = await agent.createSession()

        let preloaded = await diagnostic.preloadToolGroups([ToolGroups.debug, "excluded", "disabled", "unregistered"])
        XCTAssertEqual(preloaded, [ToolGroups.debug])
        XCTAssertTrue(diagnostic.messages.isEmpty)
        XCTAssertTrue(provider.requestTools.isEmpty)

        for await _ in diagnostic.sendMessage("Run diagnostic") {
        }
        for await _ in ordinary.sendMessage("Hello") {
        }

        XCTAssertEqual(provider.requestTools.count, 3)
        XCTAssertTrue(provider.requestTools.first?.contains("diagnostic_probe") == true)
        XCTAssertFalse(provider.requestTools.first?.contains("excluded_probe") == true)
        XCTAssertFalse(provider.requestTools.first?.contains("disabled_probe") == true)
        XCTAssertFalse(provider.requestTools.first?.contains("unregistered_probe") == true)
        XCTAssertFalse(provider.requestTools.last?.contains("diagnostic_probe") == true)
        XCTAssertTrue(provider.requestTools.last?.contains("load_tools") == true)
        let results = diagnostic.messages.flatMap(\.content).compactMap { part -> AIAgentMessage.ToolCallResult? in
            guard case .toolResult(let result) = part else {
                return nil
            }
            return result
        }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.isError, true)
        XCTAssertTrue(results.first?.content.contains("read-only") == true)
    }

    private struct ProbeTool: ToolProtocol {
        let name: String
        let deferredGroup: String?
        var enabled = true
        let description = "Diagnostic test probe"
        let parameters = Tool.Schema()
        let safetyLevel: Tool.SafetyLevel = .moderate

        func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
            XCTFail("Preloading must not bypass read-only policy")
            return .text("unexpected execution")
        }
    }

    private final class RecordingProvider: ModelProvider, Sendable {
        let name = "preload-test"
        let baseURL = ""
        let apiKey = ""
        let apiProtocol: APIProtocol = .anthropicMessages
        let customHeaders: [String: String] = [:]
        let models = [ModelSpec(id: "model")]
        let requestTimeout: TimeInterval = 5
        private let recordedTools = Locked<[Set<String>]>(wrappedValue: [])
        var requestTools: [Set<String>] {
            recordedTools.wrappedValue
        }

        func streamCompletion(
            messages: [AIAgentMessage],
            system: [ContentOrCacheControl<SystemPrompt>],
            tools: [ContentOrCacheControl<any ToolProtocol>],
            modelId: String
        ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
            let names = Set(tools.compactMap { entry -> String? in
                guard case .content(let tool) = entry else {
                    return nil
                }
                return tool.name
            })
            let firstRequest = recordedTools.mutate { requests in
                requests.append(names)
                return requests.count == 1
            }
            return AsyncThrowingStream { continuation in
                if firstRequest {
                    continuation.yield(.toolCall(.init(id: "probe", name: "diagnostic_probe", arguments: [:])))
                    continuation.yield(.done(stopReason: .toolUse))
                } else {
                    continuation.yield(.textDelta("Done"))
                    continuation.yield(.done(stopReason: .endTurn))
                }
                continuation.finish()
            }
        }
    }
}
