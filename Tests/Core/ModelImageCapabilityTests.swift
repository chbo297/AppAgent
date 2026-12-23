import XCTest
import ImageIO
@testable import AppAgent

private final class VisionFixture: ModelProvider, @unchecked Sendable {
    let name = "appagent-openai-responses"
    let baseURL = "https://\(UUID().uuidString).invalid/v1"
    let apiKey = "fixture"
    let apiProtocol = APIProtocol.openaiResponses
    let customHeaders: [String: String] = [:]
    let models = ["default", "first", "second"].map {
        ModelSpec(id: $0)
    }
    let requestTimeout: TimeInterval = 2
    @Locked var requests: [(id: String, messages: [AIAgentMessage], tools: Int)] = []
    enum Reply {
        case code(String), reject, tool, text(String), capture, limited
    }
    let replies: [Reply]

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func streamCompletion(messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
                          tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String)
        -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let index = $requests.mutate { values in
            values.append((modelId, messages, tools.count))
            return values.count - 1
        }
        return AsyncThrowingStream { stream in
            guard replies.indices.contains(index) else {
                XCTFail("Unexpected request \(index)")
                stream.finish()
                return
            }
            switch replies[index] {
            case .reject:
                stream.finish(throwing: ModelError.httpError(statusCode: 400, body: "Model does not support image input"))
                return
            case .limited:
                stream.finish(throwing: ModelError.httpError(statusCode: 429, body: "Too many requests"))
                return
            case .capture:
                stream.yield(.toolCall(.init(id: "one", name: "screenshot", arguments: [:])))
            case .code(let value):
                stream.yield(.toolCall(.init(id: "probe", name: "confirm_connection", arguments: ["code": .string(value)])))
            case .tool:
                stream.yield(.toolCall(.init(id: "probe", name: "confirm_connection", arguments: [:])))
            case .text(let value):
                stream.yield(.textDelta(value))
                stream.yield(.done(stopReason: .endTurn))
                stream.finish()
                return
            }
            stream.yield(.done(stopReason: .toolUse))
            stream.finish()
        }
    }
}

private struct VisionCapture: ToolProtocol {
    let name = "screenshot"
    let description = "Test capture"
    let parameters = Tool.Schema()
    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        .image(.init(data: Data([1, 2]), mediaType: "image/jpeg", caption: "Captured"))
    }
}

final class ModelImageCapabilityTests: XCTestCase {
    private let key = AppAgentModelCandidate(modelId: "first", apiProtocol: .openaiResponses)

    func testCatalogPreservesProtocolIdentityAndOnlyExplicitInputDeclarations() throws {
        let data = Data(#"{"data":[{"id":"first","input_modalities":["text","image"]},{"id":"other","architecture":{"input_modalities":["text"]}},{"id":"vision","output_modalities":["image"]}]}"#.utf8)
        let catalog = try AppAgentModelDiscovery.parseCatalog(from: data, api: .openaiResponses)
        XCTAssertEqual(catalog.map(\.declaredImageInput), [true, false, nil])
        XCTAssertEqual(Set([key] + catalog).count, 3)
        XCTAssertNotEqual(catalog[0], .init(modelId: "first", apiProtocol: .anthropicMessages))
    }

    func testCombinedProbeUsesTwoCallsAndOnlyPixelsContainCode() async throws {
        let provider = VisionFixture([.text("OK"), .code("3486")])
        let result = await AppAgentModelDiscovery.measure(candidate: key, provider: provider, timeout: 2, challengeCode: "3486")
        XCTAssertEqual(result.imageCheck, .verified)
        guard case .verified = result.toolCheck else {
            return XCTFail("Missing tool result")
        }
        XCTAssertEqual(provider.requests.map(\.tools), [0, 1])
        XCTAssertTrue(wireImages(provider.requests[0].messages).isEmpty)
        let request = provider.requests[1].messages
        XCTAssertFalse(request[0].text.contains("3486"))
        let image = try XCTUnwrap(wireImages(request).first)
        let bytes = try XCTUnwrap(Data(base64Encoded: image.base64))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 224)
        XCTAssertLessThan(bytes.count, 8192)
        XCTAssertNotEqual(ModelImageChallenge(code: "1122")?.attachment.image, image)
    }

    func testRejectOnlyRetestsToolAndIgnoredImageDoesNotPass() async {
        let refused = VisionFixture([.text("OK"), .reject, .tool])
        let result = await AppAgentModelDiscovery.measure(candidate: key, provider: refused, timeout: 2)
        XCTAssertTrue(result.isAvailable)
        XCTAssertEqual(result.imageCheck, .unsupported)
        XCTAssertEqual(refused.requests.map {
            wireImages($0.messages).count
        }, [0, 1, 0])
        guard case .verified = result.toolCheck else {
            return XCTFail("Text-only tool should remain available")
        }
        let ignored = VisionFixture([.text("OK"), .code("9999")])
        let mismatch = await AppAgentModelDiscovery.measure(candidate: key, provider: ignored, timeout: 2, challengeCode: "3486")
        XCTAssertEqual(mismatch.imageCheck, .unconfirmed)
        let limited = VisionFixture([.text("OK"), .limited])
        let failed = await AppAgentModelDiscovery.measure(candidate: key, provider: limited, timeout: 2)
        XCTAssertEqual(failed.imageCheck, .unconfirmed)
        XCTAssertEqual(limited.requests.count, 2)
    }

    func testSeparateChecksAndDeclaredTextOnly() async {
        let provider = VisionFixture([.text("OK"), .text("no"), .tool, .text("3486")])
        let result = await AppAgentModelDiscovery.measure(candidate: key, provider: provider, timeout: 2, challengeCode: "3486")
        XCTAssertEqual(result.imageCheck, .verified)
        XCTAssertTrue(result.imageOnly)
        XCTAssertEqual(provider.requests.map(\.tools), [0, 1, 1, 0])
        var textOnly = key
        textOnly.declaredImageInput = false
        let text = VisionFixture([.text("OK"), .tool])
        _ = await AppAgentModelDiscovery.measure(candidate: textOnly, provider: text, timeout: 2)
        XCTAssertTrue(wireImages(text.requests.flatMap(\.messages)).isEmpty)
    }

    func testCacheExpiryAndIsolation() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        let cache = AppAgentModelProbeCache(owner: "test", defaults: defaults)
        var snapshot = ModelProbeSnapshot()
        snapshot.catalog = [key]
        snapshot.results[key] = .init(candidate: key, isAvailable: true, toolCheck: .verified, imageCheck: .verified)
        cache.save(snapshot, endpoint: "fixture", signature: Data([1]))
        XCTAssertNil(cache.load(endpoint: "fixture", signature: Data([2])))
        var stored = try XCTUnwrap(cache.load(endpoint: "fixture", signature: Data([1]))?.results[key])
        XCTAssertEqual(stored.currentImageCheck, .verified)
        stored.checkedAt = .distantPast
        XCTAssertEqual(stored.currentImageCheck, .untested)
    }

    @MainActor
    func testUnknownModelUsesSyntheticPixelsOnlyAndReusesRejectionWithoutCatalog() async throws {
        let provider = VisionFixture([.text("OK"), .reject, .tool])
        let central = ModelProviderCentral()
        await central.register(name: provider.name, provider: provider)
        let agent = AIAgent(id: UUID().uuidString, profile: .init(autoPersist: false, registerBuiltInTools: false),
                            providerCentral: central, modelPolicy: .init(primary: provider.name + "/first"),
                            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession(title: "Legacy")
        let original = AIAgentMessage.Attachment.image(jpegData: Data([9, 8, 7]))
        for _ in 0..<2 {
            var errors = 0
            for await event in session.sendMessage("private user data", attachments: [original]) {
                if case .error = event {
                    errors += 1
                }
            }
            XCTAssertEqual(errors, 1)
        }
        let sent = provider.requests.flatMap(\.messages)
        XCTAssertEqual(provider.requests.count, 3)
        XCTAssertEqual(wireImages(sent).count, 1)
        XCTAssertNotEqual(wireImages(sent).first, original.image)
        XCTAssertFalse(sent.contains {
            $0.text.contains("private user data")
        })
        let settings = ResolvedModel(modelId: "first", provider: provider).probeSettings
        XCTAssertEqual(agent.modelProbes.restore(settings)?.results[key]?.imageCheck, .unsupported)
        var changed = settings
        changed.apiKey = "another"
        XCTAssertNil(agent.modelProbes.restore(changed))
    }

    @MainActor
    func testRoutingSkipsDisabledUnavailableAndIncompatibleModels() async throws {
        let provider = VisionFixture([])
        let central = ModelProviderCentral()
        await central.register(name: provider.name, provider: provider)
        let current = ResolvedModel(modelId: "default", provider: provider)
        let agent = AIAgent(id: UUID().uuidString, profile: .init(autoPersist: false, registerBuiltInTools: false),
                            providerCentral: central, modelPolicy: .init(primary: current.reference,
                                fallbacks: [provider.name + "/first"]),
                            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
        let settings = current.probeSettings
        let catalog = provider.models.map { spec in
            var candidate = AppAgentModelCandidate(modelId: spec.id, apiProtocol: provider.apiProtocol)
            candidate.declaredImageInput = true
            return candidate
        }
        agent.modelProbes.updateCatalog(catalog, settings: settings, saved: false)
        agent.modelProbes.record(.init(candidate: current.probeCandidate, isAvailable: false), settings: settings)
        var standalone = AppAgentModelAvailability(candidate: key, isAvailable: true, imageCheck: .verified)
        standalone.imageOnly = true
        agent.modelProbes.record(standalone, settings: settings)
        let withTools = await ModelImageSupport.choose(current: current, agent: agent, excluding: [], withTools: true)
        XCTAssertNil(withTools)
        let plain = await ModelImageSupport.choose(current: current, agent: agent, excluding: [], withTools: false)
        XCTAssertEqual(plain?.modelId, "first")
        XCTAssertTrue(provider.requests.isEmpty)
    }

    @MainActor
    func testScreenshotsAndAttachmentsTemporarilyRouteWithoutReplayingTools() async throws {
        let provider = VisionFixture([.capture, .reject, .text("seen"), .text("text"), .text("attachment")])
        let central = ModelProviderCentral()
        await central.register(name: provider.name, provider: provider)
        let tools = ToolCentral()
        await tools.register(VisionCapture())
        var profile = AIAgentProfile(autoPersist: false, registerBuiltInTools: false)
        profile.executionPolicy.defersHistoricalScreenshots = true
        let refs = provider.models.map {
            provider.name + "/" + $0.id
        }
        let agent = AIAgent(id: UUID().uuidString, profile: profile, toolCentral: tools, providerCentral: central,
                            modelPolicy: .init(primary: refs[0], fallbacks: Array(refs.dropFirst())),
                            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
        let settings = ResolvedModel(modelId: "default", provider: provider).probeSettings
        let catalog = provider.models.map {
            AppAgentModelCandidate(modelId: $0.id, apiProtocol: provider.apiProtocol)
        }
        agent.modelProbes.updateCatalog(catalog, settings: settings, saved: false)
        for candidate in catalog {
            agent.modelProbes.record(.init(candidate: candidate, isAvailable: true, toolCheck: .verified,
                                           imageCheck: candidate == catalog.first ? .unsupported : .verified), settings: settings)
        }
        let session = await agent.createSession(title: "Vision")
        for prompt in ["capture", "plain", "attachment"] {
            let images: [AIAgentMessage.Attachment] = prompt == "attachment" ? [.image(jpegData: Data([3]))] : []
            for await event in session.sendMessage(prompt, attachments: images) {
                if case .error(let error) = event {
                    throw error
                }
            }
        }
        XCTAssertEqual(provider.requests.map(\.id), ["default", "first", "second", "default", "second"])
        XCTAssertEqual(provider.requests.map {
            wireImages($0.messages).count
        }, [0, 1, 1, 0, 1])
        XCTAssertEqual(session.messages.flatMap(\.toolCalls).count, 1)
        XCTAssertEqual(agent.modelProbes.restore(settings)?.results[key]?.imageCheck, .unsupported)
    }
}
