#if canImport(UIKit)
import XCTest
import BOUIKit
@testable import AppAgent

/// ChatPanel 业务几何与 BODragScroll 接线测试；运动物理由 BODragScroll 自身测试覆盖。
@MainActor
final class AppAgentChatPanelGeometryTests: XCTestCase {

    private let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
    private let safeAreaInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
    private let inputBarExpandedFrame = CGRect(x: 12, y: 762, width: 369, height: 56)

    /// 生产默认走真实 session → agent → 模型（77ec512 起关闭了固定假回复）。
    func testViewControllerUsesRealSessionByDefault() {
        XCTAssertFalse(AppAgentViewController().usesFixedDebugReply)
    }

    // MARK: - 展示状态上报（宿主据此知道被挡住了什么）

    /// 收集 `appAgentUIStateDidChange` 的假宿主。
    private final class UIStateSpy: AppAgentUIDelegate {
        var states: [AppAgentUIState] = []
        func appAgentUIStateDidChange(_ state: AppAgentUIState) {
            states.append(state)
        }
    }

    private func makeLaidOutViewController() -> AppAgentViewController {
        let viewController = AppAgentViewController()
        viewController.view.frame = bounds
        viewController.loadViewIfNeeded()
        viewController.view.layoutIfNeeded()
        return viewController
    }

    /// 输入栏与对话面板都要出现在遮挡列表里，且面板给的是**可见区**（viewport），
    /// 不是那块铺满控制器的内容画布。
    func testUIStateReportsInputBarAndChatPanelAreas() throws {
        let viewController = makeLaidOutViewController()
        let state = viewController.uiState

        let inputBarFrame = try XCTUnwrap(state.inputBarFrame)
        XCTAssertEqual(inputBarFrame, viewController.inputBar.frame)

        let panelFrame = try XCTUnwrap(state.chatPanelFrame, "面板可见区必须报给宿主")
        XCTAssertGreaterThan(panelFrame.height, 0)
        XCTAssertLessThan(
            panelFrame.height,
            viewController.view.bounds.height,
            "报的应是裁切后的可见区，不是铺满控制器的内容画布"
        )
        XCTAssertTrue(
            state.occludedUnion.contains(inputBarFrame),
            "并集必须覆盖每一块区域"
        )
    }

    /// 竖向拖拽把面板拉高：报出来的面板高度跟着变，且原因是面板高度而不是输入栏。
    func testChatPanelHeightChangeIsReportedWithPanelReason() throws {
        let viewController = makeLaidOutViewController()
        let spy = UIStateSpy()
        viewController.uiDelegate = spy

        // 先落到一个中间展示高度（默认状态下 viewport 已经是满高，再加只会被 bounds 夹掉）。
        viewController.chatPanelView.updateDisplayHeight(
            300,
            minimumDisplayHeight: 120,
            compactTransitionStartDisplayHeight: 300,
            compactHeight: AppAgentInputBarMetrics.barHeight
        )
        let before = try XCTUnwrap(viewController.uiState.chatPanelFrame)
        spy.states.removeAll()

        // BODragScroll 发布展示高度的那条入口，等价于用户把面板拖高。
        viewController.chatPanelView.updateDisplayHeight(
            500,
            minimumDisplayHeight: 120,
            compactTransitionStartDisplayHeight: 300,
            compactHeight: AppAgentInputBarMetrics.barHeight
        )

        let after = try XCTUnwrap(viewController.uiState.chatPanelFrame)
        XCTAssertGreaterThan(after.height, before.height, "拖高后面板可见区必须变高")
        XCTAssertTrue(spy.states.isEmpty)
        let coordinator = viewController.chatPanelCoordinator
        for _ in 0..<2 {
            coordinator.dragScrollView(coordinator.dragScrollView, didBecomeIdleAtDisplayHeight: 500)
        }
        XCTAssertEqual(spy.states.map(\.reason), [.chatPanelHeightPan])
        XCTAssertEqual(spy.states.first?.chatPanelFrame, after)
    }

    func testInputBarGesturesPublishOnlyTheirFinalOcclusion() throws {
        let defaults = UserDefaults.standard
        let placementKey = AppAgentUserDefaultsInputBarLayoutStore.collapsedPlacementKey
        let originalPlacement = defaults.object(forKey: placementKey)
        defer {
            defaults.set(originalPlacement, forKey: placementKey)
        }

        // 从默认位置开始，避免历史位置已在右上角，拖动松手后回到原位而没有几何变化。
        let controller = makeLaidOutViewController()
        controller.storedCollapsedInputBarPlacement = nil
        let bar = controller.inputBar
        let spy = UIStateSpy()
        controller.uiDelegate = spy
        let expanded = bar.frame
        spy.states.removeAll()

        controller.inputBar(
            bar, wantsFrame: CGRect(
                x: expanded.minX + 50, y: expanded.minY,
                width: expanded.width - 50, height: expanded.height
            ), panKind: .expandedResize
        )
        XCTAssertFalse(bar.frame.isApproximatelyEqual(to: expanded))
        controller.notifyUIStateChangeIfNeeded(reason: .layout)
        XCTAssertTrue(spy.states.isEmpty)

        controller.inputBar(
            bar, didEndFramePan: .init(
                kind: .expandedResize, velocity: CGPoint(x: 1400, y: 0),
                frame: bar.frame, didHoldNearFinalPosition: false
            )
        )
        XCTAssertTrue(bar.isCollapsed)
        XCTAssertEqual(spy.states.map(\.reason), [.collapse])

        let originalBall = bar.frame
        spy.states.removeAll()
        controller.inputBar(bar, wantsFrame: originalBall.offsetBy(dx: 35, dy: -100), panKind: .collapsedMove)
        XCTAssertFalse(bar.frame.isApproximatelyEqual(to: originalBall))
        controller.notifyUIStateChangeIfNeeded(reason: .layout)
        XCTAssertTrue(spy.states.isEmpty)

        controller.inputBar(
            bar, didEndFramePan: .init(
                kind: .collapsedMove, velocity: .zero, frame: bar.frame, didHoldNearFinalPosition: true
            )
        )
        XCTAssertEqual(spy.states.map(\.reason), [.collapsedMoveResolution])
        XCTAssertEqual(spy.states.last?.frame(of: .inputBar), controller.uiState.frame(of: .inputBar))
    }

    func testAttachmentMovementPublishesOnlyAfterIdle() async throws {
        let controller = makeLaidOutViewController()
        let spy = UIStateSpy()
        controller.uiDelegate = spy
        spy.states.removeAll()
        let panel = controller.attachmentPanelCoordinator

        controller.inputBar.showAttachmentPanel()
        XCTAssertNotNil(controller.uiState.frame(of: .attachmentPanel))
        XCTAssertTrue(spy.states.isEmpty)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        XCTAssertEqual(spy.states.map(\.reason), [.attachmentPanel])
        XCTAssertEqual(spy.states.last?.frame(of: .attachmentPanel), controller.uiState.frame(of: .attachmentPanel))

        spy.states.removeAll()
        controller.inputBar.toggleAttachmentPanel()
        XCTAssertTrue(panel.containerView.isHidden)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        XCTAssertEqual(spy.states.map(\.reason), [.attachmentPanel])
        XCTAssertNil(spy.states.last?.frame(of: .attachmentPanel))
    }

    /// 同一份画面不重复报：判等只看几何与显隐，reason 不参与。
    func testIdenticalGeometryIsNotReportedTwice() {
        let viewController = makeLaidOutViewController()
        let spy = UIStateSpy()
        viewController.uiDelegate = spy
        let baseline = spy.states.count

        viewController.notifyUIStateChangeIfNeeded(reason: .layout)
        viewController.notifyUIStateChangeIfNeeded(reason: .keyboard)

        XCTAssertEqual(spy.states.count, baseline, "几何没变就不该再报")
    }

    func testReplacingUIDelegateReceivesCurrentGeometryOnce() {
        let viewController = makeLaidOutViewController()
        let original = UIStateSpy()
        viewController.uiDelegate = original
        let replacement = UIStateSpy()
        viewController.uiDelegate = replacement

        XCTAssertEqual(replacement.states.count, 1, "新观察者必须收到当前遮挡状态")
        XCTAssertEqual(replacement.states.first?.areas, viewController.uiState.areas)
        viewController.uiDelegate = replacement
        viewController.notifyUIStateChangeIfNeeded(reason: .layout)
        XCTAssertEqual(replacement.states.count, 1, "同一个观察者仍按几何去重")
    }

    /// 输入栏收到底时面板按 ease-out 淡出：宿主要能看出「透明了、其实不再遮挡」。
    func testCollapsedInputBarFadesChatPanelOpacity() throws {
        let viewController = makeLaidOutViewController()
        viewController.collapseInputBar(animated: false)
        viewController.view.layoutIfNeeded()

        let state = viewController.uiState
        XCTAssertTrue(state.isInputBarCollapsed)
        let panelOpacity = state.areas.first { $0.kind == .chatPanel }?.opacity ?? 0
        XCTAssertLessThan(panelOpacity, 0.5, "收起态面板已经淡出，不该报成实心遮挡")
    }

    /// 固定假回复只在宿主显式打开时生效（脱离模型联调 UI 用）。
    func testFixedDebugReplyIsAppendedImmediatelyWhenExplicitlyEnabled() {
        let viewController = AppAgentViewController()
        viewController.usesFixedDebugReply = true
        viewController.loadViewIfNeeded()

        viewController.dispatchOutgoingMessage(text: "测试消息")

        XCTAssertEqual(viewController.chatMessages.count, 2)
        XCTAssertEqual(viewController.chatMessages[0].role, .user)
        XCTAssertEqual(viewController.chatMessages[0].text, "测试消息")
        XCTAssertEqual(viewController.chatMessages[1].role, .assistant)
        XCTAssertEqual(viewController.chatMessages[1].text, "收到了")
        XCTAssertEqual(viewController.chatMessages[1].status, .complete)
    }


    func testRegularGeometryProducesExpectedPanelAndDetents() throws {
        let geometry = try XCTUnwrap(makeGeometry())

        XCTAssertEqual(geometry.panelSize.width, bounds.width, accuracy: 0.5)
        XCTAssertEqual(
            geometry.maximumDisplayHeight,
            bounds.height - safeAreaInsets.top + AppAgentChatPanelGeometry.dragHandleAreaHeight,
            accuracy: 0.5
        )
        XCTAssertEqual(geometry.panelSize.height, geometry.maximumDisplayHeight, accuracy: 0.5)
        XCTAssertEqual(
            bounds.height - geometry.maximumDisplayHeight
                + AppAgentChatPanelGeometry.dragHandleAreaHeight,
            safeAreaInsets.top,
            accuracy: 0.5
        )
        XCTAssertEqual(
            geometry.peekHeight,
            34 + AppAgentInputBarMetrics.barHeight + AppAgentChatPanelGeometry.dragHandleAreaHeight,
            accuracy: 0.5
        )
        XCTAssertEqual(
            geometry.halfHeight,
            (geometry.peekHeight + geometry.maximumDisplayHeight) / 2,
            accuracy: 0.5
        )
        XCTAssertEqual(geometry.halfHeight, 469.5, accuracy: 0.001)
        XCTAssertEqual(
            bounds.height - geometry.peekHeight + AppAgentChatPanelGeometry.dragHandleAreaHeight,
            inputBarExpandedFrame.minY,
            accuracy: 0.5
        )
        XCTAssertEqual(
            geometry.detentHeights,
            [geometry.peekHeight, geometry.halfHeight, geometry.maximumDisplayHeight]
        )
    }

    func testPanelWidthNeverExceedsViewport() throws {
        let geometry = try XCTUnwrap(
            AppAgentChatPanelGeometry(
                bounds: bounds,
                safeAreaInsets: safeAreaInsets
            )
        )

        XCTAssertEqual(geometry.panelSize.width, bounds.width, accuracy: 0.5)
    }

    /// 宽屏 inputBar 有最大宽度：面板宽度 = inputBar 宽度 + 两侧外扩，收到 peek 时与 inputBar 等宽；
    /// 宽窄切换（旋转 / 分屏）后面板与 inputBar 仍对齐。
    func testPanelWidthFollowsInputBarMaximumWidthAcrossSizeChanges() {
        let viewController = AppAgentViewController()
        viewController.loadViewIfNeeded()
        let outset = AppAgentChatPanelContainerLayout.horizontalOutset

        for size in [CGSize(width: 1_024, height: 768), bounds.size, CGSize(width: 852, height: 393)] {
            viewController.view.frame = CGRect(origin: .zero, size: size)
            viewController.view.setNeedsLayout()
            viewController.view.layoutIfNeeded()

            let inputBarFrame = viewController.inputBar.frame
            let panelView = viewController.chatPanelView
            let panelFrame = panelView.convert(panelView.bounds, to: viewController.view)
            XCTAssertEqual(panelFrame.width, min(size.width, inputBarFrame.width + outset * 2), accuracy: 0.5, "\(size)")
            XCTAssertEqual(panelFrame.midX, inputBarFrame.midX, accuracy: 0.5, "\(size)")

            let compactLayout = AppAgentChatPanelContentLayout(
                bounds: panelView.bounds,
                displayHeight: 0,
                minimumDisplayHeight: 0,
                compactTransitionStartDisplayHeight: 0
            )
            XCTAssertEqual(compactLayout.viewportFrame.width, inputBarFrame.width, accuracy: 0.5, "\(size)")
        }
    }

    func testCompactHeightClampsAndDeduplicatesOverlappingDetents() throws {
        let geometry = try XCTUnwrap(
            AppAgentChatPanelGeometry(
                bounds: CGRect(x: 0, y: 0, width: 320, height: 100),
                safeAreaInsets: UIEdgeInsets(top: 20, left: 0, bottom: 34, right: 0)
            )
        )

        XCTAssertEqual(geometry.peekHeight, 100, accuracy: 0.5)
        XCTAssertEqual(geometry.halfHeight, 100, accuracy: 0.5)
        XCTAssertEqual(geometry.maximumDisplayHeight, 100, accuracy: 0.5)
        XCTAssertEqual(geometry.detentHeights, [100])
        XCTAssertEqual(
            geometry.nearestDetent(to: 100, preferredDetent: .half),
            .half
        )
        XCTAssertEqual(
            geometry.nearestDetent(to: 100, preferredDetent: .full),
            .full
        )
    }

    func testHalfHeightBisectsAvailableTravelInShortWindow() throws {
        let geometry = try XCTUnwrap(
            AppAgentChatPanelGeometry(
                bounds: CGRect(x: 0, y: 0, width: 320, height: 200),
                safeAreaInsets: UIEdgeInsets(top: 20, left: 0, bottom: 34, right: 0)
            )
        )

        XCTAssertEqual(geometry.peekHeight, 118, accuracy: 0.001)
        XCTAssertEqual(geometry.halfHeight, 159, accuracy: 0.001)
        XCTAssertEqual(geometry.maximumDisplayHeight, 200, accuracy: 0.001)
        XCTAssertEqual(geometry.detentHeights, [118, 159, 200])
    }

    func testShortWindowKeepsDistinctHalfAndFullDetents() throws {
        let geometry = try XCTUnwrap(
            AppAgentChatPanelGeometry(
                bounds: CGRect(x: 0, y: 0, width: 320, height: 140),
                safeAreaInsets: UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0)
            )
        )

        XCTAssertEqual(geometry.peekHeight, 84, accuracy: 0.001)
        XCTAssertEqual(geometry.halfHeight, 112, accuracy: 0.001)
        XCTAssertEqual(geometry.maximumDisplayHeight, 140, accuracy: 0.001)
        XCTAssertEqual(geometry.detentHeights, [84, 112, 140])
        XCTAssertEqual(geometry.nearestDetent(to: 140, preferredDetent: .half), .full)
    }

    func testNearestDetentAndClampingUseCurrentGeometry() throws {
        let geometry = try XCTUnwrap(makeGeometry())

        XCTAssertEqual(geometry.nearestDetent(to: geometry.peekHeight + 2), .peek)
        XCTAssertEqual(geometry.nearestDetent(to: geometry.halfHeight + 2), .half)
        XCTAssertEqual(geometry.nearestDetent(to: geometry.maximumDisplayHeight - 2), .full)
        XCTAssertEqual(geometry.clampedDisplayHeight(-100), geometry.peekHeight)
        XCTAssertEqual(geometry.clampedDisplayHeight(10_000), geometry.maximumDisplayHeight)
    }

    func testListViewportFollowsVisibleDisplayHeight() {
        let listView = AppAgentChatMessageListView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 700)
        )

        XCTAssertTrue(
            listView.updateVisibleArea(visibleHeight: 350, bottomInset: 100)
        )
        // 视口与展示区等高；被裁掉的面板高度不再折进 inset。
        XCTAssertEqual(listView.participantScrollView.bounds.height, 350, accuracy: 0.5)
        XCTAssertFalse(
            listView.updateVisibleArea(visibleHeight: 350, bottomInset: 100)
        )

        XCTAssertTrue(
            listView.updateVisibleArea(visibleHeight: 700, bottomInset: 100)
        )
        XCTAssertEqual(listView.participantScrollView.bounds.height, 700, accuracy: 0.5)
    }

    func testFirstLoadAlignsContentBottomEvenWithEstimatedRowHeights() throws {
        let listView = AppAgentChatMessageListView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 700)
        )
        // 长短不一的消息：自动行高下首屏 contentSize 只是按 estimatedRowHeight 估的，
        // 只对齐一趟会停在离底几百 pt 的位置（启动时看到的就是这个）。
        listView.setMessages(
            // 尾行用用户消息，验证无 assistant 占位空白时仍对齐真实底部。
            (0..<41).map { index in
                ChatMessage(
                    role: index.isMultiple(of: 2) ? .user : .assistant,
                    text: String(repeating: "内容 \(index) ", count: index % 7 + 1)
                )
            }
        )
        listView.updateVisibleArea(visibleHeight: 480, bottomInset: 90)
        listView.layoutIfNeeded()

        let tableView = listView.participantScrollView
        tableView.layoutIfNeeded()
        try XCTSkipIf(
            tableView.contentSize.height < 1_200,
            "行高未展开，本用例依赖 tableView 已算出内容高度"
        )
        XCTAssertEqual(
            tableView.contentOffset.y,
            tableView.bo_maximumContentOffsetY,
            accuracy: 0.5,
            "首屏必须对齐到内容底部"
        )
    }

    func testContentHeightEqualsSumOfSelfMeasuredRowHeights() throws {
        let listView = AppAgentChatMessageListView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 700)
        )
        let messages = (0..<25).map { index in
            ChatMessage(
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: String(repeating: "长度不一的内容 \(index) ", count: index % 5 + 1)
            )
        }
        listView.setMessages(messages)
        listView.updateVisibleArea(visibleHeight: 480, bottomInset: 90)
        listView.layoutIfNeeded()

        let tableView = listView.participantScrollView
        tableView.layoutIfNeeded()
        try XCTSkipIf(
            tableView.contentSize.height < 400,
            "行高未展开，本用例依赖 tableView 已算出内容高度"
        )

        // 关掉估算之后 contentSize 必须等于逐行精确高度之和；有估算参与就会对不上。
        let table = try XCTUnwrap(tableView as? UITableView)
        let delegate = try XCTUnwrap(table.delegate)
        let summedHeight = (0..<messages.count).reduce(into: CGFloat(0)) { total, row in
            total += delegate.tableView?(table, heightForRowAt: IndexPath(row: row, section: 0)) ?? 0
        }
        XCTAssertEqual(table.contentSize.height, summedHeight, accuracy: 0.5)
    }

    func testLatestReplyStartsAt400GrowsBy70AndKeepsHeightWhenDone() throws {
        let listView = AppAgentChatMessageListView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 700)
        )
        let step = AppAgentChatMessageListView.latestReplyHeightStep
        var streaming = ChatMessage(role: .assistant, text: "开始", status: .streaming)
        installLegacy400LatestReplyFixture(on: listView)
        listView.setMessages([ChatMessage(role: .user, text: "问题"), streaming])
        listView.updateVisibleArea(visibleHeight: 480, bottomInset: 90)
        listView.layoutIfNeeded()

        let table = try XCTUnwrap(listView.participantScrollView as? UITableView)
        func tailHeight() -> CGFloat {
            table.layoutIfNeeded()
            return listView.messageFrame(at: 1).height
        }

        // 基准是 400，不是向上取整到 70 的倍数（420）。
        let shortHeight = tailHeight()
        XCTAssertEqual(shortHeight, 400)

        // 同一个台阶里继续吐字：行高不变（宿主据此跳过 reloadRows）。
        streaming.text = "开始，再多两个字"
        listView.updateMessage(text: streaming.text, status: .streaming, messageID: listView.messages[1].id)
        XCTAssertEqual(tailHeight(), shortHeight, accuracy: 0.5)

        // 文本长到跨过台阶：行高抬一格以上，且仍是台阶整数倍。
        let longText = String(repeating: "很长的流式内容，用来把回复撑过一个台阶。\n\n", count: 30)
        listView.updateMessage(text: longText, status: .streaming, messageID: listView.messages[1].id)
        let grownHeight = tailHeight()
        XCTAssertGreaterThan(grownHeight, shortHeight)
        XCTAssertEqual((grownHeight - 400).truncatingRemainder(dividingBy: step), 0, accuracy: 0.5)
        let precise = ChatMessageHeightCache().height(for: listView.messages[1], width: table.bounds.width)
        XCTAssertGreaterThanOrEqual(grownHeight, precise)
        XCTAssertLessThan(grownHeight - precise, step)

        // 成功、失败及内容缩短均不能让最新回复缩高。
        listView.updateMessage(text: longText, status: .complete, messageID: listView.messages[1].id)
        XCTAssertEqual(tailHeight(), grownHeight)
        listView.updateMessage(text: "失败", status: .error, messageID: listView.messages[1].id)
        XCTAssertEqual(tailHeight(), grownHeight)
        listView.append(ChatMessage(role: .user, text: "下一问"), followLatest: false)
        XCTAssertEqual(tailHeight(), ChatMessageHeightCache().height(
            for: listView.messages[1], width: table.bounds.width
        ))
        XCTAssertLessThan(tailHeight(), 400)
        listView.append(ChatMessage(role: .assistant, text: "", status: .streaming), followLatest: false)
        table.layoutIfNeeded()
        XCTAssertEqual(listView.messageFrame(at: 3).height, 400)
    }

    func testStreamingActivityUsesSameHeightStepsAndKeepsVisibleCellWithinStep() throws {
        let list = AppAgentChatMessageListView(frame: CGRect(x: 0, y: 0, width: 320, height: 700))
        var timeline = AppAgentActivityTimeline()
        timeline.setStage(.streaming)
        timeline.appendThinking("分析")
        let message = ChatMessage(role: .assistant, text: "", status: .streaming,
                                  activity: timeline, isActivityExpanded: true)
        installLegacy400LatestReplyFixture(on: list)
        list.setMessages([message])
        list.layoutIfNeeded()
        let table = try XCTUnwrap(list.participantScrollView as? UITableView)
        table.layoutIfNeeded()
        func height() -> CGFloat {
            table.layoutIfNeeded()
            return list.messageFrame(at: 0).height
        }
        let initialHeight = height()
        let cell = list.visibleMessageCell(at: 0)
        let size = table.contentSize
        let offset = table.contentOffset
        timeline.appendThinking("中")
        list.updateActivity(timeline, messageID: message.id)
        XCTAssertEqual(height(), initialHeight)
        XCTAssertEqual(table.contentSize, size)
        XCTAssertEqual(table.contentOffset, offset)
        if let cell {
            XCTAssertTrue(list.visibleMessageCell(at: 0) === cell, "同台阶只重配原 cell，不 reloadRows")
        }

        timeline.appendThinking(String(repeating: "\n继续分析新的细节", count: 15))
        list.updateActivity(timeline, messageID: message.id)
        let grown = height()
        XCTAssertEqual(initialHeight, 400)
        XCTAssertEqual(grown, initialHeight, "过程区超高后内部滚动，不撑高整行")
        timeline.finish()
        list.updateActivity(timeline, expanded: false, messageID: message.id)
        list.updateMessage(text: "处理完成", status: .complete, messageID: message.id)
        let precise = ChatMessageHeightCache().height(for: list.messages[0], width: table.bounds.width)
        XCTAssertEqual(height(), grown)
        XCTAssertGreaterThan(height(), precise)
    }

    func testViewportHeightChangeNeverRewritesContentOffset() throws {
        let listView = AppAgentChatMessageListView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 700)
        )
        listView.setMessages((0..<40).map { ChatMessage(role: .user, text: "消息 \($0)") })
        listView.updateVisibleArea(visibleHeight: 700, bottomInset: 90)
        listView.layoutIfNeeded()
        let tableView = listView.participantScrollView
        tableView.layoutIfNeeded()
        try XCTSkipIf(
            tableView.contentSize.height < 1_200,
            "行高未展开，本用例依赖 tableView 已算出内容高度"
        )

        // 停在中间（不贴底），排除「贴底跟随」这一路的写入。
        tableView.contentOffset.y = 300

        // 写权在宿主：只改视口高度，不做任何 offset 校正。
        listView.updateVisibleArea(visibleHeight: 500, bottomInset: 90)

        XCTAssertEqual(tableView.bounds.height, 500, accuracy: 0.5)
        XCTAssertEqual(tableView.contentOffset.y, 300, accuracy: 0.5)

        // 再变一次高度同样一个字节都不写：组合轴自己已经把面板位移折进内部 offset。
        listView.updateVisibleArea(visibleHeight: 380, bottomInset: 90)

        XCTAssertEqual(tableView.bounds.height, 380, accuracy: 0.5)
        XCTAssertEqual(tableView.contentOffset.y, 300, accuracy: 0.5)
    }

    func testCoordinatorInstallsFixedPanelAndStartsAtHalfDetent() throws {
        let coordinator = AppAgentChatPanelCoordinator()
        coordinator.updateLayout(
            bounds: bounds,
            safeAreaInsets: safeAreaInsets
        )
        let geometry = try XCTUnwrap(makeGeometry())

        XCTAssertTrue(coordinator.dragScrollView.panelView === coordinator.panelView)
        XCTAssertFalse(coordinator.dragScrollView.clipsToBounds)
        // 内部优先：手指落在列表里就由列表自己滚，面板不参与联动，列表 offset 永远归宿主；
        // 上下橡皮筋都归内部列表，卡片自身不外拉。
        XCTAssertEqual(coordinator.dragScrollView.configuration.handoff.mode, .innerFirst)
        XCTAssertFalse(coordinator.dragScrollView.configuration.bounce.allowsPanelTopBounce)
        XCTAssertFalse(coordinator.dragScrollView.configuration.bounce.allowsPanelBottomBounce)
        XCTAssertEqual(coordinator.dragScrollView.configuration.bounce.preferredTopOwner, .innerScrollView)
        XCTAssertEqual(coordinator.dragScrollView.configuration.bounce.preferredBottomOwner, .innerScrollView)
        // 滑动列表与拖动面板都不联动收键盘。
        XCTAssertEqual(coordinator.panelView.listView.participantScrollView.keyboardDismissMode, .none)
        XCTAssertEqual(coordinator.dragScrollView.keyboardDismissMode, .none)
        XCTAssertEqual(coordinator.dragScrollView.minimumDisplayHeight ?? -1, geometry.peekHeight, accuracy: 0.5)
        XCTAssertEqual(coordinator.dragScrollView.detentHeights, geometry.detentHeights)
        XCTAssertEqual(coordinator.panelView.bounds.size.width, geometry.panelSize.width, accuracy: 0.5)
        XCTAssertEqual(coordinator.panelView.bounds.size.height, geometry.panelSize.height, accuracy: 0.5)
        XCTAssertEqual(coordinator.dragScrollView.displayHeight, geometry.halfHeight, accuracy: 0.5)
        XCTAssertEqual(coordinator.dragScrollView.displayHeight, 469.5, accuracy: 0.5)
        // 底部 inset 固定等于展开态 inputBar 白色背景顶部到屏幕底部的高度。
        XCTAssertEqual(
            geometry.listBottomInset,
            bounds.maxY - inputBarExpandedFrame.minY,
            accuracy: 0.5
        )
        // 列表视口高度 = 当前展示高度减去拖拽手柄区与导航栏。
        XCTAssertEqual(
            coordinator.panelView.listView.participantScrollView.bounds.height,
            geometry.halfHeight
                - AppAgentChatPanelGeometry.dragHandleAreaHeight
                - AppAgentChatPanelMetrics.navigationBarHeight,
            accuracy: 0.5
        )
    }

    func testCoordinatorProgrammaticMoveUsesBusinessDetent() async throws {
        let coordinator = AppAgentChatPanelCoordinator()
        coordinator.updateLayout(
            bounds: bounds,
            safeAreaInsets: safeAreaInsets
        )
        let geometry = try XCTUnwrap(makeGeometry())
        let halfDetentBottomInset = coordinator.panelView.listView.participantScrollView.contentInset.bottom

        coordinator.move(to: .peek, animated: false)
        await Task.yield()

        XCTAssertEqual(coordinator.dragScrollView.displayHeight, geometry.peekHeight, accuracy: 0.5)
        XCTAssertEqual(coordinator.panelView.viewportView.frame, CGRect(x: 12, y: 0, width: 369, height: 56))
        // 档位变化不动底部 inset。
        XCTAssertEqual(
            coordinator.panelView.listView.participantScrollView.contentInset.bottom,
            halfDetentBottomInset,
            accuracy: 0.5
        )
        // 视口下限是 half 档可视高度：收到 peek 也不再继续压缩 tableView。
        XCTAssertEqual(
            coordinator.panelView.listView.participantScrollView.bounds.height,
            geometry.halfHeight
                - AppAgentChatPanelGeometry.dragHandleAreaHeight
                - AppAgentChatPanelMetrics.navigationBarHeight,
            accuracy: 0.5
        )
    }

    func testCoordinatorUpdatesMetricsWithoutWaitingForIdleAfterTransactionlessDrag() async throws {
        let coordinator = AppAgentChatPanelCoordinator()
        coordinator.updateLayout(
            bounds: bounds,
            safeAreaInsets: safeAreaInsets
        )
        let geometry = try XCTUnwrap(makeGeometry())
        // iOS 下挂到 window 可让 tableView 完成正常布局；Catalyst 的 package test 尚未创建
        // NSApplication，此时提前构造 UIWindow 会触发 UIKit 的一致性异常，且本测试不依赖 window。
        var testWindow: UIWindow?
#if !targetEnvironment(macCatalyst)
        let window = UIWindow(frame: bounds)
        window.addSubview(coordinator.dragScrollView)
        window.isHidden = false
        testWindow = window
#endif
        defer { testWindow?.isHidden = true }
        let fixedBottomInset = geometry.listBottomInset
        let fixedTopAreaHeight = AppAgentChatPanelGeometry.dragHandleAreaHeight
            + AppAgentChatPanelMetrics.navigationBarHeight

        coordinator.dragScrollView.scrollViewWillBeginDragging(coordinator.dragScrollView)
        let updatedBounds = CGRect(x: 0, y: 0, width: 393, height: 900)
        let updatedGeometry = try XCTUnwrap(
            AppAgentChatPanelGeometry(
                bounds: updatedBounds,
                safeAreaInsets: safeAreaInsets
            )
        )
        coordinator.updateLayout(
            bounds: updatedBounds,
            safeAreaInsets: safeAreaInsets
        )
        let expectedVisibleHeight = max(
            coordinator.dragScrollView.displayHeight,
            updatedGeometry.halfHeight
        ) - fixedTopAreaHeight

        XCTAssertEqual(
            coordinator.panelView.listView.participantScrollView.bounds.height,
            expectedVisibleHeight,
            accuracy: 0.5
        )
        // 安全区与 bar 高度没变，底部 inset 也就不变：它不参与面板/布局变化。
        XCTAssertEqual(updatedGeometry.listBottomInset, fixedBottomInset, accuracy: 0.5)

        coordinator.dragScrollView.scrollViewDidEndDragging(
            coordinator.dragScrollView,
            willDecelerate: false
        )
        let nextMainTurn = expectation(description: "no delayed idle settlement is required")
        DispatchQueue.main.async { nextMainTurn.fulfill() }
        await fulfillment(of: [nextMainTurn], timeout: 1)

        XCTAssertEqual(
            coordinator.panelView.listView.participantScrollView.bounds.height,
            expectedVisibleHeight,
            accuracy: 0.5
        )
    }

    func testCoordinatorPreservesMoveRequestedBeforeFirstLayout() throws {
        let coordinator = AppAgentChatPanelCoordinator()
        coordinator.move(to: .full, animated: false)
        coordinator.updateLayout(
            bounds: bounds,
            safeAreaInsets: safeAreaInsets
        )
        let geometry = try XCTUnwrap(makeGeometry())

        XCTAssertEqual(
            coordinator.dragScrollView.displayHeight,
            geometry.maximumDisplayHeight,
            accuracy: 0.5
        )
    }

    func testRestingDetentsSurviveRotationInBothDirections() throws {
        let landscape = CGRect(x: 0, y: 0, width: 852, height: 393)
        let insets = UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)
        let coordinator = AppAgentChatPanelCoordinator()
        let drag = coordinator.dragScrollView
        drag.frame = bounds
        coordinator.updateLayout(bounds: bounds, safeAreaInsets: safeAreaInsets)
        for detent in AppAgentChatPanelDetent.allCases {
            coordinator.move(to: detent, animated: false)
            coordinator.dragScrollView(drag, didBecomeIdleAtDisplayHeight: drag.displayHeight)
            for (frame, safeArea) in [(landscape, insets), (bounds, safeAreaInsets)] {
                var oldHeight = drag.displayHeight
                let geometry = try XCTUnwrap(AppAgentChatPanelGeometry(bounds: frame, safeAreaInsets: safeArea))
                coordinator.updateLayout(bounds: frame, safeAreaInsets: safeArea)
                drag.frame = frame
                drag.layoutIfNeeded()
                let expected = geometry.height(for: detent)
                XCTAssertEqual(drag.panelView?.bounds.size, geometry.panelSize)
                XCTAssertEqual(coordinator.panelView.contentAreaView.bounds.height,
                               geometry.panelSize.height - AppAgentChatPanelGeometry.dragHandleAreaHeight,
                               accuracy: 0.5)
                XCTAssertEqual(coordinator.currentDetent, detent)
                XCTAssertEqual(drag.displayHeight, expected, accuracy: 0.5)
                XCTAssertFalse(coordinator.pendingMessageRefresh)
                _ = coordinator.dragScrollView(drag, sizeFor: coordinator.panelView,
                                               firstLayout: false, proposedDisplayHeight: &oldHeight)
                XCTAssertEqual(oldHeight, expected, accuracy: 0.5)
            }
        }
    }

    func testViewportResizeBeforeControllerLayoutResizesEmbeddedPanel() throws {
        let coordinator = AppAgentChatPanelCoordinator()
        let drag = coordinator.dragScrollView
        drag.frame = bounds
        coordinator.updateLayout(bounds: bounds, safeAreaInsets: .zero)
        let landscape = CGRect(x: 0, y: 0, width: 852, height: 393)
        for detent in [AppAgentChatPanelDetent.half, .peek] {
            coordinator.move(to: detent, animated: false)
            for frame in [landscape, bounds] {
                // UIKit 先布局画布，控制器稍后才交付这一方向的安全区和输入栏宽度。
                drag.frame = frame
                drag.layoutIfNeeded()
                let expected = try XCTUnwrap(AppAgentChatPanelGeometry(bounds: frame, safeAreaInsets: .zero))
                XCTAssertEqual(drag.panelView?.bounds.size, expected.panelSize)
                XCTAssertEqual(drag.detentHeights, expected.detentHeights)
                XCTAssertEqual(drag.displayHeight, expected.height(for: detent), accuracy: 0.5)
                let listHeight = expected.halfHeight - AppAgentChatPanelGeometry.dragHandleAreaHeight
                    - AppAgentChatPanelMetrics.navigationBarHeight
                XCTAssertEqual(coordinator.panelView.listView.participantScrollView.bounds.height,
                               listHeight, accuracy: 0.5)
                coordinator.updateLayout(bounds: frame, safeAreaInsets: .zero)
            }
        }
    }

    func testAttachmentInputPreservesThreeChatDetents() throws {
        let controller = makeLaidOutViewController()
        controller.inputBar.showAttachmentPanel()
        controller.view.layoutIfNeeded()
        let chat = controller.chatPanelCoordinator
        XCTAssertEqual(chat.dragScrollView.detentHeights.count, 3)
        chat.move(to: .full, animated: false)
        XCTAssertEqual(chat.currentDetent, .full)
        controller.inputBar.hideAttachmentPanel(showKeyboard: false)
        XCTAssertEqual(chat.currentDetent, .full)
    }

    func testCoordinatorGeometryChangePreservesLiveHeightInsteadOfSnappingToDetent() throws {
        let coordinator = AppAgentChatPanelCoordinator()
        coordinator.updateLayout(
            bounds: bounds,
            safeAreaInsets: safeAreaInsets
        )
        let initialGeometry = try XCTUnwrap(makeGeometry())
        let liveHeight = initialGeometry.halfHeight + 37
        coordinator.dragScrollView.scroll(toDisplayHeight: liveHeight, animated: false)
        XCTAssertEqual(coordinator.dragScrollView.displayHeight, liveHeight, accuracy: 0.5)

        let updatedBounds = CGRect(x: 0, y: 0, width: 393, height: 900)
        let updatedGeometry = try XCTUnwrap(
            AppAgentChatPanelGeometry(
                bounds: updatedBounds,
                safeAreaInsets: safeAreaInsets
            )
        )
        coordinator.updateLayout(
            bounds: updatedBounds,
            safeAreaInsets: safeAreaInsets
        )

        XCTAssertEqual(
            coordinator.dragScrollView.displayHeight,
            updatedGeometry.clampedDisplayHeight(liveHeight),
            accuracy: 0.5
        )
        XCTAssertNotEqual(
            coordinator.dragScrollView.displayHeight,
            updatedGeometry.height(
                for: updatedGeometry.nearestDetent(to: liveHeight)
            ),
            accuracy: 0.5
        )
    }

    func testChatPanelContainerLayoutExpandedShowsEntireContainer() {
        let layout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: inputBarExpandedFrame,
            inputBarExpandedFrame: inputBarExpandedFrame
        )

        XCTAssertEqual(AppAgentChatPanelContainerLayout.horizontalOutset, 12, accuracy: 0.5)
        XCTAssertEqual(layout.containerFrame, bounds)
        XCTAssertEqual(layout.dragScrollFrame, bounds)
        XCTAssertEqual(
            inputBarExpandedFrame.width + AppAgentChatPanelContainerLayout.horizontalOutset * 2,
            layout.containerFrame.width,
            accuracy: 0.5
        )
        XCTAssertEqual(layout.panelAlpha, 1, accuracy: 0.001)
    }

    /// 画布 frame 的 writer 只能有一个：容器。
    ///
    /// coordinator 曾经也写一次（`origin: .zero`），只在「满宽 inputBar」时与容器目标值恰好相等；
    /// 横屏（左安全区）/ iPad 居中 / 拖窄过 inputBar 时两者相差 47~200pt，于是容器侧判等永远失败
    /// —— 每次布局都停掉在飞的动画，并给 scrollView 多夹一次承载展示高度的 contentOffset。
    func testCoordinatorDoesNotWriteDragScrollFrame() {
        let coordinator = AppAgentChatPanelCoordinator()
        let sentinel = CGRect(x: -123, y: -45, width: 320, height: 640)
        coordinator.dragScrollView.frame = sentinel

        coordinator.updateLayout(bounds: bounds, safeAreaInsets: safeAreaInsets)

        XCTAssertEqual(coordinator.dragScrollView.frame, sentinel)
    }

    /// 展开态 inputBar 不贴着左边时画布必须横向反向偏移，且容器写入的就是 layout 算出的值。
    func testContainerIsTheOnlyWriterOfOffsetDragScrollFrame() {
        let narrowedExpandedFrame = CGRect(
            x: 112,
            y: inputBarExpandedFrame.minY,
            width: 169,
            height: inputBarExpandedFrame.height
        )
        let layout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: narrowedExpandedFrame,
            inputBarExpandedFrame: narrowedExpandedFrame
        )
        XCTAssertEqual(
            layout.dragScrollFrame.minX,
            AppAgentChatPanelContainerLayout.horizontalOutset - narrowedExpandedFrame.minX,
            accuracy: 0.5
        )
        // 这种形态下画布目标不可能是 origin .zero —— 正是两个 writer 会打架的地方。
        XCTAssertNotEqual(layout.dragScrollFrame.minX, 0, accuracy: 0.5)

        let container = AppAgentChatPanelContainerView()
        let canvas = UIView()
        container.installContentView(canvas)
        container.apply(layout, animation: .immediate)

        XCTAssertEqual(canvas.frame, layout.dragScrollFrame)

        // 同一份 layout 再提交一次不该改动几何，也不该留下动画（容器侧判等生效）。
        container.apply(layout, animation: .immediate)
        XCTAssertEqual(canvas.frame, layout.dragScrollFrame)
        XCTAssertNil(container.layer.animationKeys())
    }

    /// inputBar 几何尚未就绪时画布仍要拿到正确尺寸：容器是唯一 writer，得自己兜住这一段。
    func testContainerLayoutKeepsCanvasSizeBeforeInputBarGeometryIsReady() {
        let layout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: .zero,
            inputBarExpandedFrame: .zero
        )

        XCTAssertEqual(layout.containerFrame, .zero)
        XCTAssertEqual(layout.panelAlpha, 0, accuracy: 0.001)
        XCTAssertEqual(layout.dragScrollFrame, CGRect(origin: .zero, size: bounds.size))
    }

    /// 草稿多行：输入栏贴底向上长高，消息列表底部让位跟着加大，不被长高的输入栏盖住。
    func testMultiLineDraftGrowsInputBarUpwardAndListMakesRoom() {
        let viewController = makeLaidOutViewController()
        let restingFrame = viewController.inputBar.frame
        let listScrollView = viewController.chatPanelView.listView.participantScrollView
        let restingListInset = listScrollView.contentInset.bottom

        viewController.inputBar.text = "第一行\n第二行\n第三行"
        viewController.view.layoutIfNeeded()

        let grownFrame = viewController.inputBar.frame
        XCTAssertGreaterThan(grownFrame.height, restingFrame.height + 10)
        XCTAssertEqual(grownFrame.maxY, restingFrame.maxY, accuracy: 0.5)
        XCTAssertEqual(
            listScrollView.contentInset.bottom - restingListInset,
            grownFrame.height - restingFrame.height,
            accuracy: 0.5
        )

        viewController.inputBar.clearText()
        viewController.view.layoutIfNeeded()
        XCTAssertEqual(viewController.inputBar.frame, restingFrame)
    }

    /// 逐行输入（走代理回调的完整路径）：折行后输入栏与文字区同步长高，行数变化时通知宿主。
    func testTypingGrowsInputBarLineByLine() {
        let viewController = makeLaidOutViewController()
        let inputBar = viewController.inputBar
        let lines = [
            "第一行内容",
            "第二行内容第二行内容第二行内容第二行内容",
            "第三行内容第三行内容第三行内容第三行内容第三行内容第三行内容",
            "第四行内容第四行内容第四行内容第四行内容第四行内容第四行内容第四行内容",
        ]
        var previousHeight = inputBar.frame.height
        for (_, line) in lines.enumerated() {
            inputBar.textView.text = (inputBar.textView.text.isEmpty ? "" : inputBar.textView.text + "\n") + line
            inputBar.textView.delegate?.textViewDidChange?(inputBar.textView)
            viewController.view.layoutIfNeeded()
            if inputBar.frame.height > previousHeight {
                XCTAssertEqual(inputBar.frame.height, inputBar.expandedHeight(forWidth: inputBar.frame.width), accuracy: 1)
            }
            previousHeight = max(previousHeight, inputBar.frame.height)
        }
        XCTAssertGreaterThan(inputBar.frame.height, 56 + 40, "总高应能容纳约 7 行")
    }

    func testPanelExpandsFromTheInputBarToTheSafeAreaAtEveryRestingHeight() throws {
        // 独立测试控制器没有宿主窗口，显式设置底部安全区，以区分输入栏底边与屏幕底边。
        final class InsetView: UIView {
            override var safeAreaInsets: UIEdgeInsets {
                UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0)
            }
        }
        final class InsetController: AppAgentViewController {
            override func loadView() {
                view = InsetView()
            }
        }
        let controller = InsetController()
        controller.loadViewIfNeeded()
        let list = controller.chatPanelView.listView
        list.setMessages((0..<48).map { index in
            ChatMessage(role: .user, text: "底部滚动测试 \(index)")
        })
        for size in [bounds.size, CGSize(width: 852, height: 393)] {
            controller.view.frame.size = size
            controller.view.setNeedsLayout()
            for lift: CGFloat in [0, 60, size.height / 2 - 28] {
                controller.hostReservedBottomHeight = lift
                controller.view.layoutIfNeeded()
                let bar = controller.inputBar.frame
                XCTAssertGreaterThan(controller.view.safeAreaInsets.bottom, 0)
                for detent in AppAgentChatPanelDetent.allCases {
                    controller.setChatPanelDetent(detent, animated: false)
                    let viewport = controller.chatPanelView.viewportView
                    let panel = viewport.convert(viewport.bounds, to: controller.view)
                    let safeTop = controller.view.safeAreaInsets.top
                    XCTAssertEqual(controller.inputBar.frame, bar)
                    let fillsSafeArea = lift == 0 && detent != .peek
                    let bottom = fillsSafeArea ? controller.view.bounds.maxY : bar.maxY
                    XCTAssertEqual(panel.maxY, bottom, accuracy: 0.5)
                    let background = try XCTUnwrap(controller.chatPanelView.contentAreaView.subviews.first)
                    XCTAssertFalse(background.isUserInteractionEnabled)
                    let backgroundBottom = background.convert(background.bounds, to: controller.view).maxY
                    XCTAssertEqual(backgroundBottom, bottom, accuracy: 0.5)
                    let belowBar = CGPoint(x: bar.midX, y: bar.maxY + 1)
                    let container = controller.chatPanelContainer
                    let hit = container.hitTest(container.convert(belowBar, from: controller.view), with: nil)
                    if fillsSafeArea {
                        let table = try XCTUnwrap(list.participantScrollView as? UITableView)
                        XCTAssertEqual(table.convert(table.bounds, to: controller.view).maxY, bottom, accuracy: 0.5)
                        XCTAssertTrue(hit?.isDescendant(of: table) == true)
                        table.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
                        table.layoutIfNeeded()
                        let safeAreaPoint = CGPoint(x: bar.midX, y: (bar.maxY + bottom) / 2)
                        let row = table.indexPathForRow(at: table.convert(safeAreaPoint, from: controller.view))
                        XCTAssertNotNil(row)
                    } else {
                        XCTAssertNil(hit)
                    }
                    switch detent {
                    case .peek:
                        XCTAssertTrue(panel.isApproximatelyEqual(to: bar))
                        XCTAssertFalse(controller.chatPanelView.dragHandleAreaView.isHidden)
                        XCTAssertTrue(controller.chatPanelView.contentAreaView.isHidden)
                        XCTAssertNil(controller.uiState.chatPanelFrame)
                    case .half:
                        XCTAssertEqual(panel.minY, (bar.minY + safeTop) / 2, accuracy: 0.5)
                    case .full:
                        XCTAssertEqual(panel.minY, safeTop, accuracy: 0.5)
                    }
                }
            }
        }
    }

#if !targetEnvironment(macCatalyst)
    func testKeyboardMovesCenteredInputAndPanelTogetherAtEachDetent() throws {
        let window = UIWindow(frame: bounds)
        let controller = AppAgentViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
        }
        controller.view.layoutIfNeeded()
        controller.hostReservedBottomHeight = controller.view.bounds.midY - controller.view.safeAreaInsets.bottom
            - AppAgentInputBarMetrics.barHeight / 2
        controller.view.layoutIfNeeded()
        controller.setChatPanelDetent(.peek, animated: false)
        XCTAssertTrue(controller.inputBar.textView.becomeFirstResponder())
        controller.inputBar.text = "第一行\n第二行"
        controller.view.layoutIfNeeded()

        for detent in AppAgentChatPanelDetent.allCases {
            controller.setChatPanelDetent(detent, animated: false)
            // 矮键盘的顶边低于居中输入栏，高键盘的顶边高于它，最后收起键盘。
            for height: CGFloat in [280, 460, 0] {
                controller.handleKeyboardHeightChange(height: height, animation: .init(duration: 0, options: []))
                controller.view.layoutIfNeeded()
                let bar = controller.inputBar.frame
                if height > 0 {
                    XCTAssertEqual(bar.maxY, controller.view.bounds.maxY - height, accuracy: 0.5)
                }
                let viewport = controller.chatPanelView.viewportView
                let panel = viewport.convert(viewport.bounds, to: controller.view)
                XCTAssertEqual(panel.maxY, bar.maxY, accuracy: 0.5)
                let background = try XCTUnwrap(controller.chatPanelView.contentAreaView.subviews.first)
                XCTAssertEqual(background.convert(background.bounds, to: controller.view).maxY, bar.maxY, accuracy: 0.5)
                switch detent {
                case .peek:
                    XCTAssertTrue(panel.isApproximatelyEqual(to: bar))
                case .half:
                    XCTAssertEqual(panel.minY, (bar.minY + controller.view.safeAreaInsets.top) / 2, accuracy: 0.5)
                case .full:
                    XCTAssertEqual(panel.minY, controller.view.safeAreaInsets.top, accuracy: 0.5)
                }
            }
        }
    }
#endif

    /// 宿主协议：切页面后 invalidate，SDK 向 delegate 重新取值；配套页面展开期间不让出，收起后恢复。
    func testHostReservedBottomHeightFollowsDelegateAndCompanionPage() async {
        let viewController = makeLaidOutViewController()
        viewController.setChatPanelDetent(.peek, animated: false)
        await Task.yield()
        viewController.view.layoutIfNeeded()
        let restingMaxY = viewController.inputBar.frame.maxY

        // 设置 delegate 即取一次：当前在有底部 tab 栏的主页，预留 60，输入栏抬高。
        let host = ReservedBottomHost(height: 60)
        viewController.uiDelegate = host
        viewController.view.layoutIfNeeded()
        XCTAssertEqual(viewController.inputBar.frame.maxY, restingMaxY - 60, accuracy: 0.5)

        // 切到无底栏页面：宿主返回 0 后 invalidate，输入栏回到安全区位置。
        host.height = 0
        viewController.invalidateHostReservedBottomHeight()
        viewController.view.layoutIfNeeded()
        XCTAssertEqual(viewController.inputBar.frame.maxY, restingMaxY, accuracy: 0.5)

        // 回到主页后展开配套页面：宿主仍返回 60，SDK 自己不让出；收起配套页面后恢复。
        host.height = 60
        viewController.invalidateHostReservedBottomHeight()
        viewController.navigationAccessory = AppAgentNavigationAccessory(isActive: true, accessibilityName: "工作区")
        viewController.view.layoutIfNeeded()
        XCTAssertEqual(viewController.hostReservedBottomHeight, 60)
        XCTAssertEqual(viewController.inputBar.frame.maxY, restingMaxY, accuracy: 0.5)
        viewController.navigationAccessory = AppAgentNavigationAccessory(isActive: false, accessibilityName: "工作区")
        viewController.view.layoutIfNeeded()
        XCTAssertEqual(viewController.inputBar.frame.maxY, restingMaxY - 60, accuracy: 0.5)
    }

    func testCollapsedInputBarStartsAboveHostReservationAndRestoresUserDrop() {
        let defaults = UserDefaults.standard
        let placementKey = AppAgentUserDefaultsInputBarLayoutStore.collapsedPlacementKey
        let originalPlacement = defaults.string(forKey: placementKey)
        defaults.removeObject(forKey: placementKey)
        defer {
            defaults.set(originalPlacement, forKey: placementKey)
        }

        let host = ReservedBottomHost(height: 60)
        let controller = AppAgentViewController()
        controller.startsInputBarCollapsed = true
        controller.uiDelegate = host
        controller.view.frame = bounds
        controller.view.layoutIfNeeded()

        let initialFrame = controller.inputBar.frame
        let safeLeft = bounds.minX + controller.view.safeAreaInsets.left
        let safeRight = bounds.maxX - controller.view.safeAreaInsets.right
        let safeBottom = bounds.maxY - controller.view.safeAreaInsets.bottom
        let horizontalInset = AppAgentInputBarFramePolicy.horizontalInset
        XCTAssertTrue(controller.inputBar.isCollapsed)
        XCTAssertEqual(initialFrame.maxX, safeRight - horizontalInset, accuracy: 0.5)
        XCTAssertEqual(initialFrame.maxY, safeBottom - 60, accuracy: 0.5)

        host.height = 0
        controller.invalidateHostReservedBottomHeight()
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.inputBar.frame.maxY, safeBottom, accuracy: 0.5)

        host.height = 60
        controller.invalidateHostReservedBottomHeight()
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.inputBar.frame, initialFrame)

        let dropFrame = initialFrame.offsetBy(
            dx: safeLeft + horizontalInset - initialFrame.minX,
            dy: safeBottom - initialFrame.maxY
        )
        XCTAssertEqual(controller.rubberBandedCollapsedInputBarFrame(dropFrame), dropFrame)
        controller.finishCollapsedInputBarMove(.init(
            kind: .collapsedMove,
            velocity: .zero,
            frame: dropFrame,
            didHoldNearFinalPosition: true
        ))
        XCTAssertEqual(controller.inputBar.frame, dropFrame)

        let restored = AppAgentViewController()
        restored.startsInputBarCollapsed = true
        restored.uiDelegate = host
        restored.view.frame = bounds
        restored.view.layoutIfNeeded()
        XCTAssertEqual(restored.inputBar.frame, dropFrame)
    }

    func testChatPanelContainerLayoutCollapsedKeepsTwelvePointOutsetAndFullHeight() {
        let collapsedFrame = CGRect(
            x: bounds.maxX - AppAgentInputBarMetrics.collapsedMinWidth - 12,
            y: 620,
            width: AppAgentInputBarMetrics.collapsedMinWidth,
            height: AppAgentInputBarMetrics.barHeight
        )
        let layout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: collapsedFrame,
            inputBarExpandedFrame: inputBarExpandedFrame
        )

        XCTAssertEqual(
            layout.containerFrame,
            CGRect(
                x: collapsedFrame.minX - AppAgentChatPanelContainerLayout.horizontalOutset,
                y: 0,
                width: collapsedFrame.width + AppAgentChatPanelContainerLayout.horizontalOutset * 2,
                height: bounds.height
            )
        )
        XCTAssertEqual(
            layout.dragScrollFrame,
            CGRect(origin: .zero, size: bounds.size)
        )
        XCTAssertEqual(layout.panelAlpha, 0, accuracy: 0.001)
    }

    func testChatPanelContainerLayoutFollowsIntermediateInputBarFrameExactly() {
        let intermediateWidth = (inputBarExpandedFrame.width + AppAgentInputBarMetrics.collapsedMinWidth) / 2
        let intermediateFrame = CGRect(
            x: inputBarExpandedFrame.maxX - intermediateWidth,
            y: inputBarExpandedFrame.minY,
            width: intermediateWidth,
            height: inputBarExpandedFrame.height
        )
        let layout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: intermediateFrame,
            inputBarExpandedFrame: inputBarExpandedFrame
        )

        XCTAssertEqual(
            intermediateFrame.minX - layout.containerFrame.minX,
            AppAgentChatPanelContainerLayout.horizontalOutset,
            accuracy: 0.5
        )
        XCTAssertEqual(
            layout.containerFrame.width,
            intermediateFrame.width + AppAgentChatPanelContainerLayout.horizontalOutset * 2,
            accuracy: 0.5
        )
        XCTAssertEqual(layout.panelAlpha, 0.0625, accuracy: 0.001)
    }

    func testChatPanelAlphaUsesEaseOutDuringInteractiveCollapse() {
        let collapseTravel = inputBarExpandedFrame.width - AppAgentInputBarMetrics.collapsedMinWidth
        let quarterCollapsedFrame = CGRect(
            x: inputBarExpandedFrame.minX + collapseTravel * 0.25,
            y: inputBarExpandedFrame.minY,
            width: inputBarExpandedFrame.width - collapseTravel * 0.25,
            height: inputBarExpandedFrame.height
        )
        let layout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: quarterCollapsedFrame,
            inputBarExpandedFrame: inputBarExpandedFrame
        )

        XCTAssertEqual(layout.panelAlpha, 0.31640625, accuracy: 0.001)
    }

    func testWideChatPanelCanvasKeepsExpandedAlignmentWhileContainerFollowsInputBar() {
        let wideBounds = CGRect(x: 0, y: 0, width: 1_024, height: 768)
        let wideExpandedFrame = CGRect(x: 212, y: 678, width: 600, height: 56)
        let currentFrame = CGRect(x: 512, y: 678, width: 300, height: 56)
        let layout = AppAgentChatPanelContainerLayout(
            bounds: wideBounds,
            inputBarFrame: currentFrame,
            inputBarExpandedFrame: wideExpandedFrame
        )

        XCTAssertEqual(layout.containerFrame, CGRect(x: 500, y: 0, width: 324, height: 768))
        XCTAssertEqual(layout.dragScrollFrame, CGRect(x: -200, y: 0, width: 1_024, height: 768))
    }

    func testCollapsedInputBarFadesOnlyChatPanelAndKeepsSessionContainer() {
        let collapsedFrame = CGRect(
            x: bounds.maxX - AppAgentInputBarMetrics.collapsedMinWidth - 12,
            y: 620,
            width: AppAgentInputBarMetrics.collapsedMinWidth,
            height: AppAgentInputBarMetrics.barHeight
        )
        let layout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: collapsedFrame,
            inputBarExpandedFrame: inputBarExpandedFrame
        )
        let sessionContainer = AppAgentSessionContainerView()
        let container = AppAgentChatPanelContainerView()
        let contentView = UIView()
        let workspaceView = UIView()

        container.installContentView(contentView)
        sessionContainer.installChatPanel(container)
        sessionContainer.installWorkspace(workspaceView)
        container.apply(layout, animation: .immediate)

        XCTAssertNil(container.layer.mask)
        XCTAssertEqual(container.alpha, 0, accuracy: 0.001)
        XCTAssertFalse(container.isUserInteractionEnabled)
        XCTAssertTrue(container.accessibilityElementsHidden)
        // 工作区不随小球收起：会话容器和工作区都保持可见可交互。
        XCTAssertEqual(sessionContainer.alpha, 1, accuracy: 0.001)
        XCTAssertTrue(sessionContainer.isUserInteractionEnabled)
        XCTAssertFalse(sessionContainer.accessibilityElementsHidden)
        XCTAssertEqual(workspaceView.alpha, 1, accuracy: 0.001)
    }

    func testViewControllerInstallsChatPanelInsideSessionContainerBelowInputBar() {
        let viewController = AppAgentViewController()
        viewController.loadViewIfNeeded()

        XCTAssertTrue(viewController.chatPanelCoordinator.dragScrollView.superview === viewController.chatPanelContainer)
        XCTAssertTrue(viewController.chatPanelContainer.superview === viewController.sessionContainer)
        XCTAssertTrue(viewController.sessionContainer.superview === viewController.view)

        let containerIndex = viewController.view.subviews.firstIndex { view in
            view === viewController.sessionContainer
        }
        let inputBarIndex = viewController.view.subviews.firstIndex { $0 === viewController.inputBar }
        XCTAssertNotNil(containerIndex)
        XCTAssertNotNil(inputBarIndex)
        XCTAssertLessThan(containerIndex ?? 0, inputBarIndex ?? 0)
    }

    func testWorkspaceContainerSitsBelowChatPanelInSessionContainer() {
        let viewController = AppAgentViewController()
        viewController.loadViewIfNeeded()
        let workspace = UIViewController()

        viewController.installWorkspaceContainer(workspace)

        let subviews = viewController.sessionContainer.subviews
        let workspaceIndex = subviews.firstIndex { view in
            view === workspace.view
        }
        let panelIndex = subviews.firstIndex { view in
            view === viewController.chatPanelContainer
        }
        XCTAssertTrue(workspace.parent === viewController)
        XCTAssertTrue(workspace.view.superview === viewController.sessionContainer)
        XCTAssertLessThan(workspaceIndex ?? .max, panelIndex ?? .min)
    }

    func testExpandedResizePanUpdatesContainerAndAlphaImmediately() {
        let viewController = AppAgentViewController()
        viewController.loadViewIfNeeded()
        viewController.view.frame = bounds
        viewController.view.setNeedsLayout()
        viewController.view.layoutIfNeeded()

        let startFrame = viewController.inputBar.frame
        let proposedFrame = CGRect(
            x: startFrame.minX + 80,
            y: startFrame.minY,
            width: startFrame.width - 80,
            height: startFrame.height
        )
        viewController.inputBar(
            viewController.inputBar,
            wantsFrame: proposedFrame,
            panKind: .expandedResize
        )

        let appliedInputBarFrame = viewController.inputBar.frame
        XCTAssertFalse(appliedInputBarFrame.isApproximatelyEqual(to: startFrame))
        XCTAssertEqual(
            viewController.chatPanelContainer.frame.minX,
            appliedInputBarFrame.minX - AppAgentChatPanelContainerLayout.horizontalOutset,
            accuracy: 0.5
        )
        XCTAssertEqual(
            viewController.chatPanelContainer.frame.width,
            appliedInputBarFrame.width + AppAgentChatPanelContainerLayout.horizontalOutset * 2,
            accuracy: 0.5
        )
        let expectedLayout = AppAgentChatPanelContainerLayout(
            bounds: bounds,
            inputBarFrame: appliedInputBarFrame,
            inputBarExpandedFrame: startFrame
        )
        XCTAssertEqual(viewController.chatPanelContainer.alpha, expectedLayout.panelAlpha, accuracy: 0.001)
        XCTAssertEqual(viewController.sessionContainer.alpha, 1, accuracy: 0.001)
        XCTAssertNil(viewController.chatPanelContainer.layer.mask)
        XCTAssertNil(viewController.chatPanelContainer.layer.animationKeys())
    }

    func testContentLayoutAtTransitionStartUsesVisibleHeightAndFullContentCoordinates() {
        let panelBounds = CGRect(x: 0, y: 0, width: 393, height: 793)
        let minimumHeight = safeAreaInsets.bottom
            + AppAgentInputBarMetrics.barHeight
            + AppAgentChatPanelGeometry.dragHandleAreaHeight
        let halfHeight = panelBounds.height * 0.5
        let layout = AppAgentChatPanelContentLayout(
            bounds: panelBounds,
            displayHeight: halfHeight,
            minimumDisplayHeight: minimumHeight,
            compactTransitionStartDisplayHeight: halfHeight
        )

        XCTAssertEqual(layout.dragHandleAreaFrame, CGRect(x: 0, y: 0, width: 393, height: 28))
        XCTAssertEqual(layout.grabberFrame.midY, layout.dragHandleAreaFrame.midY, accuracy: 0.001)
        XCTAssertEqual(layout.contentAreaFrame, CGRect(x: 0, y: 28, width: 393, height: 765))
        XCTAssertEqual(layout.backgroundFrame, CGRect(x: 0, y: 0, width: 393, height: 368.5))
        XCTAssertEqual(layout.viewportFrame, layout.backgroundFrame)
        XCTAssertEqual(layout.contentFrame, CGRect(x: 0, y: 0, width: 393, height: 765))
        XCTAssertEqual(layout.navigationBarFrame, CGRect(x: 0, y: 0, width: 393, height: 48))
        XCTAssertEqual(layout.messageListFrame, CGRect(x: 0, y: 48, width: 393, height: 717))
        XCTAssertEqual(layout.cornerRadius, 20, accuracy: 0.001)
        XCTAssertEqual(layout.compactProgress, 0, accuracy: 0.001)
    }

    func testContentLayoutAboveTransitionTracksDisplayHeightNotPanelHeight() {
        let panelBounds = CGRect(x: 0, y: 0, width: 393, height: 793)
        let minimumHeight = safeAreaInsets.bottom
            + AppAgentInputBarMetrics.barHeight
            + AppAgentChatPanelGeometry.dragHandleAreaHeight
        let halfHeight = panelBounds.height * 0.5
        let layout = AppAgentChatPanelContentLayout(
            bounds: panelBounds,
            displayHeight: halfHeight + 1,
            minimumDisplayHeight: minimumHeight,
            compactTransitionStartDisplayHeight: halfHeight
        )

        // 面板高度恒定，可见区只由展示高度决定：viewport = displayHeight - 拖拽手柄区。
        XCTAssertEqual(layout.backgroundFrame, CGRect(x: 0, y: 0, width: 393, height: 369.5))
        XCTAssertEqual(layout.viewportFrame, layout.backgroundFrame)
        XCTAssertEqual(layout.contentFrame, CGRect(x: 0, y: 0, width: 393, height: 765))
        XCTAssertEqual(layout.navigationBarFrame, CGRect(x: 0, y: 0, width: 393, height: 48))
        XCTAssertEqual(layout.messageListFrame, CGRect(x: 0, y: 48, width: 393, height: 717))
        // 高于 A 点四角仍保持展开圆角，底部不能突然变成直角。
        XCTAssertEqual(layout.cornerRadius, 20, accuracy: 0.001)
        XCTAssertEqual(layout.compactProgress, 0, accuracy: 0.001)
    }

    func testContentLayoutAtPanelHeightUsesEntireContentArea() {
        let panelBounds = CGRect(x: 0, y: 0, width: 393, height: 793)
        let minimumHeight = safeAreaInsets.bottom
            + AppAgentInputBarMetrics.barHeight
            + AppAgentChatPanelGeometry.dragHandleAreaHeight
        let layout = AppAgentChatPanelContentLayout(
            bounds: panelBounds,
            displayHeight: panelBounds.height,
            minimumDisplayHeight: minimumHeight,
            compactTransitionStartDisplayHeight: panelBounds.height * 0.5
        )

        XCTAssertEqual(layout.backgroundFrame, CGRect(x: 0, y: 0, width: 393, height: 765))
        XCTAssertEqual(layout.viewportFrame, layout.backgroundFrame)
    }

    func testContentLayoutAtPeekMatchesInputBarAndDoesNotResizeActualContent() {
        let panelBounds = CGRect(x: 0, y: 0, width: 393, height: 793)
        let minimumHeight = safeAreaInsets.bottom
            + AppAgentInputBarMetrics.barHeight
            + AppAgentChatPanelGeometry.dragHandleAreaHeight
        let halfHeight = panelBounds.height * 0.5
        let layout = AppAgentChatPanelContentLayout(
            bounds: panelBounds,
            displayHeight: minimumHeight,
            minimumDisplayHeight: minimumHeight,
            compactTransitionStartDisplayHeight: halfHeight
        )

        let compactFrame = CGRect(x: 12, y: 0, width: 369, height: 56)
        XCTAssertEqual(layout.backgroundFrame, compactFrame)
        XCTAssertEqual(layout.viewportFrame, compactFrame)
        XCTAssertEqual(layout.contentFrame, CGRect(x: -12, y: 0, width: 393, height: 765))
        XCTAssertEqual(layout.navigationBarFrame, CGRect(x: -12, y: 0, width: 393, height: 48))
        XCTAssertEqual(layout.messageListFrame, CGRect(x: -12, y: 48, width: 393, height: 717))
        XCTAssertEqual(layout.cornerRadius, AppAgentInputBarMetrics.expandedCornerRadius, accuracy: 0.001)
        XCTAssertEqual(layout.compactProgress, 1, accuracy: 0.001)
    }

    func testContentLayoutInterpolatesBetweenHalfAndPeek() {
        let panelBounds = CGRect(x: 0, y: 0, width: 393, height: 793)
        let minimumHeight = safeAreaInsets.bottom
            + AppAgentInputBarMetrics.barHeight
            + AppAgentChatPanelGeometry.dragHandleAreaHeight
        let halfHeight = panelBounds.height * 0.5
        let layout = AppAgentChatPanelContentLayout(
            bounds: panelBounds,
            displayHeight: (minimumHeight + halfHeight) * 0.5,
            minimumDisplayHeight: minimumHeight,
            compactTransitionStartDisplayHeight: halfHeight
        )

        XCTAssertEqual(layout.compactProgress, 0.5, accuracy: 0.001)
        XCTAssertEqual(layout.backgroundFrame, CGRect(x: 6, y: 0, width: 381, height: 212.25))
        XCTAssertEqual(layout.viewportFrame, layout.backgroundFrame)
        XCTAssertEqual(layout.contentFrame, CGRect(x: -6, y: 0, width: 393, height: 765))
        XCTAssertEqual(layout.navigationBarFrame, CGRect(x: -6, y: 0, width: 393, height: 48))
        XCTAssertEqual(layout.messageListFrame, CGRect(x: -6, y: 48, width: 393, height: 717))
        XCTAssertEqual(layout.cornerRadius, 18, accuracy: 0.001)
    }

    func testPanelContentStaysOpaqueBetweenHalfAndPeek() {
        let panel = AppAgentChatPanelView(frame: bounds)
        for height: CGFloat in [300, 192, 84, 85] {
            panel.updateDisplayHeight(height, minimumDisplayHeight: 84, compactTransitionStartDisplayHeight: 300,
                                      compactHeight: 56)
            XCTAssertEqual(panel.contentAreaView.isHidden, height == 84)
            XCTAssertFalse(panel.dragHandleAreaView.isHidden)
            XCTAssertEqual(panel.contentAreaView.alpha, 1)
            XCTAssertEqual(panel.dragHandleAreaView.alpha, 1)
        }
    }

    func testContentLayoutHandlesCoincidentHalfAndPeekHeights() {
        let panelBounds = CGRect(x: 0, y: 0, width: 320, height: 80)
        let layout = AppAgentChatPanelContentLayout(
            bounds: panelBounds,
            displayHeight: 80,
            minimumDisplayHeight: 80,
            compactTransitionStartDisplayHeight: 80
        )

        XCTAssertEqual(layout.compactProgress, 1, accuracy: 0.001)
        XCTAssertEqual(layout.backgroundFrame, CGRect(x: 12, y: 0, width: 296, height: 52))
        XCTAssertEqual(layout.viewportFrame, layout.backgroundFrame)
        XCTAssertEqual(layout.contentFrame, CGRect(x: -12, y: 0, width: 320, height: 52))
        XCTAssertEqual(layout.navigationBarFrame, CGRect(x: -12, y: 0, width: 320, height: 48))
        XCTAssertEqual(layout.messageListFrame, CGRect(x: -12, y: 48, width: 320, height: 4))
    }

    func testPanelViewInstallsContentInsideClippedViewport() {
        let panelView = AppAgentChatPanelView(frame: CGRect(x: 0, y: 0, width: 393, height: 793))
        let minimumHeight = safeAreaInsets.bottom
            + AppAgentInputBarMetrics.barHeight
            + AppAgentChatPanelGeometry.dragHandleAreaHeight
        let halfHeight = panelView.bounds.height * 0.5

        panelView.updateDisplayHeight(
            minimumHeight,
            minimumDisplayHeight: minimumHeight,
            compactTransitionStartDisplayHeight: halfHeight,
            compactHeight: AppAgentInputBarMetrics.barHeight
        )

        XCTAssertTrue(panelView.dragHandleAreaView.superview === panelView)
        XCTAssertEqual(panelView.dragHandleAreaView.layer.borderWidth, 0, accuracy: 0.001)
        XCTAssertTrue(panelView.contentAreaView.superview === panelView)
        XCTAssertTrue(panelView.viewportView.superview === panelView.contentAreaView)
        XCTAssertTrue(panelView.navigationBar.superview === panelView.viewportView)
        XCTAssertTrue(panelView.listView.superview === panelView.viewportView)
        // 裁切靠 clipsToBounds + cornerRadius，不再挂 shape mask（mask 不吃 UIKit 动画块）。
        XCTAssertNil(panelView.viewportView.layer.mask)
        XCTAssertTrue(panelView.viewportView.clipsToBounds)
        XCTAssertEqual(
            panelView.viewportView.layer.cornerRadius,
            AppAgentInputBarMetrics.expandedCornerRadius,
            accuracy: 0.001
        )
        XCTAssertEqual(panelView.viewportView.frame, CGRect(x: 12, y: 0, width: 369, height: 56))
        XCTAssertEqual(panelView.navigationBar.frame, CGRect(x: -12, y: 0, width: 393, height: 48))
        XCTAssertEqual(panelView.listView.frame, CGRect(x: -12, y: 48, width: 393, height: 717))
    }

    func testPanelNavigationBarDispatchesSessionListAndCollapseActions() {
        let panelView = AppAgentChatPanelView()
        var sessionListRequestCount = 0
        var collapseRequestCount = 0
        panelView.onSessionListRequested = { sessionListRequestCount += 1 }
        panelView.onCollapseRequested = { collapseRequestCount += 1 }

        panelView.navigationBar.didTapSessionListButton()
        panelView.navigationBar.didTapCollapseButton()

        XCTAssertEqual(sessionListRequestCount, 1)
        XCTAssertEqual(collapseRequestCount, 1)
    }

    func testSessionSidebarUsesHalfWidthAndSupportsImmediateDisplay() {
        let sidebar = AppAgentSessionSidebarView(frame: bounds)
        let item = AppAgentSessionSidebarItem(
            sessionID: nil,
            title: "演示会话",
            detail: "演示数据",
            isSelected: false
        )
        sidebar.setItems([item])

        sidebar.setPresented(true, animated: false)

        XCTAssertTrue(sidebar.isPresented)
        XCTAssertFalse(sidebar.isHidden)
        XCTAssertEqual(sidebar.sessionListView.frame, CGRect(x: 0, y: 0, width: 196.5, height: 852))
        XCTAssertEqual(sidebar.sessionListView.items, [item])

        sidebar.setPresented(false, animated: false)

        XCTAssertFalse(sidebar.isPresented)
        XCTAssertTrue(sidebar.isHidden)
        XCTAssertEqual(sidebar.sessionListView.frame.minX, -196.5, accuracy: 0.001)
    }

    func testViewControllerSessionListButtonShowsSidebarWithDemoData() {
        let viewController = AppAgentViewController()
        viewController.loadViewIfNeeded()
        viewController.view.frame = bounds
        viewController.view.setNeedsLayout()
        viewController.view.layoutIfNeeded()

        viewController.chatPanelView.navigationBar.didTapSessionListButton()

        XCTAssertTrue(viewController.sessionSidebarView.isPresented)
        XCTAssertGreaterThanOrEqual(viewController.sessionSidebarView.sessionListView.items.count, 4)
        XCTAssertEqual(viewController.sessionSidebarView.sessionListView.frame.width, bounds.width * 0.5, accuracy: 0.001)
        viewController.hideSessionSidebar(animated: false)
    }

    /// 宿主配套页面开关：无页面时隐藏；有页面时排在设置按钮左侧，展开 / 收起由控件状态表达，点按只回调宿主。
    func testNavigationAccessoryTogglesVisibilityStateAndForwardsTap() {
        let viewController = AppAgentViewController()
        viewController.loadViewIfNeeded()
        viewController.view.frame = bounds
        viewController.view.layoutIfNeeded()
        let bar = viewController.chatPanelView.navigationBar
        XCTAssertTrue(bar.accessoryButton.isHidden)

        var taps = 0
        viewController.onNavigationAccessoryTapped = {
            taps += 1
        }
        viewController.navigationAccessory = AppAgentNavigationAccessory(isActive: false, accessibilityName: "工作区页面")
        bar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: AppAgentChatPanelMetrics.navigationBarHeight)
        bar.layoutIfNeeded()

        XCTAssertFalse(bar.accessoryButton.isHidden)
        XCTAssertLessThan(bar.accessoryButton.frame.maxX, bar.workspaceToggleFrame.minX)
        XCTAssertFalse(bar.accessoryButton.isExpanded)
        XCTAssertEqual(bar.accessoryButton.accessibilityLabel, "工作区页面")
        XCTAssertEqual(bar.accessoryButton.accessibilityValue, "已收起")

        viewController.navigationAccessory?.isActive = true
        XCTAssertTrue(bar.accessoryButton.isExpanded)
        XCTAssertEqual(bar.accessoryButton.accessibilityValue, "已展开")
        bar.didTapAccessoryButton()
        XCTAssertEqual(taps, 1)

        viewController.navigationAccessory = nil
        XCTAssertTrue(bar.accessoryButton.isHidden)
    }

    /// 容器「命中自己就穿透」现在由 BOUIKit 的 bo_skipsSelfInHitTest 提供，
    /// 这条用例同时验证该依赖是否接线成功。
    func testContainerPassesSelfHitsThroughButKeepsSubviews() {
        let container = AppAgentChatPanelContainerView(
            frame: CGRect(x: 0, y: 0, width: 300, height: 200)
        )
        let child = UIView(frame: CGRect(x: 100, y: 100, width: 80, height: 40))
        container.installContentView(child)

        XCTAssertNil(
            container.hitTest(CGPoint(x: 10, y: 10), with: nil),
            "空白区域应穿透给宿主 app"
        )
        XCTAssertTrue(
            container.hitTest(CGPoint(x: 140, y: 120), with: nil) === child,
            "子视图仍要能接住触摸"
        )
    }

    private func makeGeometry() -> AppAgentChatPanelGeometry? {
        AppAgentChatPanelGeometry(
            bounds: bounds,
            safeAreaInsets: safeAreaInsets
        )
    }

    private func installLegacy400LatestReplyFixture(on list: AppAgentChatMessageListView) {
        // Explicit fixture for independent list tests: preserve the historical
        // 400pt ladder; 400pt is not the production default.
        list.updateLatestReplyInitialHeight(
            halfScreenVisibleHeight: 554,
            bottomInset: 90
        )
    }
}

/// 按当前页面返回底部预留高度的宿主桩。
@MainActor
private final class ReservedBottomHost: AppAgentUIDelegate {
    var height: CGFloat

    init(height: CGFloat) {
        self.height = height
    }

    func appAgentHostReservedBottomHeight() -> CGFloat {
        height
    }
}
#endif
