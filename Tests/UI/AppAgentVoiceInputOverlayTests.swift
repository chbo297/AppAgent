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
        XCTAssertEqual(bottomPanel.frame.maxY, overlay.bounds.maxY, accuracy: 0.5)
        XCTAssertEqual(overlay.releaseAction(for: pressPoint), .send)

        controller.hostReservedBottomHeight = 120
        controller.view.layoutIfNeeded()
        let dockedBar = controller.inputBar.frame
        XCTAssertEqual(overlay.bounds.maxY - dockedBar.maxY, 120, accuracy: 0.01)
        XCTAssertEqual(bottomPanel.frame.minY + arcDepth, dockedBar.minY, accuracy: 0.5)
        XCTAssertEqual(bottomPanel.frame.maxY, overlay.bounds.maxY, accuracy: 0.5)
        XCTAssertEqual(overlay.releaseAction(for: pressPoint), .send)
        XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: 2, y: overlay.bounds.maxY - 1)), .send)

        controller.hostReservedBottomHeight = 121
        controller.view.layoutIfNeeded()
        let raisedBar = controller.inputBar.frame
        let raisedPress = CGPoint(x: raisedBar.midX, y: raisedBar.midY)
        XCTAssertEqual(overlay.bounds.maxY - raisedBar.maxY, 121, accuracy: 0.01)
        XCTAssertEqual(bottomPanel.frame.minY + arcDepth, raisedBar.minY, accuracy: 0.5)
        XCTAssertEqual(bottomPanel.frame.maxY, raisedBar.maxY, accuracy: 0.5)
        XCTAssertEqual(overlay.releaseAction(for: raisedPress), .send)
        XCTAssertEqual(overlay.releaseAction(for: pressPoint), .cancel)
        XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: raisedBar.minX, y: bottomPanel.frame.minY)), .cancel)
        XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: raisedBar.maxX, y: bottomPanel.frame.minY)), .edit)

        controller.hostReservedBottomHeight = 0
        controller.view.layoutIfNeeded()
        XCTAssertEqual(bottomPanel.frame.minY + arcDepth, initialBar.minY, accuracy: 0.5)
        XCTAssertEqual(bottomPanel.frame.maxY, overlay.bounds.maxY, accuracy: 0.5)
        XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: 2, y: overlay.bounds.maxY - 1)), .send)
        XCTAssertEqual(overlay.releaseAction(for: raisedPress), .edit)
    }

    func testRaisedTallBarKeepsBottomEdgeStableOnExit() {
        let overlay = AppAgentVoiceInputOverlayView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
#if !targetEnvironment(macCatalyst)
        let window = UIWindow(frame: overlay.bounds)
        let controller = UIViewController()
        controller.view = overlay
        controller.additionalSafeAreaInsets.bottom = 34
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
        }
        overlay.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(overlay.safeAreaInsets.bottom, 34)
#endif
        let barHeight: CGFloat = 116
        let bar = CGRect(x: 12, y: overlay.bounds.maxY - 121 - barHeight, width: 366, height: barHeight)
        overlay.inputBarFrame = bar
        let press = CGPoint(x: bar.midX, y: bar.maxY - 1)
        overlay.show(startLocation: press, animated: false)
        XCTAssertEqual(overlay.releaseAction(for: press), .send)
        let outside = CGPoint(x: bar.midX, y: bar.maxY + 1)
        XCTAssertEqual(overlay.releaseAction(for: outside), .cancel)
        overlay.update(
            recognitionState: .recording,
            releaseAction: .cancel,
            fingerLocation: outside,
            transcriptText: "",
            showsTranscriptCursor: false,
            audioLevel: 0
        )
        overlay.layoutIfNeeded()
        XCTAssertEqual(overlay.releaseAction(for: outside), .cancel)
        XCTAssertEqual(overlay.releaseAction(for: press), .send)
    }

#if !targetEnvironment(macCatalyst)
    func testAttachmentPanelAlignsSendRegionWithInputBarBottomAcrossWidth() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = AppAgentViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
        }
        controller.additionalSafeAreaInsets.bottom = max(0, 34 - window.safeAreaInsets.bottom)
        controller.view.layoutIfNeeded()
        controller.inputBar.showAttachmentPanel()
        let coordinator = controller.attachmentPanelCoordinator
        let geometry = try XCTUnwrap(coordinator.geometry)
        coordinator.dragScrollView.scroll(toDisplayHeight: geometry.defaultHeight, animated: false)
        controller.view.layoutIfNeeded()
        let bar = controller.inputBar.frame
        let press = CGPoint(x: bar.midX, y: bar.midY)
        let overlay = controller.voiceInputOverlayView
        controller.voiceInput(controller.voiceInputCoordinator, didBeginAt: press)
        controller.view.layoutIfNeeded()
        let panel = try XCTUnwrap(overlay.subviews.first { view in
            view is AppAgentVoiceBottomPanelView
        })
        XCTAssertGreaterThanOrEqual(controller.view.safeAreaInsets.bottom, 34)
        XCTAssertEqual(panel.frame.minY + 40, bar.minY, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, bar.maxY, accuracy: 0.5)
        XCTAssertLessThan(panel.frame.maxY, overlay.bounds.maxY)
        XCTAssertEqual(overlay.releaseAction(for: press), .send)
        for x in [overlay.bounds.minX + 2, overlay.bounds.midX, overlay.bounds.maxX - 2] {
            XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: x, y: bar.maxY - 1)), .send)
            XCTAssertEqual(overlay.releaseAction(for: CGPoint(x: x, y: bar.maxY + 1)), .cancel)
        }
    }
#endif
}
#endif
