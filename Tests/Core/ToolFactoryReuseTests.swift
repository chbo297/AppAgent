import Foundation
import XCTest
@testable import AppAgent

final class ToolFactoryReuseTests: XCTestCase {
    func testToolRunReusesOneFactoryInstanceAcrossModelRequests() async throws {
        let registry = ToolCentral()
        let factory = ProbeFactory()
        await registry.register(factory: factory)
        let provider = ProbeProvider()
        let providers = ModelProviderCentral()
        await providers.register(name: "probe", provider: provider)
        let agent = makeIsolatedAgent(
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: registry,
            providerCentral: providers,
            modelPolicy: .init(primary: "probe/probe-model")
        )
        let session = await agent.createSession()
        let tool = try XCTUnwrap(session.tool(named: factory.name) as? ProbeTool)
        XCTAssertEqual(factory.created, 1)

        for await _ in session.sendMessage("Use the probe") {
        }

        XCTAssertEqual(provider.offeredIDs, [tool.id, tool.id])
        XCTAssertEqual(factory.created, 1)
        let result = session.messages.flatMap(\.content).compactMap { part -> String? in
            if case .toolResult(let result) = part, !result.isError {
                return result.content
            }
            return nil
        }
        XCTAssertEqual(result, [tool.id.uuidString])

        let anotherSession = await agent.createSession()
        let anotherTool = try XCTUnwrap(anotherSession.tool(named: factory.name) as? ProbeTool)
        XCTAssertNotEqual(anotherTool.id, tool.id)
        XCTAssertEqual(factory.created, 2)
    }

    func testLateFactoryRegistrationAndExplicitReplacement() async throws {
        let registry = ToolCentral()
        let agent = makeIsolatedAgent(
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: registry
        )
        let session = await agent.createSession()
        let first = ProbeFactory()
        XCTAssertNil(session.tool(named: first.name))

        await registry.register(factory: first)
        let discovered = await session.executor.availableTools(session: session)
        let tool = try XCTUnwrap(discovered.first as? ProbeTool)
        XCTAssertEqual(first.created, 1)
        session.syncInstalledTools(discovered)

        let updated = ProbeFactory()
        await registry.register(factory: updated)
        let reused = await session.executor.availableTools(session: session)
        XCTAssertEqual((reused.first as? ProbeTool)?.id, tool.id)
        XCTAssertEqual(updated.created, 0)

        await session.reinstallTools(replacing: [updated.name])
        let replaced = try XCTUnwrap(session.tool(named: updated.name) as? ProbeTool)
        XCTAssertNotEqual(replaced.id, tool.id)
        XCTAssertEqual(updated.created, 1)
    }

    func testOnlyPolicyEligibleSessionInstancesOverrideFactory() async throws {
        let registry = ToolCentral()
        let factory = ProbeFactory()
        await registry.register(factory: factory)
        let agent = makeIsolatedAgent(
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: registry
        )
        await agent.ensureReady()
        let custom = ProbeTool(group: "custom")
        let session = AISession(
            id: "factory-override",
            agentMask: agent.buildMask(),
            installedTools: [custom.name: custom]
        )
        session.toolPolicy = .init(allowedGroups: ["custom"])
        let overriding = await session.executor.availableTools(session: session)
        XCTAssertEqual((overriding.first as? ProbeTool)?.id, custom.id)
        XCTAssertEqual(factory.created, 0)

        session.toolPolicy = .init(allowedGroups: [factory.group])
        let fallback = await session.executor.availableTools(session: session)
        let fallbackTool = try XCTUnwrap(fallback.first as? ProbeTool)
        XCTAssertEqual(fallbackTool.group, factory.group)
        XCTAssertNotEqual(fallbackTool.id, custom.id)
        XCTAssertEqual(factory.created, 1)

        let action = ChatAction(toolName: custom.name, arguments: [:], presentation: .init(title: "Probe"))
        XCTAssertTrue(action.isAvailable(in: session))
        let replay = await LLMExecutor.performChatAction(action, session: session)
        XCTAssertEqual(replay, "此入口已不可用")
        XCTAssertEqual(factory.created, 2)

        session.syncInstalledTools(fallback)
        XCTAssertEqual((session.tool(named: factory.name) as? ProbeTool)?.id, fallbackTool.id)

        session.toolPolicy = .init(excludedNames: [factory.name])
        let excluded = await session.executor.availableTools(session: session)
        XCTAssertTrue(excluded.isEmpty)
        XCTAssertEqual(factory.created, 2)
    }
}

private struct ProbeTool: ToolProtocol {
    static let toolName = "factory_probe"
    let id = UUID()
    let name = ProbeTool.toolName
    let description = "Report the current factory probe ID."
    let parameters = Tool.Schema()
    let group: String

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        .text(id.uuidString)
    }

    func chatAction(for arguments: [String: JSONValue]) -> ChatActionPresentation? {
        .init(title: "Probe")
    }
}

private final class ProbeFactory: ToolCentral.ToolFactory, @unchecked Sendable {
    let name = ProbeTool.toolName
    let description = "Create a probe."
    let parameters = Tool.Schema()
    let group = "factory"
    @Locked private(set) var created = 0

    func createInstance() -> any ToolProtocol {
        $created.mutate {
            $0 += 1
        }
        return ProbeTool(group: group)
    }
}

private final class ProbeProvider: ModelProvider, @unchecked Sendable {
    let name = "tool-instance-probe"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "probe-model")]
    let requestTimeout: TimeInterval = 5
    @Locked private(set) var offeredIDs: [UUID] = []

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let ids = tools.compactMap { part -> UUID? in
            guard case .content(let tool) = part else {
                return nil
            }
            return (tool as? ProbeTool)?.id
        }
        $offeredIDs.mutate {
            $0.append(contentsOf: ids)
        }
        let invokedProbe = messages.contains { message in
            message.toolCalls.contains {
                $0.name == ProbeTool.toolName
            }
        }
        return AsyncThrowingStream { continuation in
            if invokedProbe {
                continuation.yield(.textDelta("Finished"))
                continuation.yield(.done(stopReason: .endTurn))
            } else {
                continuation.yield(.toolCall(.init(id: "probe", name: ProbeTool.toolName, arguments: [:])))
                continuation.yield(.done(stopReason: .toolUse))
            }
            continuation.finish()
        }
    }
}
