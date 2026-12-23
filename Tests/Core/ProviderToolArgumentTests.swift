import XCTest
@testable import AppAgent

final class ProviderToolArgumentTests: XCTestCase {
    func testResponsesToolPreservesOptionalArguments() throws {
        let tool = ToolWithOptionalArgument()
        let definition = try XCTUnwrap(OpenAIResponsesMapper.toTools([.content(tool)]).first)
        let parameters = try XCTUnwrap(definition["parameters"] as? [String: Any])
        let properties = try XCTUnwrap(parameters["properties"] as? [String: Any])

        XCTAssertEqual(definition["strict"] as? Bool, false)
        XCTAssertEqual(parameters["required"] as? [String], ["name"])
        XCTAssertEqual(Set(properties.keys), ["name", "note"])
    }

    private struct ToolWithOptionalArgument: ToolProtocol {
        let name = "test_optional_argument"
        let group = "test"
        let description = "Test a required name and optional note."
        let parameters = Tool.Schema(properties: ["name": .string(), "note": .string()], required: ["name"])
        let safetyLevel = Tool.SafetyLevel.safe

        func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
            .text("")
        }
    }

    func testResponsesPreservesOptionalFileSelectors() throws {
        let wire = try XCTUnwrap(OpenAIResponsesMapper.toTools([.content(FileTool())]).first)
        XCTAssertEqual(wire["strict"] as? Bool, false)
        let schema = try XCTUnwrap(wire["parameters"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], [])
    }

    func testChatCompletionsRejectsMalformedArgumentsAtomically() throws {
        for raw in ["{", "[]", "null"] {
            var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [
                0: (id: "valid", name: "first", arguments: "{}"),
                1: (id: "broken", name: "second", arguments: raw)
            ]
            XCTAssertThrowsError(try OpenAIChatCompletionsMapper.parseSSEEvent(
                SSEEvent(event: "", data: #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#),
                activeToolCalls: &calls
            ), "Invalid arguments must never become an empty-argument tool call: \(raw)")
            XCTAssertTrue(calls.isEmpty)
        }
    }

    /// 真机：网关把无参的 `screenshot` 转成 `"arguments":""` 且 `finish_reason=tool_calls`，
    /// 旧逻辑把它当坏 JSON，整轮终止。正常收尾的空参数等同 `{}`。
    func testChatCompletionsTreatsEmptyArgumentsAsNoArgumentCall() throws {
        var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [
            0: (id: "shot", name: "screenshot", arguments: "")
        ]
        let events = try OpenAIChatCompletionsMapper.parseSSEEvent(
            SSEEvent(event: "", data: #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#),
            activeToolCalls: &calls
        )
        guard case .toolCall(let call)? = events.first else {
            return XCTFail("Missing no-argument call")
        }
        XCTAssertEqual(call.name, "screenshot")
        XCTAssertTrue(call.arguments.isEmpty)
    }

    /// 残缺工具调用在 mapper 层整体拒绝、没有工具执行过，重发同一请求即可；其他解码错误仍不重试。
    func testMalformedToolCallIsRetryable() {
        XCTAssertTrue(ErrorClassifier.classify(ModelError.malformedToolCall("broken")).retryable)
        XCTAssertFalse(ErrorClassifier.classify(ModelError.decodingError("broken")).retryable)
    }

    func testChatCompletionsDoesNotReleaseCallsAfterIncompleteFinish() throws {
        for payload in [
            "[DONE]",
            #"{"choices":[{"delta":{},"finish_reason":"length"}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"max_tokens"}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"stop_sequence"}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"content_filter"}]}"#
        ] {
            var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [
                0: (id: "pending", name: "write", arguments: "{}")
            ]
            let events = try OpenAIChatCompletionsMapper.parseSSEEvent(
                SSEEvent(event: "", data: payload), activeToolCalls: &calls
            )
            XCTAssertFalse(events.contains { if case .toolCall = $0 { return true }; return false })
            XCTAssertTrue(calls.isEmpty, "Incomplete calls must not survive a terminal chunk")
        }
    }

    func testChatCompletionsKeepsSeparateUnindexedMessageCalls() throws {
        for finish in ["stop", "STOP", "end_turn", "tool_use", "tool_calls"] {
            var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [:]
            let payload = #"{"choices":[{"message":{"tool_calls":[{"id":"a","function":{"name":"search","arguments":"{\"q\":\"abc\"}"}},{"id":"b","function":{"name":"screenshot","arguments":""}}]},"finish_reason":"\#(finish)"}]}"#
            let events = try OpenAIChatCompletionsMapper.parseSSEEvent(
                SSEEvent(event: "", data: payload), activeToolCalls: &calls
            )
            guard events.count == 3, case .toolCall(let first) = events[0], case .toolCall(let second) = events[1],
                  case .done(.toolUse) = events[2] else {
                return XCTFail("Expected two complete calls for \(finish)")
            }
            XCTAssertEqual(first.id, "a")
            XCTAssertEqual(first.arguments["q"]?.stringValue, "abc")
            XCTAssertEqual(second.id, "b")
            XCTAssertTrue(second.arguments.isEmpty)
        }
    }

    func testChatCompletionsRejectsAmbiguousOrIncompleteBatch() throws {
        let fragments = [
            #"{"index":1,"function":{"name":"write","arguments":"{}"}}"#,
            #"{"index":1,"id":"b","function":{"name":"write"}}"#,
            #"{"index":1,"id":"b","function":{"name":"write","arguments":"{"}}"#,
            #"{"index":1,"id":"b","function":{"name":"write","arguments":{}}}"#,
            #"{"index":1,"id":"a","function":{"name":"write","arguments":"{}"}}"#,
            #"{"index":0,"id":"b"}"#,
            #"{"index":0,"function":{"name":"write"}}"#,
            #"{"id":"b"},{"id":"c"}"#
        ]
        for fragment in fragments {
            var calls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [
                0: (id: "a", name: "search", arguments: "{}")
            ]
            let payload = #"{"choices":[{"delta":{"tool_calls":[\#(fragment)]},"finish_reason":"stop"}]}"#
            XCTAssertThrowsError(try OpenAIChatCompletionsMapper.parseSSEEvent(
                SSEEvent(event: "", data: payload), activeToolCalls: &calls
            )) { error in
                guard case ModelError.malformedToolCall = error else {
                    return XCTFail("Unexpected error \(error)")
                }
            }
        }
    }

    func testProxyStopRejectsEmptyArgumentsForRequiredParameter() throws {
        let trace = ProviderWireTrace(requestID: "required", apiProtocol: .openaiCompletions, secrets: [])
        var decoder = ProviderSSEStreamDecoder(
            apiProtocol: .openaiCompletions, trace: trace, tools: [.content(ToolWithOptionalArgument())]
        )
        let payload = #"{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"test_optional_argument","arguments":""}}]},"finish_reason":"stop"}]}"#
        _ = try decoder.processLine("data:" + payload)
        XCTAssertThrowsError(try decoder.processLine("")) { error in
            guard case ModelError.malformedToolCall = error else {
                return XCTFail("Expected a missing required argument")
            }
        }
    }

    func testAnthropicServerToolOnlyConsumesItsOwnOpenBlock() throws {
        var state = AnthropicMapper.StreamState()
        func parse(_ name: String, _ data: String) throws -> [ProviderStreamEvent] {
            try AnthropicMapper.parseSSEEvent(SSEEvent(event: name, data: data), state: &state)
        }
        let server = #"{"type":"content_block_start","index":1,"content_block":{"type":"server_tool_use","id":"srv","name":"web_search"}}"#
        let client = #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"local","name":"read"}}"#
        func input(_ index: Int) -> String {
            #"{"type":"content_block_delta","index":\#(index),"delta":{"type":"input_json_delta","partial_json":"{}"}}"#
        }
        let end = #"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#
        XCTAssertTrue(try parse("content_block_start", server).isEmpty)
        XCTAssertThrowsError(try parse("content_block_start", client))
        XCTAssertThrowsError(try parse("content_block_delta", input(2)))
        XCTAssertTrue(try parse("content_block_delta", input(1)).isEmpty)
        XCTAssertThrowsError(try parse("message_delta", end))
        XCTAssertTrue(try parse("content_block_stop", #"{"index":1}"#).isEmpty)
        XCTAssertThrowsError(try parse("content_block_delta", input(1)))
        guard case .done(.endTurn)? = try parse("message_delta", end).first else {
            return XCTFail("A server tool must not trigger a client tool turn")
        }
    }

    func testAnthropicPreservesInlineArgumentsAndRejectsReusedIndex() throws {
        var state = AnthropicMapper.StreamState()
        let start = SSEEvent(
            event: "content_block_start",
            data: #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"a","name":"read","input":{"path":"file"}}}"#
        )
        _ = try AnthropicMapper.parseSSEEvent(start, state: &state)
        let stop = SSEEvent(event: "content_block_stop", data: #"{"index":0}"#)
        let events = try AnthropicMapper.parseSSEEvent(stop, state: &state)
        guard case .toolCall(let call)? = events.first else {
            return XCTFail("Expected inline arguments")
        }
        XCTAssertEqual(call.arguments["path"]?.stringValue, "file")
        XCTAssertThrowsError(try AnthropicMapper.parseSSEEvent(start, state: &state))
    }

    func testAnthropicRejectsMalformedArgumentsAndKeepsNoArgumentTools() throws {
        for raw in ["{", "[]", "null"] {
            var state = AnthropicMapper.StreamState(activeToolCalls: [0: (id: "broken", name: "write", jsonAccumulator: raw)])
            // 参数不完整先挂起（可能是 max_tokens 截断），stop_reason 不是 max_tokens 才报错。
            XCTAssertTrue(try AnthropicMapper.parseSSEEvent(
                SSEEvent(event: "content_block_stop", data: #"{"index":0}"#),
                state: &state
            ).isEmpty)
            XCTAssertThrowsError(try AnthropicMapper.parseSSEEvent(
                SSEEvent(event: "message_delta", data: #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#),
                state: &state
            ))
            XCTAssertTrue(state.activeToolCalls.isEmpty)
        }
        for raw in ["", "{}"] {
            var state = AnthropicMapper.StreamState(activeToolCalls: [0: (id: "valid", name: "read", jsonAccumulator: raw)])
            let events = try AnthropicMapper.parseSSEEvent(
                SSEEvent(event: "content_block_stop", data: #"{"index":0}"#),
                state: &state
            )
            guard case .toolCall(let call)? = events.first else { return XCTFail("Missing no-argument call") }
            XCTAssertTrue(call.arguments.isEmpty)
        }
    }
}
