#if canImport(UIKit)
import UIKit
import XCTest
@testable import AppAgent

@MainActor
final class AppAgentOrientationTests: XCTestCase {
    private final class Host: AppAgentUIDelegate {
        var mask: UIInterfaceOrientationMask = .portrait
        var allowsRotation = true
        var queries = 0

        func appAgentSupportedInterfaceOrientations() -> UIInterfaceOrientationMask? {
            queries += 1
            return mask
        }

        func appAgentShouldAutorotate() -> Bool? {
            queries += 1
            return allowsRotation
        }
    }

    func testUnconfiguredHostUsesUIKitDefaults() {
        final class DefaultHost: AppAgentUIDelegate {
        }

        let controller = AppAgentViewController()
        let reference = UIViewController()
        let host = DefaultHost()
        controller.uiDelegate = host
        XCTAssertEqual(controller.supportedInterfaceOrientations, reference.supportedInterfaceOrientations)
        XCTAssertEqual(controller.shouldAutorotate, reference.shouldAutorotate)
    }

    func testVoicePanelBypassesHostUntilDismissalAndReadsLatestPolicy() async throws {
        let controller = AppAgentViewController()
        controller.loadViewIfNeeded()
        let host = Host()
        controller.uiDelegate = host
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portrait)

        let coordinator = controller.voiceInputCoordinator
        controller.voiceInput(coordinator, didBeginAt: .zero)
        let queries = host.queries
        host.mask = .landscape
        host.allowsRotation = false
        let orientations: [(UIInterfaceOrientation, UIInterfaceOrientationMask)] = [
            (.portrait, .portrait), (.landscapeLeft, .landscapeLeft),
            (.landscapeRight, .landscapeRight), (.portraitUpsideDown, .portraitUpsideDown)
        ]
        for (orientation, expected) in orientations {
            controller.voiceInputOrientation = orientation
            XCTAssertFalse(controller.shouldAutorotate)
            XCTAssertEqual(controller.supportedInterfaceOrientations, expected)
        }
        controller.voiceInput(coordinator, didEnterEditModeWith: "语音草稿")
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portraitUpsideDown)
        XCTAssertEqual(host.queries, queries)

        controller.voiceInputDidFinish(coordinator)
        for _ in 0..<100 where controller.voiceInputOrientation != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(controller.voiceInputOrientation)
        XCTAssertEqual(controller.supportedInterfaceOrientations, .landscape)
        XCTAssertFalse(controller.shouldAutorotate)
        XCTAssertGreaterThan(host.queries, queries)
    }
}
#endif
