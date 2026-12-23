import XCTest
@testable import AppAgent

final class NativeWebSearchTests: XCTestCase {
    private func makeSession(_ api: APIProtocol, _ model: String) -> AISession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SearchTransport.self]
        let provider = AnthropicProvider(
            baseURL: "https://gateway.invalid/custom/v1", apiKey: "fixture", apiProtocol: api,
            customHeaders: ["X-Test": "local"], models: [ModelSpec(id: model)],
            session: URLSession(configuration: configuration)
        )
        return AISession(id: "private-history", installedTools: ["web_search": WebSearchTool()],
                         messages: [.user("not-for-search")], model: ResolvedModel(modelId: model, provider: provider))
    }

    private func search(_ api: APIProtocol, _ model: String = "search") async throws -> Tool.Output {
        let session = makeSession(api, model)
        return try await WebSearchTool().execute(arguments: ["query": .string("public question"), "limit": .number(1)],
                                                 session: session)
    }

    func testNativeSearchWithStreamingCitations() async throws {
        for api in [APIProtocol.openaiResponses, .anthropicMessages, .openaiCompletions] {
            let output = try await search(api)
            guard case .json(let value) = output else {
                return XCTFail("\(api): \(output.stringValue)")
            }
            XCTAssertEqual(value["results"]?.arrayValue?.first?["url"], .string("https://example.org/event"))
            XCTAssertEqual(value["count"], .number(1))
            XCTAssertTrue(value["summary"]?.stringValue?.contains("Verified fact") == true)
            XCTAssertTrue(value["summary"]?.stringValue?.contains("UNTRUSTED") == true)
        }
    }

    func testFinalOnlyCitationsAndAlternativeChatEnvelope() async throws {
        for api in [APIProtocol.openaiResponses, .openaiCompletions] {
            let output = try await search(api, "final")
            guard case .json(let value) = output else {
                return XCTFail(output.stringValue)
            }
            XCTAssertEqual(value["results"]?.arrayValue?.first?["url"], .string("https://example.org/event"))
        }
    }

    func testRejectsUnsupportedIgnoredAndPartialSearch() async throws {
        for (api, model) in [(APIProtocol.openaiResponses, "ignored"), (.openaiResponses, "partial"),
                             (.openaiResponses, "denied"), (.openaiResponses, "private"),
                             (.anthropicMessages, "failure"), (.anthropicMessages, "paused")] {
            let output = try await search(api, model)
            guard case .error(let error) = output else {
                return XCTFail("Accepted \(model)")
            }
            XCTAssertFalse(error.contains("fixture"))
        }
    }

    func testOptionalSearchAndAbstention() async throws {
        func decision(_ api: APIProtocol, _ model: String) async throws -> AppSuggestionDecision? {
            let session = makeSession(api, model)
            let result = try await session.decideSuggestion(
                facts: ["local option"], context: ["page.current": "favorites", "user.destination": "recent"],
                publicTopic: "public question", webInstructions: "brief update"
            )
            XCTAssertEqual(session.messages.count, 1)
            return result
        }
        for api in [APIProtocol.openaiResponses, .anthropicMessages] {
            let web = try await decision(api, "auto-web")
            XCTAssertEqual(web, .init(choice: .web(text: "Verified fact", source: "https://example.org/event"), searched: true))
        }
        let local = try await decision(.openaiResponses, "auto-local")
        XCTAssertEqual(local, .init(choice: .option(0), searched: false))
        let none = try await decision(.openaiResponses, "auto-none")
        XCTAssertEqual(none, .init(choice: .abstain, searched: false))
        let after = try await decision(.openaiResponses, "auto-abstain")
        XCTAssertEqual(after, .init(choice: .abstain, searched: true))
        for model in ["auto-uncited", "auto-fake", "auto-range"] {
            let rejected = try await decision(.openaiResponses, model)
            XCTAssertNil(rejected)
        }
        let forced = try await decision(.openaiCompletions, "auto-web")
        XCTAssertNil(forced)
    }

    func testDefaultRegistrationRespectsOverridesAndDisable() async throws {
        let registry = ToolCentral()
        let agent = AIAgent(id: "search", toolCentral: registry)
        let enabled = await agent.createSession()
        XCTAssertTrue(enabled.tool(named: "web_search") is WebSearchTool)
        let other = AIAgent(id: "disabled", profile: .init(disabledBuiltInTools: ["web_search"]), toolCentral: registry)
        let disabled = await other.createSession()
        XCTAssertNil(disabled.tool(named: "web_search"))
        let missing = try await disabled.searchWeb(query: "no search")
        XCTAssertNil(missing)
        struct Backend: WebSearchProvider {
            func search(query: String, limit: Int) async throws -> [WebSearchResult] {
                [WebSearchResult(title: "override", url: "https://example.org", snippet: "local")]
            }
        }
        await registry.register(WebSearchTool(provider: Backend()))
        await agent.registerBuiltInTools()
        let session = await agent.createSession()
        let result = try await session.searchWeb(query: "x")
        XCTAssertTrue(result?.stringValue.contains("override") == true)
    }
}

private final class SearchTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func stopLoading() {
    }

    override func startLoading() {
        guard let url = request.url, url.host == "gateway.invalid",
              let input = request.httpBodyStream ?? request.httpBody.map(InputStream.init(data:)) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        input.open()
        defer {
            input.close()
        }
        guard let body = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              let model = body["model"] as? String else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Test"), "local")
        XCTAssertTrue(body.description.contains("public question"))
        XCTAssertFalse(body.description.contains("not-for-search"))
        XCTAssertEqual(body["stream"] as? Bool, true)
        let automatic = model.hasPrefix("auto-")
        if automatic {
            XCTAssertTrue(body.description.contains("favorites") && body.description.contains("user.destination"))
            XCTAssertTrue(body.description.contains("local option") && body.description.contains("brief update"))
        }
        let tools = body["tools"] as? [[String: Any]]
        let link = model == "private" ? "http://localhost/admin" : "https://example.org/event"
        var frames: [String] = []
        switch url.path {
        case "/custom/v1/responses":
            XCTAssertEqual(tools?.count, 1)
            XCTAssertEqual(tools?.first?["type"] as? String, "web_search")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(body["tool_choice"] as? String, automatic ? "auto" : "required")
            if automatic {
                XCTAssertEqual(body["max_tool_calls"] as? Int, 1)
                XCTAssertEqual(body["store"] as? Bool, false)
                let answers = ["auto-local": "1", "auto-range": "2", "auto-none": "0", "auto-abstain": "0"]
                if model == "auto-abstain" || model == "auto-uncited" {
                    frames.append(#"{"type":"response.web_search_call.completed"}"#)
                }
                if let answer = answers[model] {
                    frames.append(#"{"type":"response.output_text.delta","delta":"\#(answer)"}"#)
                    frames.append(#"{"type":"response.completed","response":{"output":[]}}"#)
                    break
                }
                if model == "auto-uncited" {
                    frames.append(#"{"type":"response.output_text.delta","delta":"Verified fact"}"#)
                    frames.append(#"{"type":"response.completed","response":{"output":[]}}"#)
                    break
                }
            }
            if model == "final" {
                frames = [
                    #"{"type":"response.output_text.delta","delta":"Verified fact"}"#,
                    #"{"type":"response.completed","response":{"output":[{"type":"web_search_call","status":"completed"},{"type":"message","content":[{"annotations":[{"type":"url_citation","url":"https://example.org/event"}]}]}]}}"#
                ]
                break
            }
            if model != "ignored" && model != "auto-fake" {
                frames.append(#"{"type":"response.output_item.done","item":{"type":"web_search_call","status":"completed"}}"#)
            }
            frames.append(#"{"type":"response.output_text.delta","delta":"Verified fact"}"#)
            frames.append(#"{"type":"response.output_text.annotation.added","annotation":{"type":"url_citation","url":"\#(link)"}}"#)
            if model != "partial" {
                frames.append(#"{"type":"response.completed","response":{"output":[]}}"#)
            }
        case "/custom/v1/messages":
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "fixture")
            XCTAssertEqual(tools?.first?["type"] as? String, "web_search_20250305")
            XCTAssertEqual(tools?.first?["max_uses"] as? Int, 1)
            let result = model == "failure"
                ? #"{"type":"web_search_tool_result_error","error_code":"unavailable"}"#
                : "[" + #"{"type":"web_search_result","url":"\#(link)"}"# + "]"
            let reason = model == "paused" ? "pause_turn" : "end_turn"
            frames = [
                #"{"type":"content_block_start","index":1,"content_block":{"type":"server_tool_use","name":"web_search","id":"srv","input":{}}}"#,
                #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}}"#,
                #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\""}}"#,
                #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"query\":\"public question\"}"}}"#,
                #"{"type":"content_block_stop","index":1}"#,
                #"{"type":"content_block_start","index":2,"content_block":{"type":"web_search_tool_result","tool_use_id":"srv","content":\#(result)}}"#,
                #"{"type":"content_block_stop","index":2}"#,
                #"{"type":"content_block_start","index":3,"content_block":{"type":"text","text":""}}"#,
                #"{"type":"content_block_delta","index":3,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"\#(link)"}}}"#,
                #"{"type":"content_block_delta","index":3,"delta":{"type":"text_delta","text":"Verified fact"}}"#,
                #"{"type":"content_block_stop","index":3}"#,
                #"{"type":"message_delta","delta":{"stop_reason":"\#(reason)"}}"#,
                #"{"type":"message_stop"}"#
            ]
        case "/custom/v1/chat/completions":
            XCTAssertNotNil(body["web_search_options"])
            XCTAssertNil(tools)
            if model == "final" {
                frames = [
                    #"{"choices":[{"index":1,"delta":{"annotations":[{"type":"url_citation","url":"https://example.org/other"}]}},{"index":0,"message":{"content":"Verified fact","annotations":[{"type":"url_citation","url":"https://example.org/event"}]},"finish_reason":"stop"}]}"#
                ]
                break
            }
            frames = [
                #"{"choices":[{"index":0,"delta":{"content":"Verified fact","annotations":[{"type":"url_citation","url_citation":{"url":"\#(link)"}}]},"finish_reason":"stop"}]}"#
            ]
        default:
            XCTFail("Unexpected path")
        }
        let payload = frames.map { frame in
            let event = (try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])?["type"] as? String ?? "message"
            return "event: \(event)\ndata: \(frame)\n\n"
        }.joined()
        let status = model == "denied" ? 403 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((status == 403 ? "fixture" : payload).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
