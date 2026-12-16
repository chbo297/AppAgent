#if canImport(UIKit)
import UIKit
import XCTest
@testable import AppAgent

@MainActor
final class AppSuggestionTests: XCTestCase {
    func testPresentationAndTapInBothDisplayStates() async throws {
        let agent = AIAgent(id: UUID().uuidString,
                            profile: .init(autoPersist: false, registerBuiltInTools: false),
                            providerCentral: ModelProviderCentral(), memoryStorage: InMemoryMemoryStorage(),
                            sessionStorage: InMemorySessionStorage())
        let session = try await agent.prepareInitialSession()
        let message = AppInboxMessage(title: "看一下附近的展览吗？", detail: "步行约 10 分钟")
        for mode in [AgentUI.DisplayState.collapsed, .expanded] {
            let window = AppAgentWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 840))
            let ui = AgentUI(agent: agent, session: session, window: window, displayState: mode)
            defer {
                ui.hide()
                ui.workspace.tearDown()
            }
            XCTAssertFalse(ui.canPresentSuggestion)
            ui.show()
            window.layoutIfNeeded()
            let bar = ui.viewController.inputBar
            var selected = false
            func present() -> Bool {
                ui.presentSuggestion(message, symbol: "clock", action: "查看", onOpen: {
                    selected = true
                }, onClose: {
                    selected = false
                })
            }
            XCTAssertTrue(present())
            XCTAssertFalse(present())
            let bubble = try XCTUnwrap(ui.suggestionBubble as? UIControl)
            bubble.layoutIfNeeded()
            XCTAssertTrue(window.bounds.contains(bubble.frame))
            XCTAssertFalse(bar.convert(bar.bounds, to: bubble.superview).intersects(bubble.frame))
            bubble.sendActions(for: .touchUpInside)
            XCTAssertTrue(selected)
            XCTAssertNil(ui.suggestionBubble)
            XCTAssertTrue(present())
            let close = try XCTUnwrap(ui.suggestionBubble?.subviews.compactMap { view in
                view as? UIButton
            }.first)
            close.sendActions(for: .touchUpInside)
            XCTAssertFalse(selected)
            XCTAssertNil(ui.suggestionBubble)
        }
    }
}
#endif
