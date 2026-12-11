import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import AppAgent

final class SessionImageRecallTests: XCTestCase {

    func testContinueAnInterruptedImageTaskKeepsOnlyItsLastReference() throws {
        let first = AIAgentMessage.Attachment.image(jpegData: try makeJPEG())
        let reference = AIAgentMessage.Attachment.image(jpegData: try makeJPEG())
        let original = AIAgentMessage.user("照图做页面", attachments: [first, reference], turnID: 1)
        let resume = AIAgentMessage.user("继续", turnID: 2)
        let messages = [original, resume]
        let session = AISession(id: "resume", turnRecords: [.init(turnID: 1, outcome: .cancelled)])
        let id = LLMExecutor.resumedImageID(in: messages, session: session, turnID: 2)
        XCTAssertEqual(id, reference.id)
        let wire = SimpleContextCompressor.retainingRecentImages(messages, keep: 1, currentTurnID: 2, resumedImageID: id)
        XCTAssertEqual(wire.flatMap(\.attachments), [reference])
        let textOnly = SimpleContextCompressor.retainingRecentImages(messages, keep: 1, currentTurnID: 2, allowsImages: false, resumedImageID: id)
        XCTAssertTrue(textOnly.flatMap(\.attachments).isEmpty)
        XCTAssertNil(LLMExecutor.resumedImageID(in: [original, .user("新的任务", turnID: 2)], session: session, turnID: 2))
    }

    func testSameModelRereadsFirstTurnImage() async throws {
        try await verifyRecall(.sameModel)
    }

    func testSwitchedModelRereadsFirstTurnImage() async throws {
        try await verifyRecall(.switchedModel)
    }

    func testRestoredSessionRereadsFirstTurnImage() async throws {
        try await verifyRecall(.restored)
    }

    private enum Scenario {
        case sameModel
        case switchedModel
        case restored
    }

    private func verifyRecall(_ scenario: Scenario) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let id = UUID().uuidString
        let image = AIAgentMessage.Attachment.image(jpegData: try makeJPEG(), id: id)
        let initial = ImageRecallProvider(modelID: "vision-a", apiProtocol: .anthropicMessages)
        let alternate = ImageRecallProvider(modelID: "vision-b", apiProtocol: .openaiResponses)
        let agentID = UUID().uuidString

        func makeAgent() async -> AIAgent {
            let central = ModelProviderCentral()
            await central.register(name: "first", provider: initial)
            await central.register(name: "second", provider: alternate)
            return AIAgent(
                id: agentID, profile: AIAgentProfile(autoPersist: false),
                toolCentral: ToolCentral(), providerCentral: central, modelPolicy: ModelPolicy(primary: "first/vision-a"),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: FileSessionStorage(directory: directory)
            )
        }

        var owner = await makeAgent()
        var session = try await owner.prepareInitialSession()
        try await complete(session.sendMessage("确认收到即可", attachments: [image]))
        XCTAssertEqual(initial.requests.first?.flatMap(\.attachments), [image])
        let originalID = session.id
        switch scenario {
        case .sameModel:
            break
        case .switchedModel:
            let switched = await session.switchModel(reference: "second/vision-b")
            XCTAssertTrue(switched)
        case .restored:
            try await owner.sessionManager.saveSession(session)
            let previous = session
            owner = await makeAgent()
            session = try await owner.prepareInitialSession()
            XCTAssertFalse(session === previous)
            XCTAssertEqual(session.id, originalID)
        }

        try await complete(session.sendMessage("继续用上一张图"))
        let requests = scenario == .switchedModel ? alternate.requests : Array(initial.requests.dropFirst())
        XCTAssertEqual(requests.count, 2)
        let followup = try XCTUnwrap(requests.first)
        XCTAssertTrue(followup.flatMap(\.attachments).isEmpty)
        XCTAssertTrue(followup.contains { message in
            message.text.contains("attachment_id=\(id)")
        })
        let wire = try XCTUnwrap(requests.last)
        let read = try XCTUnwrap(wire.flatMap(\.content).compactMap { part -> AIAgentMessage.ToolCallResult? in
            if case .toolResult(let result) = part {
                return result
            }
            return nil
        }.last)
        let expectedModel = scenario == .switchedModel ? "vision-b" : "vision-a"
        XCTAssertEqual(session.modelId, expectedModel)
        let encodedWire: Data
        if scenario == .switchedModel {
            encodedWire = try JSONSerialization.data(withJSONObject: OpenAIResponsesMapper.toInput(wire), options: .withoutEscapingSlashes)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            encodedWire = try encoder.encode(AnthropicMapper.toAnthropicMessages(wire))
        }
        let payload = try XCTUnwrap(String(data: encodedWire, encoding: .utf8))
        XCTAssertTrue(payload.contains(try XCTUnwrap(image.image).base64))
        XCTAssertTrue(read.content.contains(id))
        XCTAssertTrue(read.content.contains(image.name))
        XCTAssertFalse(read.isError)
        XCTAssertEqual(read.images, [try XCTUnwrap(image.image)])
        let textView = SimpleContextCompressor.retainingRecentImages(
            wire, keep: 1, currentTurnID: session.currentTurnID, allowsImages: false, sourceMessages: session.messages
        )
        XCTAssertTrue(textView.flatMap(\.content).contains { part in
            guard case .toolResult(let result) = part else {
                return false
            }
            return result.images.isEmpty && result.isError && result.content.contains("当前模型不支持图片")
        })
        let saved = try JSONEncoder().encode(session.messages)
        let encodedMessages = try XCTUnwrap(String(data: saved, encoding: .utf8))
        let encodedImage = try JSONEncoder().encode(try XCTUnwrap(image.image).base64)
        let needle = try XCTUnwrap(String(data: encodedImage, encoding: .utf8))
        XCTAssertEqual(encodedMessages.components(separatedBy: needle).count - 1, 1)
        XCTAssertEqual(owner.session(id: originalID)?.id, originalID)
    }

    func testListAndReadAreScopedToCurrentSession() async throws {
        let first = AIAgentMessage.Attachment.image(jpegData: Data([1]), name: "a.jpg")
        let second = AIAgentMessage.Attachment.image(jpegData: Data([2]), name: "a.jpg")
        let session = AISession(id: "mine")
        session.addUserMessage("", attachments: [first])
        session.addUserMessage("", attachments: [second])
        let tool = SessionTool()
        let list = try await tool.execute(arguments: ["op": .string("read_image")], session: session)
        guard case .json(.object(let page)) = list, let entries = page["images"]?.arrayValue else {
            return XCTFail("Expected the current session's image list")
        }
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(list.stringValue.contains(first.id))
        XCTAssertTrue(list.stringValue.contains(second.id))
        let other = AISession(id: "other")
        for target in [other.id, session.id] {
            let result = try await tool.execute(arguments: [
                "op": .string("read_image"), "attachment_id": .string(first.id), "session_id": .string(target)
            ], session: other)
            guard case .error = result else {
                return XCTFail("A session must only read its own uploads")
            }
        }
    }

    private func complete(_ stream: AsyncStream<AIAgentEvent>) async throws {
        var completed = false
        for await event in stream {
            switch event {
            case .error(let error):
                throw error
            case .completed:
                completed = true
            default:
                break
            }
        }
        XCTAssertTrue(completed)
    }

    private func makeJPEG() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: CGFloat.random(in: 0...1), alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }
}

/// Captures the executor's actual provider input and issues a tool call using the ID in history.
private final class ImageRecallProvider: ModelProvider, @unchecked Sendable {
    let name = "image-recall"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol
    let customHeaders: [String: String] = [:]
    let models: [ModelSpec]
    let requestTimeout: TimeInterval = 5
    @Locked private(set) var requests: [[AIAgentMessage]] = []

    init(modelID: String, apiProtocol: APIProtocol) {
        models = [ModelSpec(id: modelID, inputModalities: ["text", "image"])]
        self.apiProtocol = apiProtocol
    }

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        $requests.mutate { history in
            history.append(messages)
        }
        return AsyncThrowingStream { continuation in
            let marker = "attachment_id="
            let reference = messages.first { message in
                message.text.contains(marker)
            }?.text
            if let reference, let range = reference.range(of: marker), messages.last?.role == .user,
               messages.last?.isGenuineUserInput == true {
                let id = String(reference[range.upperBound...].prefix(while: { character in
                    character != "."
                }))
                continuation.yield(.toolCall(.init(id: "read-upload", name: "session", arguments: [
                    "op": .string("read_image"), "attachment_id": .string(id)
                ])))
                continuation.yield(.done(stopReason: .toolUse))
            } else {
                continuation.yield(.textDelta("收到"))
                continuation.yield(.done(stopReason: .endTurn))
            }
            continuation.finish()
        }
    }
}
