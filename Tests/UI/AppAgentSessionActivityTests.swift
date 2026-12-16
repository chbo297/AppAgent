#if canImport(UIKit)
import XCTest
import UIKit
@testable import AppAgent

/// 整个用例类都在主线程：它断言的是 UIKit 视图的布局与刷新行为，连那条期望高度都由
/// `AppAgentChatMessageListView` 的 MainActor 常量算出来。隔离标在类上一次，
/// 省掉每个方法各标一遍，也让存储属性的默认值有合法的求值环境。
@MainActor
final class AppAgentSessionActivityTests: XCTestCase {
    @discardableResult
    private func recordActivity(_ events: [SessionRunActivity.Payload], in session: AISession) throws -> UUID {
        let turnID = session.currentTurnID
        let record = try XCTUnwrap(session.turnRecord(turnID: turnID))
        let runID = UUID()
        session.uiState.beginRunActivity(runID: runID)
        session.uiState.openRunActivity(runID: runID, turnID: turnID, startedAt: record.startedAt)
        for event in events {
            session.uiState.appendRunActivity(event, runID: runID, turnID: turnID)
        }
        return runID
    }

    private func activity(in session: AISession) throws -> AppAgentActivityTimeline {
        AppAgentActivityTimeline(activity: try XCTUnwrap(session.uiState.runActivity))
    }

    func testStreamingTextShowsFirstChunkAndTerminalImmediatelyAndMergesPendingChunks() async throws {
        let agent = makeIsolatedAgent(profile: .init(autoPersist: false, registerBuiltInTools: false))
        let session = await agent.createSession(title: "Streaming")
        let turnID = session.addUserMessage("开始回放")
        session.openTurnRecord(turnID: turnID, modelRef: nil)
        let controller = AppAgentViewController()
        controller.agent = agent
        controller.switchSession(to: session.id)
        controller.loadViewIfNeeded()
        controller.chatPanelCoordinator.updateLayout(
            bounds: CGRect(x: 0, y: 0, width: 390, height: 844),
            safeAreaInsets: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
        )
        session.uiState.onChange = nil
        defer {
            controller.streamingTextFrame.cancel()
        }
        controller.chatPanelCoordinator.move(to: .full, animated: false)
        // 显式保留过程区，聚焦正文按帧刷新的路径。
        controller.expandedActivityTurnIDs.insert(turnID)
        let list = controller.chatPanelView.listView
        let initial = try XCTUnwrap(list.messages.last)

        session.uiState.appendStreamingText("甲")
        controller.handleUIStateChange(key: "streamingText")
        XCTAssertEqual(list.messages.last?.text, "甲")
        session.uiState.appendStreamingText("乙")
        controller.handleUIStateChange(key: "streamingText")
        session.uiState.appendStreamingText("丙")
        controller.handleUIStateChange(key: "streamingText")
        XCTAssertEqual(list.messages.last?.text, "甲")
        controller.streamingTextFrame.displayTick()
        XCTAssertEqual(list.messages.last?.text, "甲乙丙")
        XCTAssertEqual(list.messages.last?.id, initial.id)

        session.uiState.appendStreamingText("丁")
        controller.handleUIStateChange(key: "streamingText")
        session.updateMessages(session.messages + [
            AIAgentMessage(role: .assistant, content: [.text("甲乙丙丁")], turnID: turnID)
        ])
        session.closeTurnRecord(turnID: turnID, outcome: .answered, stage: .finished)
        controller.handleUIStateChange(key: "isStreaming")
        let terminal = try XCTUnwrap(list.messages.last)
        XCTAssertEqual(terminal.text, "甲乙丙丁")
        XCTAssertEqual(terminal.status, .complete)
        controller.streamingTextFrame.displayTick()
        XCTAssertEqual(list.messages.last?.id, terminal.id)
    }

    func testReusedTurnAfterClearDoesNotInheritCollapseChoice() async throws {
        let demo = await AppAgentFailureDemo.make()
        let session = demo.session
        let turnID = session.addUserMessage("旧问题")
        session.openTurnRecord(turnID: turnID, modelRef: nil)
        let controller = AppAgentViewController()
        controller.agent = demo.agent
        controller.switchSession(to: session.id)
        session.uiState.onChange = nil
        var message = try XCTUnwrap(controller.chatMessages.last)
        message.isActivityExpanded = false
        controller.handleActivityToggled(message)
        XCTAssertTrue(controller.collapsedActivityTurnIDs.contains(turnID))

        session.clearHistory()
        let reusedTurnID = session.addUserMessage("新问题")
        XCTAssertEqual(reusedTurnID, turnID)
        session.openTurnRecord(turnID: reusedTurnID, modelRef: nil)
        controller.reloadFromSession(reason: .runningUpdate)
        XCTAssertFalse(controller.collapsedActivityTurnIDs.contains(reusedTurnID))
        XCTAssertTrue(try XCTUnwrap(controller.chatMessages.last).isActivityExpanded)
    }

    func testTerminalReloadRetainsAllocatedHeightAndSessionSwitchResetsIt() async throws {
        let agent = makeIsolatedAgent(profile: .init(autoPersist: false, registerBuiltInTools: false))
        let session = await agent.createSession(title: "Height")
        let turnID = session.addUserMessage("长回复")
        session.openTurnRecord(turnID: turnID, modelRef: nil)
        let controller = AppAgentViewController()
        controller.agent = agent
        controller.switchSession(to: session.id)
        controller.loadViewIfNeeded()
        controller.chatPanelCoordinator.updateLayout(
            bounds: CGRect(x: 0, y: 0, width: 390, height: 844),
            safeAreaInsets: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
        )
        session.uiState.onChange = nil
        let list = controller.chatPanelView.listView
        list.layoutIfNeeded()
        let table = try XCTUnwrap(list.participantScrollView as? UITableView)
        func height() -> CGFloat {
            table.layoutIfNeeded()
            return list.messageFrame(at: 1).height
        }
        let initialHeight = height()
        XCTAssertGreaterThan(initialHeight, ChatMessageHeightCache.fallbackHeight)
        let id = try XCTUnwrap(list.messages.last?.id)
        list.updateMessage(text: String(repeating: "长回复内容\n\n", count: 50), status: .streaming, messageID: id)
        let grown = height()
        XCTAssertGreaterThan(grown, initialHeight)
        session.closeTurnRecord(turnID: turnID, outcome: .failed(stage: .requesting, message: "失败"), stage: .requesting)
        controller.handleUIStateChange(key: SessionUIState.runStageKey)
        XCTAssertNotEqual(list.messages.last?.id, id)
        XCTAssertEqual(height(), grown)

        let other = await agent.createSession(title: "Other")
        let next = other.addUserMessage("另一会话")
        other.openTurnRecord(turnID: next, modelRef: nil)
        controller.switchSession(to: other.id)
        other.uiState.onChange = nil
        XCTAssertEqual(height(), initialHeight, accuracy: 0.5)
        controller.switchSession(to: session.id)
        session.uiState.onChange = nil
        let restored = try XCTUnwrap(list.messages.last)
        XCTAssertEqual(height(), ChatMessageHeightCache().height(for: restored, width: table.bounds.width))
        XCTAssertLessThan(
            height(),
            initialHeight,
            "切回已完成会话不再分配留白"
        )
    }

    func testStageRefreshPreservesLiveContentAndCollapseChoice() async throws {
        let agent = makeIsolatedAgent(profile: .init(autoPersist: false, registerBuiltInTools: false))
        let session = await agent.createSession(title: "Live")
        session.addUserMessage("检查页面")
        let turnID = session.currentTurnID
        session.openTurnRecord(turnID: turnID, modelRef: nil)
        let controller = AppAgentViewController()
        controller.agent = agent
        controller.switchSession(to: session.id)
        session.uiState.onChange = nil // 精确驱动与生产相同的通知入口，不依赖调度时序。

        let runID = try recordActivity([
            .reasoning("先检查结构"),
            .toolStarted(.init(id: "slow", name: "web_fetch", arguments: ["url": .string("example")]))
        ], in: session)
        var timeline = try activity(in: session)
        controller.applyActivity(timeline)
        var message = try XCTUnwrap(controller.chatMessages.last)
        message.isActivityExpanded = false
        controller.handleActivityToggled(message)
        let originalID = message.id

        for stage in [AIAgentRunStage.tooling, .requesting, .streaming] {
            session.advanceTurnStage(turnID: turnID, stage: stage)
            controller.handleUIStateChange(key: SessionUIState.runStageKey)
            let updated = try XCTUnwrap(controller.chatMessages.last)
            XCTAssertEqual(updated.id, originalID, "阶段变化只刷新当前行，不重建整张表")
            XCTAssertEqual(updated.activity?.items, timeline.items)
            XCTAssertEqual(updated.activity?.stage, stage)
            XCTAssertEqual(updated.activity?.furthestStage, .tooling)
            XCTAssertFalse(updated.isActivityExpanded)
        }
        // 工具仍未落到 session.messages，显式重建也不能让实时内容消失。
        XCTAssertEqual(session.messages.count, 1)
        controller.reloadFromSession(reason: .browsing)
        XCTAssertEqual(controller.chatMessages.last?.activity?.items, timeline.items)
        XCTAssertFalse(try XCTUnwrap(controller.chatMessages.last).isActivityExpanded)

        session.uiState.appendRunActivity(.reasoning("等待期间收到的新内容"), runID: runID, turnID: turnID)
        timeline = try activity(in: session)
        controller.applyActivity(timeline)
        XCTAssertEqual(controller.chatMessages.last?.activity?.furthestStage, .tooling)

        // 另一个会话也从 turn 1 开始；相同 turnID 不能继承上一个会话的过程。
        let other = await agent.createSession(title: "Other")
        other.addUserMessage("新会话")
        other.openTurnRecord(turnID: other.currentTurnID, modelRef: nil)
        controller.switchSession(to: other.id)
        XCTAssertTrue(controller.chatMessages.last?.activity?.isEmpty == true)
        XCTAssertTrue(controller.chatMessages.last?.isActivityExpanded == true)
    }

    func testCompletedReasoningSurvivesReloadExpansionAndFollowingTurn() async throws {
        let agent = makeIsolatedAgent(profile: .init(autoPersist: false, registerBuiltInTools: false))
        let session = await agent.createSession(title: "Reasoning")
        let turnID = session.addUserMessage("解释结果")
        session.openTurnRecord(turnID: turnID, modelRef: nil)
        session.advanceTurnRound(turnID: turnID, roundCount: 2)
        let controller = AppAgentViewController()
        controller.agent = agent
        controller.switchSession(to: session.id)
        session.uiState.onChange = nil

        let reasoning = (1...30).map { "思考明细第 \($0) 行" }.joined(separator: "\n")
        try recordActivity([.reasoning(reasoning)], in: session)
        let live = try activity(in: session)
        controller.applyActivity(live)
        session.updateMessages(session.messages + [
            AIAgentMessage(role: .assistant, content: [.text("最终答案")], turnID: turnID)
        ])
        session.closeTurnRecord(turnID: turnID, outcome: .answered, stage: .finished)
        let record = try XCTUnwrap(session.turnRecord(turnID: turnID))
        controller.handleUIStateChange(key: SessionUIState.runStageKey)

        func firstAnswer() throws -> ChatMessage {
            try XCTUnwrap(controller.chatMessages.first {
                $0.role == .assistant && $0.turnID == turnID
            })
        }
        let finished = try firstAnswer()
        XCTAssertEqual(finished.text, "最终答案")
        XCTAssertFalse(finished.isActivityExpanded)
        XCTAssertEqual(finished.activity?.items.map(\.detail), [reasoning])
        XCTAssertEqual(finished.activity?.items.map(\.state), [.done])
        XCTAssertEqual(finished.activity?.startedAt, record.startedAt)
        XCTAssertEqual(finished.activity?.finishedAt, record.endedAt)
        XCTAssertEqual(finished.activity?.roundCount, 2)
        XCTAssertFalse(try XCTUnwrap(finished.activity).isRunning)
        let summary = finished.activity?.headerTitle()

        for expanded in [true, false, true] {
            var message = try firstAnswer()
            message.isActivityExpanded = expanded
            controller.handleActivityToggled(message)
            controller.reloadFromSession(reason: .browsing)
            controller.handleUIStateChange(key: "isStreaming")
            let reloaded = try firstAnswer()
            XCTAssertEqual(reloaded.isActivityExpanded, expanded)
            XCTAssertEqual(reloaded.activity?.items, finished.activity?.items)
            XCTAssertEqual(reloaded.activity?.headerTitle(), summary)
        }

        let nextTurnID = session.addUserMessage("下一问")
        session.openTurnRecord(turnID: nextTurnID, modelRef: nil)
        controller.reloadFromSession(reason: .browsing)
        XCTAssertEqual(try firstAnswer().activity?.items, finished.activity?.items)
        XCTAssertTrue(controller.chatMessages.last?.activity?.isEmpty == true)

        // 清空后可以复用 turn 1，但那已经不是同一次运行，即使还没来得及刷新空列表。
        session.clearHistory()
        let reusedTurnID = session.addUserMessage("清空后的问题")
        XCTAssertEqual(reusedTurnID, turnID)
        session.openTurnRecord(turnID: reusedTurnID, modelRef: nil)
        controller.handleUIStateChange(key: SessionUIState.runStageKey)
        controller.reloadFromSession(reason: .browsing)
        XCTAssertTrue(controller.chatMessages.last?.activity?.isEmpty == true)
    }

    func testTerminalWithoutWireActivityPreservesDisplayedDetails() async throws {
        let agent = makeIsolatedAgent(profile: .init(autoPersist: false, registerBuiltInTools: false))
        let outcomes: [AIAgentTurnRecord.Outcome] = [
            .empty, .cancelled, .interrupted, .failed(stage: .requesting, message: "连接失败")
        ]
        for outcome in outcomes {
            let session = await agent.createSession(title: "Terminal")
            let turnID = session.addUserMessage("检查页面")
            session.openTurnRecord(turnID: turnID, modelRef: nil)
            let controller = AppAgentViewController()
            controller.agent = agent
            controller.switchSession(to: session.id)
            session.uiState.onChange = nil

            try recordActivity([
                .reasoning("已经展示的思考"),
                .toolStarted(.init(id: "read", name: "file_read", arguments: ["path": .string("a")])),
                .toolFailed(id: "read", name: "file_read", message: "完整错误\n最后一行")
            ], in: session)
            let live = try activity(in: session)
            controller.applyActivity(live)
            session.closeTurnRecord(turnID: turnID, outcome: outcome, stage: .requesting)
            controller.reloadFromSession(reason: .browsing)
            let activity = try XCTUnwrap(controller.chatMessages.last?.activity)
            XCTAssertFalse(activity.isRunning)
            XCTAssertEqual(activity.items.map(\.detail), live.items.map(\.detail))
            XCTAssertEqual(activity.failedToolCount, 1)
            XCTAssertEqual(activity.failedStage, session.turnRecord(turnID: turnID)?.failedStage)
            XCTAssertFalse(try XCTUnwrap(controller.chatMessages.last).isActivityExpanded)
            let headerTitle = activity.headerTitle()
            if case .failed = outcome {
                XCTAssertTrue(headerTitle.hasPrefix("执行失败"), headerTitle)
            } else {
                XCTAssertTrue(headerTitle.contains("次工具失败"), headerTitle)
            }

            // 有 toolUse 不等于有最终结果；终局的自动 finish 不能擦掉实时错误。
            session.updateMessages(session.messages + [
                AIAgentMessage(role: .assistant, content: [.toolUse(.init(
                    id: "read", name: "file_read", arguments: ["path": .string("a")]
                ))], turnID: turnID)
            ])
            for _ in 0..<2 {
                controller.reloadFromSession(reason: .browsing)
                XCTAssertEqual(controller.chatMessages.last?.activity?.items.map(\.detail), activity.items.map(\.detail))
                XCTAssertEqual(controller.chatMessages.last?.activity?.failedToolCount, 1)
            }
        }
    }

    func testTerminalRefreshUsesRecordedFailureAndIgnoresLateLiveEvents() async throws {
        let agent = makeIsolatedAgent(profile: .init(autoPersist: false, registerBuiltInTools: false))
        let session = await agent.createSession(title: "Failure")
        session.addUserMessage("读取文件")
        let turnID = session.currentTurnID
        session.openTurnRecord(turnID: turnID, modelRef: nil)
        let controller = AppAgentViewController()
        controller.agent = agent
        controller.switchSession(to: session.id)
        session.uiState.onChange = nil

        let call = AIAgentMessage.ToolCall(id: "read", name: "file_read", arguments: [:])
        try recordActivity([.reasoning("先确认文件位置"), .toolStarted(call), .reasoning("等待读取结果")], in: session)
        let live = try activity(in: session)
        controller.applyActivity(live)
        var expanded = try XCTUnwrap(controller.chatMessages.last)
        expanded.isActivityExpanded = true
        controller.handleActivityToggled(expanded)

        session.updateMessages(session.messages + [
            AIAgentMessage(role: .assistant, content: [.text("准备读取文件"), .toolUse(call)], turnID: turnID),
            AIAgentMessage(role: .user, content: [.toolResult(.init(
                toolCallId: call.id, content: "完整错误\n最后一行", isError: true
            ))], turnID: turnID)
        ])
        session.closeTurnRecord(turnID: turnID, outcome: .failed(stage: .requesting, message: "后续请求失败"),
                                stage: .requesting)
        controller.handleUIStateChange(key: SessionUIState.runStageKey)
        controller.applyActivity(live) // 排在终局之后的旧工具事件，不可改回绿色/运行中。
        let final = try XCTUnwrap(controller.chatMessages.last)
        XCTAssertEqual(final.status, .error)
        XCTAssertTrue(final.isActivityExpanded)
        XCTAssertEqual(final.activity?.failedStage, .requesting)
        XCTAssertEqual(final.activity?.failedToolCount, 1)
        XCTAssertFalse(try XCTUnwrap(final.activity).isRunning)
        let activity = try XCTUnwrap(final.activity)
        XCTAssertEqual(activity.items.map(\.kind), [.thinking, .thinking, .tool, .thinking])
        XCTAssertEqual(activity.items.filter { $0.kind == .thinking }.map(\.detail),
                       ["先确认文件位置", "准备读取文件", "等待读取结果"])
        XCTAssertTrue(activity.items.first { $0.kind == .tool }?.detail.contains("最后一行") == true)
        XCTAssertFalse(activity.items.contains { $0.state == .running })

        for _ in 0..<3 {
            controller.reloadFromSession(reason: .browsing)
            XCTAssertEqual(controller.chatMessages.last?.activity?.items.map(\.detail), activity.items.map(\.detail))
            XCTAssertEqual(controller.chatMessages.last?.activity?.failedToolCount, 1)
        }
    }
}
#endif
