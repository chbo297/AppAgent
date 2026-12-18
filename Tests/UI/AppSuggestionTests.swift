#if canImport(UIKit)
import UIKit
import XCTest
@testable import AppAgent

@MainActor
final class AppSuggestionTests: XCTestCase {
    func testDisplayAndTapInBothDisplayStates() async throws {
        guard let scene = UIApplication.shared.connectedScenes.first(where: { scene in
            scene is UIWindowScene && scene.activationState == .foregroundActive
        }) as? UIWindowScene else {
            throw XCTSkip("Suggestion taps require an active UIKit application")
        }
        let previousUI = AgentUI.foreground
        defer {
            previousUI?.show()
        }
        let agent = AIAgent(id: UUID().uuidString,
                            profile: .init(autoPersist: false, registerBuiltInTools: false),
                            providerCentral: ModelProviderCentral(), memoryStorage: InMemoryMemoryStorage(),
                            sessionStorage: InMemorySessionStorage())
        let session = try await agent.prepareInitialSession()
        let message = AppInboxMessage(title: "看一下附近的展览吗？", detail: "步行约 10 分钟")
        for mode in [AgentUI.DisplayState.collapsed, .expanded] {
            let window = AppAgentWindow(windowScene: scene)
            let ui = AgentUI(agent: agent, session: session, window: window, displayState: mode)
            defer {
                ui.hide()
                ui.workspace.tearDown()
            }
            XCTAssertFalse(ui.canShowSuggestion)
            ui.show()
            window.layoutIfNeeded()
            let bar = ui.viewController.inputBar
            var selected = false
            func showSuggestion() -> Bool {
                ui.showSuggestion(message, symbol: "clock", action: "查看", onOpen: {
                    selected = true
                }, onClose: {
                    selected = false
                })
            }
            XCTAssertTrue(showSuggestion())
            XCTAssertFalse(showSuggestion())
            let bubble = try XCTUnwrap(ui.suggestionBubble as? UIControl)
            bubble.layoutIfNeeded()
            XCTAssertTrue(window.bounds.contains(bubble.frame))
            XCTAssertFalse(bar.convert(bar.bounds, to: bubble.superview).intersects(bubble.frame))
            bubble.sendActions(for: .touchUpInside)
            XCTAssertTrue(selected)
            XCTAssertNil(ui.suggestionBubble)
            XCTAssertTrue(showSuggestion())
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
