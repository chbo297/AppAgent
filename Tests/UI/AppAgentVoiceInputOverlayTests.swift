#if canImport(UIKit)
import UIKit
import XCTest
@testable import AppAgent

@MainActor
final class AppAgentVoiceInputOverlayTests: XCTestCase {
    func testBottomPanelAndSendRegionFollowHostLiftWhileRecording() throws {
        let controller = AppAgentViewController()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let overlay = controller.voiceInputOverlayView
        let initialBar = controller.inputBar.frame
        let pressPoint = CGPoint(x: initialBar.midX, y: initialBar.midY)
        controller.voiceInput(controller.voiceInputCoordinator, didBeginAt: pressPoint)
        let bottomPanel = try XCTUnwrap(overlay.subviews.first { view in
            view is AppAgentVoiceBottomPanelView
        })
        let arcDepth = AppAgentVoiceArcMetrics.bottomArcSideYOffset
        XCTAssertEqual(bottomPanel.frame.minY + arcDepth, initialBar.minY, accuracy: 0.5)
        XCTAssertEqual(overlay.releaseAction(for: pressPoint), .send)

        controller.hostReservedBottomHeight = 96
        controller.view.layoutIfNeeded()
        let raisedBar = controller.inputBar.frame
        let raisedPress = CGPoint(x: raisedBar.midX, y: raisedBar.midY)
        XCTAssertEqual(initialBar.minY - raisedBar.minY, 96, accuracy: 0.5)
        XCTAssertEqual(bottomPanel.frame.minY + arcDepth, raisedBar.minY, accuracy: 0.5)
        XCTAssertEqual(bottomPanel.frame.maxY, overlay.bounds.maxY, accuracy: 0.5)
        XCTAssertEqual(overlay.releaseAction(for: raisedPress), .send)
        XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: raisedBar.minX, y: bottomPanel.frame.minY)), .cancel)
        XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: raisedBar.maxX, y: bottomPanel.frame.minY)), .edit)

        controller.hostReservedBottomHeight = 0
        controller.view.layoutIfNeeded()
        XCTAssertEqual(bottomPanel.frame.minY + arcDepth, initialBar.minY, accuracy: 0.5)
        XCTAssertEqual(overlay.releaseAction(for: raisedPress), .edit)
    }
}
#endif
