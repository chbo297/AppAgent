#if canImport(UIKit)
import UIKit
import XCTest
@testable import AppAgent

@MainActor
final class AppAgentQuickActionsCustomizationTests: XCTestCase {
    private func controller() -> AppAgentViewController {
        let controller = AppAgentViewController()
        controller.registersDecisionCardController = false
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        controller.inputBar.setInputBarFrame(CGRect(x: 326, y: 740, width: 56, height: 56), animation: .immediate)
        return controller
    }

    func testRegistrationIsLazyAndSnapshotKeepsNearestFirstOrder() throws {
        let controller = controller()
        var calls = 0
        controller.quickActions = (1...4).map { index in
            AppAgentQuickAction(
                title: "入口\(index)",
                imageProvider: {
                    calls += 1
                    return nil
                },
                handler: { _ in
                }
            )
        }
        XCTAssertEqual(calls, 0)
        controller.showQuickActions(animated: false)
        let panel = try XCTUnwrap(controller.quickActionsView)
        let layout = try XCTUnwrap(panel.layout)
        XCTAssertEqual(panel.actions.map(\.title), ["展开", "入口1", "入口2", "入口3", "入口4", "设置"])
        XCTAssertEqual(calls, 4)
        XCTAssertGreaterThan(layout.rowFrame(at: 1).midY, layout.rowFrame(at: 2).midY)
        let point = CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.minY + layout.rowFrame(at: 1).midY)
        panel.highlightItem(at: point)
        panel.highlightItem(at: point)
        XCTAssertEqual(calls, 4)
        controller.quickActions = []
        XCTAssertEqual(panel.actions.count, 6)
        controller.dismissQuickActions()
        controller.showQuickActions(animated: false)
        XCTAssertEqual(controller.quickActionsView?.actions.count, 2)
        controller.dismissQuickActions()
    }

    func testSelectionDismissesBeforeCallbackAndCancelDoesNotCall() throws {
        let controller = controller()
        let restingShadow = controller.inputBar.layer.shadowOpacity
        var received: [Date] = []
        controller.quickActions = [AppAgentQuickAction(
            title: "入口",
            imageProvider: {
                nil
            },
            handler: { [weak controller] date in
                XCTAssertNil(controller?.quickActionsView)
                XCTAssertEqual(controller?.inputBar.layer.shadowOpacity, restingShadow)
                received.append(date)
            }
        )]
        controller.showQuickActions(animated: false)
        XCTAssertEqual(controller.inputBar.layer.shadowOpacity, 0)
        let layout = try XCTUnwrap(controller.quickActionsView?.layout)
        let point = CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.minY + layout.rowFrame(at: 1).midY)
        let before = Date()
        controller.handleQuickActionsGesture(.init(phase: .ended, locationInHost: point))
        XCTAssertEqual(received.count, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(received.first), before)
        XCTAssertLessThanOrEqual(try XCTUnwrap(received.first), Date())
        controller.handleQuickActionsGesture(.init(phase: .ended, locationInHost: point))
        XCTAssertEqual(received.count, 1)
        controller.showQuickActions(animated: false)
        controller.handleQuickActionsGesture(.init(phase: .cancelled, locationInHost: point))
        XCTAssertEqual(received.count, 1)
    }

    func testTopAnchorOpensDownwardWithoutReversingRegistrationOrder() throws {
        let controller = controller()
        controller.inputBar.setInputBarFrame(CGRect(x: 8, y: 20, width: 56, height: 56), animation: .immediate)
        controller.quickActions = (1...4).map { index in
            AppAgentQuickAction(
                title: "入口\(index)",
                imageProvider: {
                    nil
                },
                handler: { _ in
                }
            )
        }
        controller.showQuickActions(animated: false)
        let panel = try XCTUnwrap(controller.quickActionsView)
        let layout = try XCTUnwrap(panel.layout)
        XCTAssertFalse(layout.growsUpward)
        XCTAssertLessThan(layout.rowFrame(at: 1).midY, layout.rowFrame(at: 2).midY)
        XCTAssertEqual(panel.actions.last?.title, "设置")
        let point = CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.minY + layout.rowFrame(at: 1).midY)
        panel.highlightItem(at: point)
        XCTAssertEqual(panel.highlightedAction?.title, "入口1")
        controller.dismissQuickActions()
    }

    func testOverflowOnlyCreatesVisibleImagesOnceAndReleasesOnDismiss() throws {
        let controller = controller()
        var calls = Array(repeating: 0, count: 30)
        weak var lastImage: UIImage?
        controller.quickActions = (0..<30).map { index in
            AppAgentQuickAction(
                title: "入口\(index + 1)",
                imageProvider: {
                    calls[index] += 1
                    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in
                        UIColor.red.setFill()
                        UIRectFill(CGRect(x: 0, y: 0, width: 4, height: 4))
                    }
                    lastImage = image
                    return image
                },
                handler: { _ in
                }
            )
        }
        XCTAssertEqual(calls.reduce(0, +), 0)
        var retainedPanel: AppAgentQuickActionsView?
        try autoreleasepool {
            controller.showQuickActions(animated: false)
            let panel = try XCTUnwrap(controller.quickActionsView)
            retainedPanel = panel
            let layout = try XCTUnwrap(panel.layout)
            XCTAssertGreaterThanOrEqual(layout.cardFrame.minY, controller.view.safeAreaInsets.top + 8)
            XCTAssertLessThanOrEqual(layout.cardFrame.maxY, controller.view.bounds.maxY - 8)
            XCTAssertGreaterThan(layout.maximumContentOffset, 0)
            XCTAssertEqual(layout.rowFrame(at: 0).height, 56)
            XCTAssertEqual(calls[0], 1)
            XCTAssertEqual(calls[29], 0)
            panel.scrollList(by: -100_000)
            XCTAssertEqual(calls[29], 1)
            let farPoint = CGPoint(x: layout.cardFrame.midX, y: layout.cardFrame.minY + layout.listFrame.midY)
            XCTAssertGreaterThan(try XCTUnwrap(layout.itemIndex(at: farPoint, contentOffset: 0)), layout.visibleRowCount)
            panel.scrollList(by: 100_000)
            panel.scrollList(by: -100_000)
            XCTAssertTrue(calls.allSatisfy { count in
                count <= 1
            })
            XCTAssertNotNil(lastImage)
            controller.dismissQuickActions()
        }
        XCTAssertNotNil(retainedPanel)
        XCTAssertNil(lastImage, "即使测试保留面板对象，关闭也释放本次图片")
    }
}
#endif
