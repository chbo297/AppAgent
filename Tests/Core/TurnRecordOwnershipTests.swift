import XCTest
@testable import AppAgent

/// clearHistory 归零编号后，旧 run 的迟到写入不得篡改新 run 复用同号的轮次记录。
final class TurnRecordOwnershipTests: XCTestCase {
    func testStaleRunCannotWriteRecordReusedAfterClearHistory() {
        let session = AISession(id: "turn-ownership", title: "t")
        let oldRun = UUID()
        let newRun = UUID()

        // 旧 run 开了第 1 轮；运行中用户清空历史。
        session.openTurnRecord(turnID: 1, modelRef: nil, runID: oldRun)
        session.clearHistory()

        // 新 run 复用了编号 1。
        session.openTurnRecord(turnID: 1, modelRef: nil, runID: newRun)

        // 旧 run 迟到的一切写入（推进、说明、轮数、终局）都必须被丢弃。
        session.advanceTurnStage(turnID: 1, stage: .streaming, runID: oldRun)
        session.appendTurnNotice(turnID: 1, text: "旧 run 的说明", runID: oldRun)
        session.advanceTurnRound(turnID: 1, roundCount: 9, runID: oldRun)
        session.closeTurnRecord(turnID: 1, outcome: .cancelled, runID: oldRun)

        let record = session.turnRecord(turnID: 1)
        XCTAssertEqual(record?.stage, .preparing)
        XCTAssertNil(record?.notices)
        XCTAssertEqual(record?.roundCount, 0)
        XCTAssertNil(record?.outcome, "旧 run 的终局不能盖到新 run 的记录上")

        // 新 run 自己的写入照常生效。
        session.advanceTurnStage(turnID: 1, stage: .streaming, runID: newRun)
        session.closeTurnRecord(turnID: 1, outcome: .answered, stage: .finished, runID: newRun)
        XCTAssertEqual(session.turnRecord(turnID: 1)?.stage, .finished)
        XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)
    }

    /// 不带 runID 的旧路径（旧快照、手工开出的记录）行为不变：nil 与 nil 算归属匹配。
    func testLegacyRecordsWithoutRunIDStillMutable() {
        let session = AISession(id: "turn-legacy", title: "t")
        session.openTurnRecord(turnID: 1, modelRef: nil)
        session.advanceTurnStage(turnID: 1, stage: .streaming)
        session.closeTurnRecord(turnID: 1, outcome: .answered, stage: .finished)
        XCTAssertEqual(session.turnRecord(turnID: 1)?.stage, .finished)
        XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)

        // 但带 runID 的写入不再能碰这条无归属记录。
        let session2 = AISession(id: "turn-legacy-2", title: "t")
        session2.openTurnRecord(turnID: 1, modelRef: nil)
        session2.closeTurnRecord(turnID: 1, outcome: .cancelled, runID: UUID())
        XCTAssertNil(session2.turnRecord(turnID: 1)?.outcome)
    }
}
