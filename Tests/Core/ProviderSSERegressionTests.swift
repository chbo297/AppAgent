import Foundation
import XCTest
@testable import AppAgent

final class ProviderSSERegressionTests: XCTestCase {
    func testFixedSeedFramingAcrossProtocols() async {
        let seed: UInt64 = 20261213
        var random = SeededRandom(state: seed)
        let endings = ["\n", "\r", "\r\n"]
        for fixture in Self.fixtures {
            for iteration in 0..<64 {
                let separator = endings[random.next(endings.count)]
                let inner = endings[random.next(endings.count)]
                let head = ["\u{feff}: 心跳", "", "id: fixture"].joined(separator: separator) + separator
                let text = fixture.text.joined(separator: inner)
                var wire = head + text + separator + separator + fixture.end.joined(separator: inner)
                if iteration.isMultiple(of: 2) { wire += separator + separator }
                let bytes = Array(wire.utf8)
                var chunks: [ArraySlice<UInt8>] = []
                var start = 0
                while start < bytes.count {
                    let end = min(start + random.next(11) + 1, bytes.count)
                    chunks.append(bytes[start..<end])
                    start = end
                }
                let result = await decode(fixture.api, chunks)
                let label = "\(fixture.api), seed \(seed), fixture \(iteration), chunk sizes \(chunks.map(\.count))"
                XCTAssertEqual(result.events, [.text(Self.text), .done(.endTurn)], label)
                XCTAssertNil(result.error, label)
            }
        }
    }

    func testEOFAtEveryByteRequiresTerminalAndKeepsCompleteText() async {
        for fixture in Self.fixtures {
            let text = "\u{feff}: 心跳\r\n\r\n" + fixture.text.joined(separator: "\n")
            let wire = text + "\r\n\r\n" + fixture.end.joined(separator: "\n")
            let bytes = Array(wire.utf8)
            for offset in 0...bytes.count {
                let result = await decode(fixture.api, [bytes.prefix(offset)])
                let label = "\(fixture.api), EOF at byte \(offset) of \(bytes.count)"
                var expected: [Event] = offset >= text.utf8.count ? [.text(Self.text)] : []
                if offset == bytes.count {
                    expected.append(.done(.endTurn))
                    XCTAssertNil(result.error, label)
                } else if case ModelError.decodingError? = result.error,
                          fixture.api == .openaiResponses, expected.isEmpty {
                    // Responses rejects a known event whose JSON is still truncated.
                } else if case ModelError.incompleteStream? = result.error {
                    // A prefix without a protocol terminal remains an incomplete response.
                } else {
                    XCTFail("Expected an incomplete response: \(label), error \(String(describing: result.error))")
                }
                XCTAssertEqual(result.events, expected, label)
            }
        }
    }

    func testDuplicateAndConflictingTerminalsKeepFirstReasonAndTrailingUsage() async {
        for fixture in Self.fixtures {
            var frames = [fixture.text, fixture.end, fixture.end, fixture.text, fixture.trailer]
            if fixture.api == .openaiCompletions { frames.append(["data:[DONE]"]) }
            let wire = frames.map { $0.joined(separator: "\r\n") }.joined(separator: "\r\n\r\n")
            let bytes = Array(wire.utf8)
            let result = await decode(fixture.api, bytes.indices.map { bytes[$0...$0] })
            XCTAssertEqual(result.events, [.text(Self.text), .done(.endTurn), .usage(5, 3)], "\(fixture.api)")
            XCTAssertNil(result.error)
        }
    }

    func testChatCompletionsEmitsOnlyTheFirstStopInOneFrame() async {
        let wire = #"data:{"choices":[{"finish_reason":"stop"},{"delta":{"content":"迟到","tool_calls":[{"function":{"arguments":"{"}}]},"finish_reason":"tool_calls"}]}"#
        let result = await decode(.openaiCompletions, [Array(wire.utf8)[...]])
        XCTAssertEqual(result.events, [.done(.endTurn)])
        XCTAssertNil(result.error)
    }

    func testTransportFailureStillDeliversCompleteTailTextAndOriginalError() async {
        for fixture in Self.fixtures {
            let wire = fixture.text.joined(separator: "\r\n")
            let result = await decode(fixture.api, [Array(wire.utf8)[...]], receiveError: URLError(.networkConnectionLost))
            XCTAssertEqual(result.events, [.text(Self.text)], "\(fixture.api)")
            XCTAssertEqual((result.error as? URLError)?.code, .networkConnectionLost)
        }
        let finalTextAndStop = #"data:{"choices":[{"delta":{"content":"正文"},"finish_reason":"stop"}]}"#
        let result = await decode(.openaiCompletions, [Array(finalTextAndStop.utf8)[...]],
                                  receiveError: URLError(.networkConnectionLost))
        XCTAssertEqual(result.events, [.text("正文")])
        XCTAssertEqual((result.error as? URLError)?.code, .networkConnectionLost)
    }

    func testEOFMissingTerminalDoesNotPublishBufferedToolCall() async {
        let wire = """
        event:content_block_start
        data:{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"call","name":"example"}}

        event:content_block_stop
        data:{"type":"content_block_stop","index":0}
        """
        let result = await decode(.anthropicMessages, [Array(wire.utf8)[...]])
        XCTAssertTrue(result.events.isEmpty)
        guard case ModelError.incompleteStream? = result.error else {
            return XCTFail("Expected an incomplete stream")
        }
    }

    func testAnthropicOnlyRecoversOrdinaryStopAfterCompleteTool() async {
        let tool = [
            "event:content_block_start", #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"call","name":"search"}}"#,
            "event:content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{}"}}"#,
            "event:content_block_stop", #"{"type":"content_block_stop","index":0}"#
        ]
        let reasons: [ProviderStreamEvent.StopReason] = [.endTurn, .toolUse, .stopSequence, .pauseTurn, .refusal, .maxTokens]
        for reason in reasons {
            let end = #"{"type":"message_delta","delta":{"stop_reason":"\#(reason.rawValue)"}}"#
            let frames = tool + ["event:message_delta", end]
            let wire = frames.map { line in
                line.hasPrefix("event:") ? line + "\n" : "data:" + line + "\n\n"
            }.joined()
            let result = await decode(.anthropicMessages, [Array(wire.utf8)[...]])
            XCTAssertEqual(result.events, [.tool("search"), .done(reason == .endTurn ? .toolUse : reason)])
            XCTAssertNil(result.error)
        }
    }

    func testChatCompletionsProxyStopKeepsOnlyCompleteCallsAndTrailingUsage() async {
        let frames = [
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call","function":{"name":"search","arguments":"{}"}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"length"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3}}"#,
            "[DONE]"
        ]
        let wire = "data:" + frames.joined(separator: "\n\ndata:") + "\n\n"
        let result = await decode(.openaiCompletions, [Array(wire.utf8)[...]])
        XCTAssertEqual(result.events, [.tool("search"), .done(.toolUse), .usage(5, 3)])
        XCTAssertNil(result.error)
    }

    private enum Event: Equatable {
        case text(String)
        case tool(String)
        case done(ProviderStreamEvent.StopReason)
        case usage(Int, Int)
        case other

        init(_ event: ProviderStreamEvent) {
            switch event {
            case .textDelta(let text): self = .text(text)
            case .toolCall(let call): self = .tool(call.name)
            case .done(let reason): self = .done(reason)
            case .usage(let input, let output): self = .usage(input, output)
            default: self = .other
            }
        }
    }

    private func decode(
        _ api: APIProtocol,
        _ chunks: [ArraySlice<UInt8>],
        receiveError: Error? = nil
    ) async -> (events: [Event], error: Error?) {
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
            for chunk in chunks {
                for byte in chunk { continuation.yield(byte) }
            }
            continuation.finish(throwing: receiveError)
        }
        let trace = ProviderWireTrace(requestID: "sse-regression", apiProtocol: api, secrets: [])
        var decoder = ProviderSSEStreamDecoder(apiProtocol: api, trace: trace)
        var events: [Event] = []
        do {
            try await decoder.consume(stream) { events.append(Event($0)) }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }

    private struct SeededRandom {
        var state: UInt64

        mutating func next(_ upperBound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(upperBound))
        }
    }

    private struct Fixture {
        let api: APIProtocol
        let text: [String]
        let end: [String]
        let trailer: [String]
    }

    private static let text = "雨🌦️e\u{0301}👩🏽‍💻"
    private static var fixtures: [Fixture] {
        [
            Fixture(
                api: .openaiResponses,
                text: ["event: response.output_text.delta", #"data:{"type":"response.output_text.delta","#,
                       #"data:"delta":"\#(text)"}"#],
                end: [#"data:{"type":"response.completed"}"#],
                trailer: [#"data:{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":5,"output_tokens":3}}}"#]
            ),
            Fixture(
                api: .openaiCompletions,
                text: [#"data:{"choices":[{"delta":{"content":"\#(text)"}}]}"#],
                end: [#"data:{"choices":[{"finish_reason":"stop"}]}"#],
                trailer: [#"data:{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3}}"#]
            ),
            Fixture(
                api: .anthropicMessages,
                text: ["event:content_block_delta",
                       #"data:{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}}"#],
                end: ["event:message_delta", #"data:{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#],
                trailer: ["event:message_delta",
                          #"data:{"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"input_tokens":5,"output_tokens":3}}"#]
            )
        ]
    }
}
