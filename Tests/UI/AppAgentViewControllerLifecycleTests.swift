#if canImport(UIKit)
import XCTest
@testable import AppAgent

@MainActor
final class AppAgentViewControllerLifecycleTests: XCTestCase {
    private final class WeakReference<T: AnyObject> {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    func testDecisionQueueAcceptsOnlySessionsOwnedByBoundAgent() async {
        let own = await AppAgentFailureDemo.make()
        let other = await AppAgentFailureDemo.make()
        let backgroundSession = await own.agent.createSession(title: "后台会话")
        let controller = AppAgentViewController()
        controller.agent = own.agent
        controller.switchSession(to: own.session.id)
        let request = DecisionRequest.privateNetworkAccess(host: "localhost", url: "http://localhost/")

        XCTAssertFalse(controller.enqueueDecision(
            request, sessionId: other.session.id, requestId: UUID(), complete: { _ in }
        ), "其它 agent 的请求必须交给责任链中的下一个面板")
        XCTAssertNil(controller.pendingDecisions[other.session.id])
        XCTAssertTrue(controller.enqueueDecision(
            request, sessionId: backgroundSession.id, requestId: UUID(), complete: { _ in }
        ), "当前 agent 的后台会话仍应排队等待切回")
        XCTAssertEqual(controller.pendingDecisions[backgroundSession.id]?.count, 1)
    }

    func testKeyboardLayoutPreservesPendingAnswerUntilSubmission() async throws {
        let demo = await AppAgentFailureDemo.make()
        let controller = AppAgentViewController()
        controller.agent = demo.agent
        controller.switchSession(to: demo.session.id)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()

        let question = DecisionRequest.clarification(question: "怎么去？", choices: ["步行"], allowsCustomInput: true)
        var answers: [DecisionOutcome] = []
        for _ in 0..<2 {
            XCTAssertTrue(controller.enqueueDecision(
                question, sessionId: demo.session.id, requestId: UUID()
            ) { answer in
                answers.append(answer)
            })
        }
        let card = controller.chatPanelView.decisionCard
        let scroll = try XCTUnwrap(card.subviews.compactMap { view in
            view as? UIScrollView
        }.first)
        let editor = try XCTUnwrap(scroll.subviews.compactMap { view in
            view as? UITextView
        }.first)
        let submit = try XCTUnwrap(card.subviews.first { view in
            view.accessibilityIdentifier == "appagent.decision.confirm"
        } as? UIButton)

        editor.text = "骑车"
        card.textViewDidChange(editor)
        controller.layoutInputBar(reason: .keyboard)
        XCTAssertEqual(editor.text, "骑车")
        XCTAssertTrue(submit.isEnabled)
        try invokeRegisteredAction(submit)
        XCTAssertEqual(answers, [.answer("骑车")])
        XCTAssertFalse(card.isHidden)
        XCTAssertEqual(editor.text, "")
        XCTAssertFalse(submit.isEnabled)
    }

    func testNewSessionCompletionDoesNotSwitchReboundAgent() async throws {
        let own = await AppAgentFailureDemo.make()
        let replacement = await AppAgentFailureDemo.make()
        let controller = AppAgentViewController()
        controller.agent = own.agent
        controller.switchSession(to: own.session.id)
        controller.startNewSession()
        controller.agent = replacement.agent
        controller.switchSession(to: replacement.session.id)
        for _ in 0..<200 {
            if own.agent.allSessions.count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(own.agent.allSessions.count, 2)
        XCTAssertTrue(controller.currentSession === replacement.session,
                      "旧 agent 的新建结果不能把换绑后的面板切回去")
    }

    func testAutoRevealRestoresWaitingRoundWithoutAnotherModelEvent() async throws {
        let demo = await AppAgentFailureDemo.make(stepDelay: 10_000_000_000)
        await demo.prepare(.firstRequest)
        let controller = AppAgentViewController()
        controller.agent = demo.agent
        controller.switchSession(to: demo.session.id)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            demo.session.cancel()
        }
        controller.view.layoutIfNeeded()
        controller.setChatPanelDetent(.peek, animated: false)
        XCTAssertTrue(controller.chatPanelCoordinator.isFullyCollapsed)

        // 隔离动画期间错过全部阶段通知的情况。模拟模型保持静默，展开只能从执行记录恢复。
        demo.session.uiState.onChange = nil
        controller.sendMessage(text: "等待模型")
        let placeholder = try XCTUnwrap(controller.chatMessages.last?.activity)
        XCTAssertTrue(placeholder.showsStageStrip)
        XCTAssertEqual(placeholder.headerTitle(), "第 1 轮 · 准备请求…")
        for _ in 0..<200 {
            if controller.chatMessages.last?.activity?.stage == .requesting {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.chatPanelCoordinator.currentDetent, .half)
        let waiting = try XCTUnwrap(controller.chatMessages.last?.activity)
        XCTAssertEqual(waiting.stage, .requesting)
        XCTAssertNotNil(waiting.requestStartedAt)
        XCTAssertTrue(waiting.showsStageStrip)
        XCTAssertEqual(demo.provider.requestCount, 1)

        func waitingLabel(in view: UIView) -> UILabel? {
            if let label = view as? UILabel, label.text?.hasPrefix("第 1 轮 · 等待模型响应") == true {
                return label
            }
            return view.subviews.lazy.compactMap {
                waitingLabel(in: $0)
            }.first
        }
        let label = try XCTUnwrap(waitingLabel(in: controller.chatPanelView))
        XCTAssertNotNil(label.window)
        func containsRequestIcon(_ view: UIView) -> Bool {
            guard !view.isHidden else {
                return false
            }
            if view.accessibilityIdentifier == "appagent.runStage.requesting" {
                return true
            }
            return view.subviews.contains(where: containsRequestIcon)
        }
        XCTAssertTrue(containsRequestIcon(controller.chatPanelView))
        let initial = label.text
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if label.text != initial {
                break
            }
        }
        XCTAssertNotEqual(label.text, initial)
        XCTAssertEqual(demo.provider.requestCount, 1)
    }

    func testReleasingChatDuringRequestDoesNotRetainController() async throws {
        let demo = await AppAgentFailureDemo.make(stepDelay: 10_000_000_000)
        await demo.prepare(.firstRequest)
        var controller: AppAgentViewController? = AppAgentViewController()
        let weakController = WeakReference(try XCTUnwrap(controller))
        controller?.agent = demo.agent
        controller?.switchSession(to: demo.session.id)
        controller?.loadViewIfNeeded()
        controller?.sendMessage(text: "等待模型")
        let consumer = try XCTUnwrap(controller?.currentStreamTask)
        defer { demo.session.cancel() }
        for _ in 0..<200 {
            if demo.provider.requestCount > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(demo.provider.requestCount, 0)
        controller = nil
        XCTAssertNil(weakController.value, "等待流事件的消费者不能强持有面板")
        XCTAssertTrue(consumer.isCancelled, "面板释放即结束观察")
        XCTAssertTrue(demo.session.isRunning, "面板释放后会话继续跑")
        demo.session.cancel()
        await consumer.value
    }

    /// 换绑 agent 不替用户拍板：旧会话的授权继续挂起，换绑回来时卡片重新贴出。
    func testRebindingAgentKeepsPreviousDecisionWaiting() async throws {
        let own = await AppAgentFailureDemo.make()
        let replacement = await AppAgentFailureDemo.make()
        let controller = AppAgentViewController()
        controller.agent = own.agent
        controller.switchSession(to: own.session.id)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        let answer = Task {
            await own.session.requestDecision(.privateNetworkAccess(
                host: "localhost", url: "http://localhost/"
            ))
        }
        defer {
            answer.cancel()
        }
        for _ in 0..<200 {
            if controller.pendingDecisions[own.session.id]?.isEmpty == false {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(controller.pendingDecisions[own.session.id]?.isEmpty ?? true)

        controller.agent = replacement.agent
        XCTAssertTrue(controller.pendingDecisions.isEmpty)
        XCTAssertTrue(controller.chatPanelView.decisionCard.isHidden)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertGreaterThan(controller.decisionCardController.pendingCount, 0, "换绑后请求必须继续等用户")

        controller.agent = own.agent
        controller.switchSession(to: own.session.id)
        XCTAssertEqual(controller.pendingDecisions[own.session.id]?.count, 1, "换绑回来要重新拿到这张卡")
        controller.view.layoutIfNeeded()
        XCTAssertFalse(controller.chatPanelView.decisionCard.isHidden)

        answer.cancel()
        let outcome = await answer.value
        XCTAssertNotEqual(outcome, .allowOnce, "取消后不能被当成用户同意")
    }

    func testRebindingAgentDetachesPreviousSessionObservationAndConsumer() async throws {
        let demo = await AppAgentFailureDemo.make(stepDelay: 10_000_000_000)
        await demo.prepare(.firstRequest)
        let replacement = await AppAgentFailureDemo.make()
        let controller = AppAgentViewController()
        controller.agent = demo.agent
        controller.switchSession(to: demo.session.id)
        controller.loadViewIfNeeded()
        controller.sendMessage(text: "旧会话")
        let consumer = try XCTUnwrap(controller.currentStreamTask)
        defer { demo.session.cancel() }
        XCTAssertNotNil(demo.session.uiState.onChange)

        controller.agent = replacement.agent
        XCTAssertNil(demo.session.uiState.onChange)
        XCTAssertTrue(consumer.isCancelled, "换绑应立即解除旧订阅")
        XCTAssertTrue(demo.session.isRunning)
        XCTAssertNil(controller.currentStreamTask)
        controller.switchSession(to: replacement.session.id)
        demo.session.cancel()
        await consumer.value
        XCTAssertTrue(controller.currentSession === replacement.session)
    }
}
#endif
