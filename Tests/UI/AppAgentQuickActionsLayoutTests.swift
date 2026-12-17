//
//  AppAgentQuickActionsLayoutTests.swift
//  原按钮融入底部行，无尾箭头在行另一端，上方操作无间隔。
//

#if canImport(UIKit)
import UIKit
import XCTest
@testable import AppAgent

final class AppAgentQuickActionsLayoutTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
    private let safeArea = UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)

    func testAnchorRowAlignsWithBallAndOpensTowardScreenCenter() {
        let ball = CGRect(x: 326, y: 740, width: 56, height: 56)
        let layout = AppAgentQuickActionsLayout.make(
            anchorFrame: ball, width: 180, itemCount: 2, bounds: bounds, safeAreaInsets: safeArea
        )

        XCTAssertTrue(layout.opensLeft)
        XCTAssertTrue(layout.growsUpward)
        XCTAssertTrue(layout.cardFrame.contains(ball))
        XCTAssertEqual(layout.cardFrame.maxX, ball.maxX + AppAgentQuickActionsLayout.contentInset)
        XCTAssertLessThan(layout.arrowCenterInCard.x, layout.ballFrameInCard.minX)
        XCTAssertEqual(layout.arrowCenterInCard.x, layout.rowFrame(at: 0).minX + 22)
        let anchorRowMidY = layout.cardFrame.minY + layout.rowFrame(at: 0).midY
        XCTAssertEqual(anchorRowMidY, ball.midY, accuracy: 0.5)
        XCTAssertEqual(layout.rowFrame(at: 1).maxY, layout.rowFrame(at: 0).minY)
        XCTAssertEqual(layout.rowFrame(at: 0).height, 56)
        XCTAssertEqual(layout.rowFrame(at: 1).height, 56)
        XCTAssertEqual(layout.cardFrame.height, 124)
        // 手指按在小球中心就是锚点行；往上滑到第二行中心选中设置；滑远了什么都不选。
        XCTAssertEqual(layout.itemIndex(at: CGPoint(x: ball.midX, y: ball.midY)), 0)
        let secondRowMidY = layout.cardFrame.minY + layout.rowFrame(at: 1).midY
        XCTAssertEqual(layout.itemIndex(at: CGPoint(x: ball.midX, y: secondRowMidY)), 1)
        XCTAssertNil(layout.itemIndex(at: CGPoint(x: ball.midX, y: layout.cardFrame.minY - 80)))
    }

    func testBallNearTopGrowsDownwardAndStillAligns() {
        let ball = CGRect(x: 8, y: 60, width: 56, height: 56)
        let layout = AppAgentQuickActionsLayout.make(
            anchorFrame: ball, width: 180, itemCount: 2, bounds: bounds, safeAreaInsets: safeArea
        )

        XCTAssertFalse(layout.opensLeft)
        XCTAssertFalse(layout.growsUpward)
        XCTAssertTrue(layout.cardFrame.contains(ball))
        XCTAssertEqual(layout.cardFrame.minX, ball.minX - AppAgentQuickActionsLayout.contentInset)
        XCTAssertGreaterThan(layout.arrowCenterInCard.x, layout.ballFrameInCard.maxX)
        let anchorRowMidY = layout.cardFrame.minY + layout.rowFrame(at: 0).midY
        XCTAssertEqual(anchorRowMidY, ball.midY, accuracy: 0.5)
        XCTAssertEqual(layout.rowFrame(at: 0).maxY, layout.rowFrame(at: 1).minY)
    }

    func testExpandedButtonHasArrowOnRightAndSettingsDirectlyAbove() {
        let ball = CGRect(x: 20, y: 740, width: 56, height: 56)
        let layout = AppAgentQuickActionsLayout.make(
            anchorFrame: ball, width: 176, itemCount: 2, bounds: bounds, safeAreaInsets: safeArea
        )
        XCTAssertFalse(layout.opensLeft)
        XCTAssertTrue(layout.growsUpward)
        XCTAssertEqual(layout.arrowCenterInCard.y, layout.ballFrameInCard.midY)
        XCTAssertEqual(layout.arrowCenterInCard.x, layout.rowFrame(at: 0).maxX - 22)
        XCTAssertEqual(layout.rowFrame(at: 1).maxY, layout.rowFrame(at: 0).minY)
        XCTAssertEqual(layout.scaleOrigin.y, layout.rowFrame(at: 0).midY)
        XCTAssertEqual(layout.rowFrame(at: 0).height, layout.rowFrame(at: 1).height)
        XCTAssertEqual(layout.cardFrame.height, 124)
    }

    @MainActor
    func testPressDurationAndLargerIconDoNotChangeButtonGeometry() throws {
        let bar = AppAgentInputBar(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        bar.layoutIfNeeded()
        let press = try XCTUnwrap(bar.gestureRecognizers?.compactMap { recognizer in
            recognizer as? AppAgentQuickActionsPressGestureRecognizer
        }.first)
        XCTAssertEqual(press.minimumPressDuration, AppAgentInputBar.defaultQuickActionsPressDuration)
        XCTAssertEqual(AppAgentInputBar.defaultQuickActionsPressDuration, 0.7)
        bar.quickActionsPressDuration = 0.05
        XCTAssertEqual(press.minimumPressDuration, 0.05)
        XCTAssertFalse(press.delaysTouchesBegan)
        let frame = bar.menuButton.frame
        XCTAssertEqual(frame, bar.bounds)
        bar.menuButton.setPressFeedback(true)
        let ring = try XCTUnwrap(bar.menuButton.layer.sublayers?.compactMap { layer in
            layer as? CAShapeLayer
        }.first)
        XCTAssertEqual(ring.transform.m11, 1.25)
        XCTAssertEqual(ring.bounds.size, CGSize(width: 24, height: 24))
        XCTAssertEqual(bar.menuButton.frame, frame)
        XCTAssertEqual(bar.panStartRegionForTesting(at: CGPoint(x: 2, y: 28)), .menuButton)
        press.reset()
        XCTAssertEqual(ring.transform.m11, 1)
        XCTAssertNil(press.touchBeganTimestamp)
        XCTAssertEqual(bar.menuButton.frame, frame)
    }

    @MainActor
    func testChatPanelUsesQuickActionsGestureAndReleasesIntoSessionSettings() throws {
        let controller = AppAgentViewController()
        controller.registersDecisionCardController = false
        controller.view.frame = bounds
        controller.view.layoutIfNeeded()

        let bar = controller.chatPanelView.navigationBar
        let button = bar.collapseButton
        let press = try XCTUnwrap(button.gestureRecognizers?.compactMap { recognizer in
            recognizer as? AppAgentQuickActionsPressGestureRecognizer
        }.first)
        XCTAssertEqual(press.minimumPressDuration, AppAgentInputBar.defaultQuickActionsPressDuration)
        XCTAssertEqual(press.allowableMovement, 10)
        XCTAssertTrue(press.cancelsTouchesInView)
        let coordinator = controller.chatPanelCoordinator
        let drag = coordinator.dragScrollView
        XCTAssertEqual(coordinator.dragScrollView(drag, strategyFor: drag.panGestureRecognizer, otherGesture: press),
                       .systemDefault)
        var opens = 0
        bar.onSessionSettingsRequested = {
            opens += 1
        }

        let anchor = button.convert(button.bounds, to: controller.view)
        controller.handleQuickActionsGesture(.init(phase: .began, locationInHost: anchor.center), source: .chatPanel)
        let panel = try XCTUnwrap(controller.quickActionsView)
        XCTAssertEqual(panel.actions.map {
            $0.title
        }, ["收起对话面板", "会话设置"])
        XCTAssertTrue(button.superview === bar)
        let layout = try XCTUnwrap(panel.layout)
        XCTAssertEqual(layout.anchorFrame, anchor)
        let settings = layout.rowFrame(at: 1)
        let selectedPoint = CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.minY + settings.midY)
        controller.handleQuickActionsGesture(.init(phase: .ended, locationInHost: selectedPoint), source: .chatPanel)
        XCTAssertEqual(opens, 1)
        XCTAssertNil(controller.quickActionsView)
    }

    @MainActor
    func testOptionsOnlyMenuHasNoActionOnTheAnchorRow() throws {
        let host = UIView(frame: bounds)
        let bar = UIView(frame: CGRect(x: 0, y: 130, width: bounds.width, height: 56))
        let button = UIButton(frame: CGRect(x: bounds.width - 46, y: 10, width: 36, height: 36))
        host.addSubview(bar)
        bar.addSubview(button)

        let menuController = AppAgentQuickActionsMenu()
        var selections = 0
        let option = AppAgentQuickAction(title: "选项", imageProvider: {
            UIImage(systemName: "tag")
        }, handler: { _ in
            selections += 1
        })
        let anchor = button.convert(button.bounds, to: host)
        func show() {
            menuController.show(from: button, in: host, anchorAction: nil, options: [option], animated: false)
        }
        show()
        XCTAssertNil(menuController.view?.highlightedAction)
        menuController.handle(.init(phase: .ended, locationInHost: anchor.center), from: button, in: host, opening: show)
        XCTAssertEqual(selections, 0)

        show()
        let layout = try XCTUnwrap(menuController.view?.layout)
        let row = layout.rowFrame(at: 1)
        let location = CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.minY + row.midY)
        menuController.handle(.init(phase: .ended, locationInHost: location), from: button, in: host, opening: show)
        XCTAssertEqual(selections, 1)
    }

    @MainActor
    func testPanelKeepsOriginalButtonAndCancelsOnAnchorMove() throws {
        let controller = AppAgentViewController()
        controller.registersDecisionCardController = false
        controller.view.frame = bounds
        controller.view.layoutIfNeeded()
        let ball = CGRect(x: 326, y: 740, width: 56, height: 56)
        controller.inputBar.setInputBarFrame(ball, animation: .immediate)
        let original = controller.inputBar.menuButton
        XCTAssertEqual(controller.makeQuickActionsSnapshot().first?.title, "展开")
        controller.showQuickActions(animated: false)
        let panel = try XCTUnwrap(controller.quickActionsView)
        XCTAssertTrue(panel.superview === controller.inputBar)
        XCTAssertTrue(original.superview === controller.inputBar)
        XCTAssertEqual(controller.inputBar.layer.borderWidth, 0)
        controller.applyInputBarFrame(ball.offsetBy(dx: 0, dy: -30), animation: .immediate, reason: .layout)
        XCTAssertNil(controller.quickActionsView)
        XCTAssertNil(panel.superview)
        XCTAssertTrue(controller.inputBar.menuButton === original)
        XCTAssertEqual(controller.inputBar.layer.borderWidth, 0, "输入栏不画边框，菜单收起后也不加回来")
        controller.inputBar.setInputBarFrame(CGRect(x: 20, y: 740, width: 360, height: 56), animation: .immediate)
        XCTAssertEqual(controller.makeQuickActionsSnapshot().first?.title, "收起")
        XCTAssertEqual(controller.quickActionsAnchorFrame.size, CGSize(width: 56, height: 56))
        controller.showQuickActions(animated: false)
        let expandedLayout = try XCTUnwrap(controller.quickActionsView?.layout)
        XCTAssertEqual(expandedLayout.cardFrame.height, panel.layout?.cardFrame.height)
        // 展开态菜单出现时原按钮只剩圆环，不填底色。
        XCTAssertEqual(controller.inputBar.layer.borderWidth, 0)
        let ring = try XCTUnwrap(original.layer.sublayers?.compactMap { layer in
            layer as? CAShapeLayer
        }.first)
        XCTAssertEqual(ring.fillColor, UIColor.clear.cgColor)
        // 原按钮行选中时圆环放大，选中其他行时缩回输入栏里的原尺寸。
        XCTAssertEqual(controller.quickActionsView?.highlightedIndex, 0)
        XCTAssertEqual(ring.transform.m11, 1.25)
        let arrow = try XCTUnwrap(controller.quickActionsView?.subviews.first?.subviews.first?.subviews.compactMap { view in
            view.subviews.first as? UIImageView
        }.first)
        XCTAssertEqual(arrow.transform.a, 1.1, accuracy: 0.001)
        let settingsPoint = CGPoint(
            x: expandedLayout.cardFrame.midX,
            y: expandedLayout.cardFrame.minY + expandedLayout.rowFrame(at: 1).midY
        )
        controller.quickActionsView?.highlightItem(at: settingsPoint)
        XCTAssertEqual(controller.quickActionsView?.highlightedIndex, 1)
        XCTAssertEqual(ring.transform.m11, 1)
        XCTAssertEqual(arrow.transform.a, 0.9, accuracy: 0.001)
        controller.dismissQuickActions()
        XCTAssertEqual(controller.inputBar.layer.borderWidth, 0)
        XCTAssertNotEqual(ring.fillColor, UIColor.clear.cgColor)
        XCTAssertEqual(original.layer.zPosition, 0)
        controller.inputBar.addAttachments([.image(jpegData: Data([0xFF, 0xD8]), id: "menu-layer")])
        let height = controller.inputBar.expandedHeight(forWidth: 360)
        controller.inputBar.setInputBarFrame(CGRect(x: 20, y: 740, width: 360, height: height), animation: .immediate)
        controller.showQuickActions(animated: false)
        let attachmentPanel = try XCTUnwrap(controller.quickActionsView)
        XCTAssertGreaterThan(attachmentPanel.layer.zPosition, controller.inputBar.attachmentStrip.layer.zPosition)
        XCTAssertGreaterThan(original.layer.zPosition, attachmentPanel.layer.zPosition)
        controller.dismissQuickActions()
    }

    @MainActor
    func testLongPressArrowFollowsBallSideInBothStates() throws {
        let controller = AppAgentViewController()
        controller.registersDecisionCardController = false
        controller.view.frame = bounds
        controller.view.layoutIfNeeded()

        let configuration = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        func render(_ image: UIImage) -> Data? {
            renderer.image { _ in
                image.draw(at: .zero)
            }.pngData()
        }

        let leftArrow = try XCTUnwrap(UIImage(systemName: "chevron.left", withConfiguration: configuration))
        let rightArrow = try XCTUnwrap(UIImage(systemName: "chevron.right", withConfiguration: configuration))
        let leftPixels = try XCTUnwrap(render(leftArrow))
        let rightPixels = try XCTUnwrap(render(rightArrow))
        XCTAssertNotEqual(leftPixels, rightPixels)

        controller.storedCollapsedInputBarPlacement = CGPoint(x: 8, y: -10)
        controller.collapseInputBar(animated: false)
        let expandOnLeft = try XCTUnwrap(controller.makeQuickActionsSnapshot().first?.imageProvider())
        XCTAssertEqual(render(expandOnLeft), rightPixels)
        controller.expandInputBar(animated: false)
        let collapseToLeft = try XCTUnwrap(controller.makeQuickActionsSnapshot().first?.imageProvider())
        XCTAssertEqual(render(collapseToLeft), leftPixels)

        controller.storedCollapsedInputBarPlacement = nil
        controller.collapseInputBar(animated: false)
        let expandOnRight = try XCTUnwrap(controller.makeQuickActionsSnapshot().first?.imageProvider())
        XCTAssertEqual(render(expandOnRight), leftPixels)
        controller.expandInputBar(animated: false)
        let collapseToRight = try XCTUnwrap(controller.makeQuickActionsSnapshot().first?.imageProvider())
        XCTAssertEqual(render(collapseToRight), rightPixels)
    }

    @MainActor
    func testSettingsRowFollowsHostSwitch() {
        let controller = AppAgentViewController()
        controller.registersDecisionCardController = false
        controller.quickActions = [
            AppAgentQuickAction(title: "宿主设置", imageProvider: {
                nil
            }, handler: { _ in
            })
        ]
        XCTAssertEqual(controller.makeQuickActionsSnapshot().map(\.title).suffix(2), ["宿主设置", "设置"])
        controller.includesSettingsQuickAction = false
        XCTAssertEqual(controller.makeQuickActionsSnapshot().map(\.title).dropFirst(), ["宿主设置"])
    }

    @MainActor
    func testMenuButtonKeepsItsCenterAndTextBoundaryWithDraftAndAttachment() {
        let bar = AppAgentInputBar(frame: CGRect(x: 0, y: 0, width: 360, height: 56))
        bar.layoutIfNeeded()
        assertExpandedButtonLayout(bar)
        // 扩大的四周留白直接命中原按钮，不再只接受内部40pt方格。
        XCTAssertTrue(bar.hitTest(CGPoint(x: 2, y: 2), with: nil) === bar.menuButton)
        XCTAssertEqual(bar.panStartRegionForTesting(at: CGPoint(x: 55, y: 2)), .menuButton)

        bar.text = Array(repeating: "多行草稿", count: 4).joined(separator: "\n")
        bar.setInputBarFrame(CGRect(x: 0, y: 0, width: 360, height: bar.expandedHeight(forWidth: 360)), animation: .immediate)
        XCTAssertGreaterThan(bar.bounds.height, 56)
        assertExpandedButtonLayout(bar)

        bar.addAttachments([.image(jpegData: Data([0xFF, 0xD8]), id: "menu-geometry")])
        bar.setInputBarFrame(CGRect(x: 0, y: 0, width: 360, height: bar.expandedHeight(forWidth: 360)), animation: .immediate)
        assertExpandedButtonLayout(bar)
        XCTAssertEqual(bar.attachmentStrip.frame.minX, 8)
    }

    @MainActor
    func testMenuPaddingDoesNotStealOtherButtonsDuringCompression() {
        let bar = AppAgentInputBar()
        let widths: [CGFloat] = [100, 140, 160, 240]
        for width in widths {
            bar.setInputBarFrame(CGRect(x: 0, y: 0, width: width, height: 56), animation: .immediate)
            XCTAssertEqual(bar.menuButton.bounds.size, CGSize(width: 56, height: 56))
            let point = CGPoint(x: 54, y: 28)
            if width == 100 {
                XCTAssertTrue(bar.hitTest(point, with: nil) === bar.plusButton)
                XCTAssertEqual(bar.panStartRegionForTesting(at: point), .bar)
                bar.setRunActive(true)
                XCTAssertTrue(bar.hitTest(point, with: nil) === bar.trailingActionButton)
                bar.setRunActive(false)
            } else if width == 140 {
                XCTAssertTrue(bar.hitTest(point, with: nil) === bar.inputSourceButton)
                XCTAssertEqual(bar.panStartRegionForTesting(at: point), .bar)
            } else {
                XCTAssertTrue(bar.hitTest(point, with: nil) === bar.menuButton)
            }
        }
    }

    @MainActor
    private func assertExpandedButtonLayout(_ bar: AppAgentInputBar, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(bar.menuButton.frame, CGRect(x: 0, y: bar.bounds.height - 56, width: 56, height: 56), file: file, line: line)
        XCTAssertEqual(bar.menuButton.center, CGPoint(x: 28, y: bar.bounds.height - 28), file: file, line: line)
        XCTAssertEqual(bar.inputAreaContainer.frame.minX, bar.menuButton.frame.maxX, file: file, line: line)
        XCTAssertEqual(bar.inputSourceButton.bounds.size, CGSize(width: 40, height: 40), file: file, line: line)
    }
}

#endif
