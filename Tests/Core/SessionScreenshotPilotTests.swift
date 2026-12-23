import XCTest
@testable import AppAgent

final class SessionScreenshotPilotTests: XCTestCase {
    func testRejectedImageRetriesTextOnlyWithoutRepeatingToolAndPreservesAttribution() async throws {
        let provider = ScreenshotPilotProvider(rejectImages: true)
        let (agent, session) = await makeScreenshotPilotSession(provider: provider)
        defer {
            withExtendedLifetime(agent) {
            }
        }
        try await complete(session.sendMessage("capture"))
        try await complete(session.sendMessage("capture"))
        let counts = provider.requests.map {
            wireImages($0).count
        }
        XCTAssertEqual(counts, [0, 1, 0, 0, 0])
        let history = try JSONDecoder().decode([AIAgentMessage].self, from: JSONEncoder().encode(session.messages))
        let calls = history.filter {
            !$0.toolCalls.isEmpty
        }
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(wireImages(history).count, 2)
        XCTAssertTrue(calls.allSatisfy {
            $0.originatingModelRef == "screenshot-pilot/fixture"
        })
        XCTAssertEqual(Set(calls.compactMap(\.originatingRequestID)).count, 2)
        XCTAssertTrue(provider.requests.joined().allSatisfy {
            $0.originatingModelRef == nil && $0.originatingRequestID == nil
        })
        let other = ScreenshotPilotProvider()
        XCTAssertTrue(ModelImageSupport.allowsImages(ResolvedModel(modelId: "fixture", provider: other)))
        XCTAssertTrue(ModelImageSupport.allowsImages(ResolvedModel(modelId: "other", provider: provider)))
    }

    func testExplicitImageKeepsVisionFallbackAfterRejection() async throws {
        let primary = ScreenshotPilotProvider(rejectImages: true)
        let backup = ScreenshotPilotProvider()
        let providers = ModelProviderCentral()
        await providers.register(name: "primary", provider: primary)
        await providers.register(name: "backup", provider: backup)
        let agent = AIAgent(
            id: "image-fallback", profile: .init(autoPersist: false, registerBuiltInTools: false),
            providerCentral: providers, modelPolicy: .init(primary: "primary/fixture", fallbacks: ["backup/fixture"]),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession(title: "Explicit image")
        let previous = AIAgentMessage.Attachment.image(jpegData: Data([4, 5]), id: "old")
        session.updateMessages([.user("Earlier", attachments: [previous], turnID: 1), .assistant("ok", turnID: 1)])
        let attachment = AIAgentMessage.Attachment.image(jpegData: Data([1, 2, 3]), id: "image")
        try await complete(session.sendMessage("Describe this", attachments: [attachment]))
        XCTAssertEqual(primary.requests.count, 1)
        XCTAssertFalse(backup.requests.isEmpty)
        for request in backup.requests {
            XCTAssertEqual(wireImages(request), [try XCTUnwrap(attachment.image)])
        }
        XCTAssertEqual(session.messages.last?.originatingModelRef, "backup/fixture")
        withExtendedLifetime(agent) {
        }
    }

    func testExplicitInputSupportAndMalformedImageAreDistinct() throws {
        let settings = AppAgentEndpointSettings(baseURL: "https://example.invalid", apiKey: "fixture",
            enabledModels: [.init(modelId: "text", apiProtocol: .openaiCompletions, inputModalities: ["text"])])
        let restored = try JSONDecoder().decode(AppAgentEndpointSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(try XCTUnwrap(restored.makeProviders().first?.provider.models.first).allowsImageInput)
        let route = ResolvedModel(modelId: "fixture", provider: ScreenshotPilotProvider())
        let error = ErrorClassifier.classify(ModelError.httpError(statusCode: 400, body: "invalid image_url data"))
        XCTAssertFalse(ModelImageSupport.recordRejection(error, model: route, messages: screenshotHistory(ScreenshotPilotTool.image)))
        XCTAssertTrue(ModelImageSupport.allowsImages(route))
    }

    func testRestoredScreenshotsAreReferencedAndReadWithoutCopyingBytes() async throws {
        let provider = ScreenshotPilotProvider()
        let history = screenshotHistory(
            .init(data: Data([1, 2, 3]), mediaType: "image/jpeg"),
            .init(data: Data([4, 5, 6]), mediaType: "image/jpeg")
        )
        let originals = SessionScreenshots(history).ordered
        XCTAssertEqual(originals.count, 2)
        // Both captures used the same provider-supplied call ID.
        XCTAssertNotEqual(originals.first?.id, originals.last?.id)
        let restored = try JSONDecoder().decode(
            [AIAgentMessage].self, from: JSONEncoder().encode(history)
        )
        let (agent, session) = await makeScreenshotPilotSession(provider: provider, history: restored)
        defer {
            withExtendedLifetime(agent) {
            }
        }

        try await complete(session.sendMessage("ordinary"))
        let ordinary = try XCTUnwrap(provider.requests.last)
        XCTAssertTrue(wireImages(ordinary).isEmpty)
        for capture in originals {
            XCTAssertTrue(ordinary.flatMap(\.content).contains { part in
                if case .toolResult(let result) = part {
                    return result.content.contains("screenshot_id=\(capture.id)")
                }
                return false
            })
        }
        let selected = try XCTUnwrap(originals.first)
        try await complete(session.sendMessage("Look at \(selected.id)."))
        XCTAssertEqual(wireImages(try XCTUnwrap(provider.requests.last)), [selected.image])
        try await complete(session.sendMessage("Ignore \(selected.id)."))
        XCTAssertTrue(wireImages(try XCTUnwrap(provider.requests.last)).isEmpty)
        try await complete(session.sendMessage("Look at the report that mentions \(selected.id)."))
        XCTAssertTrue(wireImages(try XCTUnwrap(provider.requests.last)).isEmpty)
        try await complete(session.sendMessage("上一张截图上有什么？"))
        XCTAssertEqual(wireImages(try XCTUnwrap(provider.requests.last)), [try XCTUnwrap(originals.last).image])
        XCTAssertTrue(session.messages.flatMap(\.attachments).isEmpty)

        try await complete(session.sendMessage("reread"))
        XCTAssertTrue(wireImages(try XCTUnwrap(provider.requests.dropLast().last)).isEmpty)
        XCTAssertEqual(wireImages(try XCTUnwrap(provider.requests.last)), [selected.image])
        let persisted = session.messages.flatMap(\.content).compactMap { part -> AIAgentMessage.ToolCallResult? in
            guard case .toolResult(let result) = part, result.sourceScreenshotID != nil else {
                return nil
            }
            return result
        }
        XCTAssertEqual(persisted.map(\.sourceScreenshotID), [selected.id])
        XCTAssertEqual(persisted.map(\.images.count), [0])
        try await complete(session.sendMessage("ordinary again"))
        XCTAssertTrue(wireImages(try XCTUnwrap(provider.requests.last)).isEmpty)
    }

    func testCurrentCaptureStaysInlineAndOnlyItsSessionCanRereadIt() async throws {
        let provider = ScreenshotPilotProvider()
        let (agent, session) = await makeScreenshotPilotSession(provider: provider)
        defer {
            withExtendedLifetime(agent) {
            }
        }
        try await complete(session.sendMessage("capture"))
        XCTAssertEqual(wireImages(try XCTUnwrap(provider.requests.last)), [ScreenshotPilotTool.image])
        let capture = try XCTUnwrap(SessionScreenshots(session.messages).ordered.first)
        let foreign = AISession(id: "foreign")
        let tool = SessionTool()
        let wrongSession = try await tool.execute(arguments: capture.readArguments, session: foreign)
        guard case .error = wrongSession else {
            return XCTFail("A foreign session cannot read this screenshot")
        }
        let explicitForeign = try await tool.execute(
            arguments: capture.readArguments.merging(["session_id": .string(foreign.id)]) { _, right in
                right
            },
            session: session
        )
        guard case .error = explicitForeign else {
            return XCTFail("A target session ID cannot change the reading scope")
        }
        let list = try await tool.execute(arguments: ["op": .string("read_image")], session: session)
        XCTAssertTrue(list.stringValue.contains(capture.id))
        XCTAssertTrue(list.stringValue.contains("captured_at_unix"))
    }

    func testDirectSelectionChecksHostGateAndTextModelCapability() async throws {
        let history = screenshotHistory(ScreenshotPilotTool.image)
        let capture = try XCTUnwrap(SessionScreenshots(history).ordered.first)
        for (vision, gate) in [(true, ScreenshotDenyGate()), (false, nil)] {
            let provider = ScreenshotPilotProvider(vision: vision)
            let (agent, session) = await makeScreenshotPilotSession(provider: provider, history: history, gate: gate)
            defer {
                withExtendedLifetime(agent) {
                }
            }
            try await complete(session.sendMessage("Look at \(capture.id)."))
            let request = try XCTUnwrap(provider.requests.first)
            XCTAssertTrue(wireImages(request).isEmpty)
            XCTAssertEqual(request.contains {
                $0.text.contains("当前模型不支持图片")
            }, !vision)
        }
    }

    func testLegacyPolicyKeepsBaselineAndPilotOptInSurvivesEncoding() throws {
        let legacy = try JSONDecoder().decode(AIAgentExecutionPolicy.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.defersHistoricalScreenshots)
        var enabled = legacy
        enabled.defersHistoricalScreenshots = true
        let data = try JSONEncoder().encode(enabled)
        XCTAssertTrue(try JSONDecoder().decode(AIAgentExecutionPolicy.self, from: data).defersHistoricalScreenshots)
    }

    private func complete(_ stream: AsyncStream<AIAgentEvent>) async throws {
        var completed = false
        for await event in stream {
            switch event {
            case .completed: completed = true
            case .error(let error): throw error
            default: break
            }
        }
        XCTAssertTrue(completed)
    }
}

private struct ScreenshotDenyGate: ToolExecutionGate {
    func rejection(for tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession) async -> String? {
        arguments["screenshot_id"] == nil ? nil : "Historical screenshot denied"
    }
}

private final class ScreenshotPilotProvider: ModelProvider, @unchecked Sendable {
    let name = "screenshot-fixture"
    let apiKey = ""
    let baseURL = "https://\(UUID().uuidString).invalid"
    let rejectImages: Bool
    let customHeaders: [String: String] = [:]
    let apiProtocol: APIProtocol = .openaiResponses
    let requestTimeout: TimeInterval = 5
    let models: [ModelSpec]
    @Locked private(set) var requests: [[AIAgentMessage]] = []

    init(vision: Bool = true, rejectImages: Bool = false) {
        self.rejectImages = rejectImages
        models = [.init(id: "fixture", inputModalities: vision ? ["text", "image"] : ["text"])]
    }

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        $requests.mutate {
            $0.append(messages)
        }
        return AsyncThrowingStream { continuation in
            if rejectImages && !wireImages(messages).isEmpty {
                continuation.finish(throwing: ModelError.httpError(
                    statusCode: 400, body: "Invalid content type. image_url is only supported by certain models"))
                return
            }
            let request = messages.last(where: \.isGenuineUserInput)
            var nextCall: AIAgentMessage.ToolCall?
            if messages.last(where: {
                $0.messageType != .context
            })?.id == request?.id {
                if request?.text == "capture" {
                    nextCall = .init(id: "new-shot", name: "screenshot", arguments: [:])
                } else if request?.text == "reread",
                          let reference = messages.flatMap(\.content).compactMap({ part -> String? in
                              guard case .toolResult(let result) = part else {
                                  return nil
                              }
                              return result.content.split(separator: " ").first {
                                  $0.hasPrefix("screenshot_id=")
                              }
                                  .map {
                                      String($0.dropFirst("screenshot_id=".count).dropLast())
                                  }
                          }).first {
                    nextCall = .init(id: "reread-shot", name: "session", arguments: [
                        "op": .string("read_image"), "screenshot_id": .string(reference)
                    ])
                }
            }
            if let nextCall {
                continuation.yield(.toolCall(nextCall))
                continuation.yield(.done(stopReason: .toolUse))
            } else {
                continuation.yield(.textDelta("ok"))
                continuation.yield(.done(stopReason: .endTurn))
            }
            continuation.finish()
        }
    }
}

private struct ScreenshotPilotTool: ToolProtocol {
    static let image = AIAgentMessage.ImageAttachment(data: Data([7, 8, 9]), mediaType: "image/jpeg")
    let name = "screenshot"
    let description = "Screenshot fixture"
    let parameters = Tool.Schema(properties: [:], required: [])

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        .image(.init(data: Data([7, 8, 9]), mediaType: "image/jpeg", caption: "Captured"))
    }
}

func makeScreenshotPilotSession(
    provider: any ModelProvider, history: [AIAgentMessage] = [], enabled: Bool = true,
    gate: (any ToolExecutionGate)? = nil
) async -> (AIAgent, AISession) {
    let providers = ModelProviderCentral()
    await providers.register(name: "screenshot-pilot", provider: provider)
    let tools = ToolCentral()
    await tools.register(SessionTool())
    await tools.register(ScreenshotPilotTool())
    var profile = AIAgentProfile(maxIterations: 5, autoPersist: false, toolExecutionGate: gate, registerBuiltInTools: false)
    profile.executionPolicy.defersHistoricalScreenshots = enabled
    let agent = AIAgent(
        id: "screenshot-pilot-\(UUID().uuidString)", profile: profile, toolCentral: tools, providerCentral: providers,
        modelPolicy: .init(primary: "screenshot-pilot/\(provider.models[0].id)"),
        memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
    )
    let session = await agent.createSession(title: "Screenshot pilot")
    session.updateMessages(history)
    return (agent, session)
}

func screenshotHistory(_ images: AIAgentMessage.ImageAttachment...) -> [AIAgentMessage] {
    images.enumerated().flatMap { index, image -> [AIAgentMessage] in
        let turn = index + 1
        return [
            .user("Capture the display.", turnID: turn),
            .init(role: .assistant, content: [
                .toolUse(.init(id: "capture", name: "screenshot", arguments: [:]))
            ], turnID: turn),
            .init(role: .user, content: [
                .toolResult(.init(toolCallId: "capture", content: "Screenshot captured", images: [image]))
            ], turnID: turn),
            .assistant("Captured. The reference note is TEXT-OK.", turnID: turn)
        ]
    }
}

func wireImages(_ messages: [AIAgentMessage]) -> [AIAgentMessage.ImageAttachment] {
    messages.flatMap(\.content).flatMap { part -> [AIAgentMessage.ImageAttachment] in
        switch part {
        case .toolResult(let result): return result.images
        case .attachment(let attachment): return attachment.image.map {
            [$0]
        } ?? []
        default: return []
        }
    }
}
