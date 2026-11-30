#if canImport(UIKit)
import XCTest
@testable import AppAgent

@MainActor
final class SessionActivityBindingTests: XCTestCase {
    func testRebindingRestoresMultipleTurnsFromSessionWithoutDisplayCache() async throws {
        let agent = AIAgent(id: "activity-binding", profile: .init(autoPersist: false, registerBuiltInTools: false),
                            sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession()
        let other = await agent.createSession()
        for turnID in 1...2 {
            session.updateMessages(session.messages + [
                .init(role: .user, content: [.text("question-\(turnID)")], turnID: turnID),
                .init(role: .assistant, content: [.text("answer-\(turnID)")], turnID: turnID)
            ])
            session.openTurnRecord(turnID: turnID, modelRef: nil)
            let startedAt = try XCTUnwrap(session.turnRecord(turnID: turnID)?.startedAt)
            let runID = UUID()
            session.uiState.beginRunActivity(runID: runID)
            session.uiState.openRunActivity(runID: runID, turnID: turnID, startedAt: startedAt)
            session.uiState.appendRunActivity(.reasoning("reason-\(turnID)"), runID: runID, turnID: turnID)
            session.closeTurnRecord(turnID: turnID, outcome: .answered, stage: .finished)
            session.uiState.finishRunActivity(runID: runID)
        }
        let controller = AppAgentViewController()
        controller.agent = agent
        controller.switchSession(to: session.id)
        controller.switchSession(to: other.id)
        controller.switchSession(to: session.id)
        let replies = controller.chatMessages.filter { message in
            message.role == .assistant
        }
        XCTAssertEqual(replies.count, 2)
        for (index, reply) in replies.enumerated() {
            XCTAssertEqual(reply.activity?.items.first?.detail, "reason-\(index + 1)")
            XCTAssertFalse(reply.activity?.isRunning ?? true, "Finished records remain canonical")
        }
        session.clearHistory()
        controller.reloadFromSession(reason: .browsing)
        XCTAssertTrue(controller.chatMessages.isEmpty)
        XCTAssertTrue(session.uiState.runActivities.isEmpty)
    }
}
#endif
