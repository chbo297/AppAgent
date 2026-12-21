import XCTest
@testable import AppAgent

final class AppInboxTests: XCTestCase {
    @MainActor
    func testReopenDeduplicateReadAndBoundMessages() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("one.json")
        let inbox = AppInbox(file: file, capacity: 2)
        let a = AppInboxMessage(title: "a", detail: "first")
        let b = AppInboxMessage(title: "b", detail: "second", action: "open", target: "abc")
        let c = AppInboxMessage(title: "c", detail: "third")
        try inbox.append(a)
        try inbox.append(b)
        try inbox.markRead(b.id)
        try inbox.append(b)
        try inbox.append(c)
        let stored = try AppInbox(file: file).messages()
        XCTAssertEqual(stored.map(\.id), [c.id, b.id])
        XCTAssertFalse(stored[0].read)
        XCTAssertTrue(stored[1].read)
        XCTAssertEqual(stored[1].target, "abc")
        XCTAssertTrue(try AppInbox(file: dir.appendingPathComponent("two.json")).messages().isEmpty)
    }

    func testChoiceIsBoundedAndMayAbstain() async throws {
        for (reply, expected) in [("2", 1), ("0", nil), ("3", nil), ("open", nil)] {
            let central = ModelProviderCentral()
            await central.register(name: "probe", provider: SuggestionProvider(reply: reply))
            let agent = AIAgent(id: "suggestion", profile: AIAgentProfile(autoPersist: false, registerBuiltInTools: false),
                                providerCentral: central, modelPolicy: ModelPolicy(primary: "probe/test", fallbacks: []),
                                memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
            let result = try await agent.chooseSuggestion(facts: ["one", "two"])
            XCTAssertEqual(result, expected)
            let contextual = try await agent.chooseSuggestion(facts: ["one", "two"], context: ["page.current": "details"])
            XCTAssertEqual(contextual, expected)
        }
    }
}

private struct SuggestionProvider: ModelProvider {
    let reply: String
    let name = "probe"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "test")]
    let requestTimeout: TimeInterval = 5

    func streamCompletion(messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
                          tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        XCTAssertEqual(messages.count, 1)
        if let text = messages.first?.text, text.contains("options") {
            XCTAssertTrue(text.contains("page.current") && text.contains("details"))
        }
        XCTAssertTrue(tools.isEmpty && system.isEmpty)
        return AsyncThrowingStream { continuation in
            continuation.yield(.textDelta(reply))
            continuation.yield(.done(stopReason: .endTurn))
            continuation.finish()
        }
    }
}
