import XCTest
@testable import AppAgent

final class ResponsesStreamMetricsTests: XCTestCase {
    func testMeasuresUTF8WithoutRecordingUnknownLabelsOrPayload() {
        var values = ResponsesStreamMetrics()
        values.record(SSEEvent(event: "response.created", data: "hello"))
        values.record(SSEEvent(event: "response.in_progress", data: "time"))
        values.record(SSEEvent(event: "response.output_text.delta", data: "字"))
        values.record(SSEEvent(event: "response.output_text.delta", data: "A"))
        values.record(SSEEvent(event: "response.function_call_arguments.delta", data: "test"))
        values.record(SSEEvent(event: "response.completed", data: "end"))
        values.record(SSEEvent(event: "unknown_private_label", data: "private"))
        XCTAssertEqual(values.summary,
                       "argumentsCount=1 argumentsBytes=4 createdCount=1 createdBytes=5 inProgressCount=1 inProgressBytes=4 "
                       + "otherCount=1 otherBytes=7 terminalCount=1 terminalBytes=3 textCount=2 textBytes=4")
    }

    func testNoCarryOverAcrossStreams() {
        var values = ResponsesStreamMetrics()
        values.record(SSEEvent(event: "response.incomplete", data: "x"))
        XCTAssertEqual(values.summary, "terminalCount=1 terminalBytes=1")
        XCTAssertEqual(ResponsesStreamMetrics().summary, "")
    }
}
