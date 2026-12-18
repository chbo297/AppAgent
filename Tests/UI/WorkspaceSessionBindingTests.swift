#if canImport(UIKit)
import XCTest
import UIKit
import WebKit
@testable import AppAgent

@MainActor
final class WorkspaceSessionBindingTests: XCTestCase {
    private func session(_ id: String) throws -> AISession {
        let session = AISession(id: id)
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>workspace</main>"
            data.h5.state["tab"] = "initial"
        }
        return session
    }

    private func webView(_ page: AppAgentWorkspacePageVC) throws -> WKWebView {
        try XCTUnwrap(page.view.subviews.flatMap(\.subviews).first { view in
            view is WKWebView
        } as? WKWebView)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "WorkspaceTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Workspace condition did not complete"
        ])
    }

    private func evaluate(_ source: String, on webView: WKWebView) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(source) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as? String)
                }
            }
        }
    }

    func testPanelMotionPublishesOneFinalWebLayout() async throws {
        let agent = makeIsolatedAgent()
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>workspace</main>"
            data.isShown = true
        }
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        let controller = ui.viewController
        let panel = controller.chatPanelCoordinator
        let container = try XCTUnwrap(controller.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        try await waitUntil {
            page.isPageReady && !panel.dragScrollView.isMovementActive
        }
        let web = try webView(page)
        _ = try await evaluate("""
            window.panelLayouts = 0;
            window.addEventListener('appagent:layout', () => window.panelLayouts++);
            null
            """, on: web)
        panel.move(to: .peek, animated: false)
        panel.move(to: .half, animated: false)
        panel.move(to: .full, animated: false)
        try await waitUntil {
            !panel.dragScrollView.isMovementActive
        }
        let count = try await evaluate("String(window.panelLayouts)", on: web)
        XCTAssertEqual(count, "1")
        XCTAssertTrue(container.currentChild === page)
    }

    func testToggleDocksToAllSafeEdgesAndRestoresForEachPage() throws {
        let page = AppAgentWorkspacePageVC()
        let first = try session("first")
        let second = try session("second")
        defer {
            page.releaseResources()
        }
        try page.render(session: first)
        page.view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        page.additionalSafeAreaInsets = UIEdgeInsets(top: 50, left: 12, bottom: 34, right: 20)
        page.view.setNeedsLayout()
        page.view.layoutIfNeeded()
        let button = try XCTUnwrap(page.view.subviews.compactMap { view in
            view as? AppAgentPageToggleButton
        }.first)
        let limits = page.view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 28, dy: 28)
        XCTAssertEqual(button.center, limits.origin)
        let backdrop = try XCTUnwrap(page.view.subviews.compactMap { view in
            view as? UIVisualEffectView
        }.first)
        func assertToggleOverlay(at center: CGPoint, line: UInt = #line) throws {
            XCTAssertEqual(backdrop.center, center, line: line)
            XCTAssertEqual(backdrop.bounds.size, button.intrinsicContentSize, line: line)
            let overlays = try XCTUnwrap(page.workspaceLayoutPayload()?["overlays"] as? [[String: Any]], line: line)
            let toggle = try XCTUnwrap(overlays.first { overlay in
                overlay["kind"] as? String == "workspaceToggle"
            }, line: line)
            let rect = try XCTUnwrap(toggle["rect"] as? [String: CGFloat], line: line)
            XCTAssertEqual(rect, ["x": center.x - 22, "y": center.y - 22, "width": 44, "height": 44], line: line)
        }
        try assertToggleOverlay(at: limits.origin)
        let cases: [(CGPoint, SessionWorkspace.TogglePosition)] = [
            (CGPoint(x: limits.minX + 2, y: limits.midY), .init(edge: .left, fraction: 0.5)),
            (CGPoint(x: limits.maxX - 2, y: limits.midY), .init(edge: .right, fraction: 0.5)),
            (CGPoint(x: limits.midX, y: limits.minY + 2), .init(edge: .top, fraction: 0.5)),
            (CGPoint(x: limits.midX, y: limits.maxY - 2), .init(edge: .bottom, fraction: 0.5))
        ]
        for (point, expected) in cases {
            XCTAssertEqual(SessionWorkspace.TogglePosition.nearest(to: point, in: limits), expected)
        }
        let position = SessionWorkspace.TogglePosition(edge: .bottom, fraction: 0.25)
        try first.updateWorkspace { workspace in
            workspace.togglePosition = position
        }
        try page.render(session: first)
        XCTAssertEqual(button.center, CGPoint(x: limits.minX + limits.width / 4, y: limits.maxY))
        try assertToggleOverlay(at: button.center)
        try page.render(session: second)
        XCTAssertEqual(button.center, limits.origin)
        page.view.frame.size = CGSize(width: 800, height: 400)
        page.view.layoutIfNeeded()
        try page.render(session: first)
        let rotated = page.view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 28, dy: 28)
        XCTAssertEqual(button.center, CGPoint(x: rotated.minX + rotated.width / 4, y: rotated.maxY))
        XCTAssertEqual(backdrop.center, button.center)
    }

    func testTitleAndStateUpdatePreserveLoadedDocument() async throws {
        let session = try session("rename")
        let page = AppAgentWorkspacePageVC()
        defer {
            page.releaseResources()
        }
        try page.render(session: session)
        try await waitUntil {
            page.isPageReady
        }
        let web = try webView(page)
        try session.updateWorkspace { workspace in
            workspace.title = "新标题"
            workspace.h5.state["tab"] = "second"
        }
        try page.render(session: session)
        XCTAssertIdentical(try webView(page), web)
        let value = try await evaluate("window.appAgent.workspace.state.tab", on: web)
        XCTAssertEqual(value, "second")
    }

    func testStateChangesDuringLoadingUseLatestSessionData() async throws {
        let session = try session("loading")
        let page = AppAgentWorkspacePageVC()
        defer {
            page.releaseResources()
        }
        try page.render(session: session)
        XCTAssertFalse(page.isPageReady)
        try session.updateH5State(["tab": "latest"])
        try page.render(session: session)
        try await waitUntil {
            page.isPageReady
        }
        let value = try await evaluate("window.appAgent.workspace.state.tab", on: webView(page))
        XCTAssertEqual(value, "latest")
    }

    func testHiddenPageWritesBoundSessionWithoutInstalledUI() async throws {
        let session = try session("hidden")
        let page = AppAgentWorkspacePageVC()
        defer {
            page.releaseResources()
        }
        try page.render(session: session)
        try await waitUntil {
            page.isPageReady
        }
        page.deactivate()
        _ = try await evaluate("window.appAgent.workspace.setState('tab', 'background'); null", on: webView(page))
        try await waitUntil {
            session.workspace.h5.state["tab"] == "background"
        }
        XCTAssertEqual(session.workspace.h5.state["tab"], "background")
    }

    func testSharedPageRebindsToDistinctSessionWithSameID() async throws {
        let first = try session("same-id")
        let second = try session("same-id")
        try second.updateH5State(["tab": "second"])
        let page = AppAgentWorkspacePageVC()
        defer {
            page.releaseResources()
        }
        try page.render(session: first)
        try await waitUntil {
            page.isPageReady
        }
        let oldWebView = try webView(page)
        try page.render(session: second)
        try await waitUntil {
            page.isPageReady
        }
        let newWebView = try webView(page)
        XCTAssertFalse(oldWebView === newWebView)
        _ = try await evaluate("window.appAgent.workspace.setState('tab', 'updated-second'); null", on: newWebView)
        try await waitUntil {
            second.workspace.h5.state["tab"] == "updated-second"
        }
        XCTAssertEqual(first.workspace.h5.state["tab"], "initial")
    }

    func testPageWriteDoesNotMarkUnsentNativeFieldsAsDisplayed() async throws {
        let session = try session("interleaved")
        let page = AppAgentWorkspacePageVC()
        defer {
            page.releaseResources()
        }
        try page.render(session: session)
        try await waitUntil {
            page.isPageReady
        }
        let webView = try webView(page)
        // 不创建工作区 UI 观察者，明确制造 Session 已更新、页面尚未刷新的窗口。
        try session.updateH5State(["native": "latest"])
        _ = try await evaluate("window.appAgent.workspace.setState('tab', 'page'); null", on: webView)
        try await waitUntil {
            session.workspace.h5.state["tab"] == "page"
        }
        try page.render(session: session)
        let value = try await evaluate("window.appAgent.workspace.state.native", on: webView)
        XCTAssertEqual(value, "latest")
        XCTAssertEqual(session.workspace.h5.state["tab"], "page")
    }

    func testReplacingHostKeepsSameControllerConnected() {
        let controller = AppAgentViewController()
        let first = WorkspaceActionHost()
        let second = WorkspaceActionHost()
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        defer {
            workspace.tearDown()
        }
        workspace.configure(host: first)
        workspace.configure(host: second)
        XCTAssertTrue(controller.workspace === workspace)
        XCTAssertNotNil(controller.onWorkspaceTapped)
        XCTAssertNil(controller.onNavigationAccessoryTapped)
    }

    func testSwitchViewFromBallAndFromH5RestoresChatPanel() async throws {
        let agent = AIAgent(id: "switch-view", profile: .init(autoPersist: false, registerBuiltInTools: false),
                            sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession()
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow(), displayState: .collapsed)
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>workspace</main>"
            data.isShown = false
        }
        // The bridge accepts commands from a WebView attached to the visible workspace.
        let hostWindow = UIWindow(frame: ui.viewController.view.bounds)
        hostWindow.rootViewController = ui.viewController
        hostWindow.isHidden = false
        ui.show()
        defer {
            hostWindow.isHidden = true
            ui.hide()
            ui.workspace.tearDown()
        }
        let tool = AppAgentWorkspaceTool()
        let opened = try await tool.execute(arguments: [
            "op": .string("switch_view"), "target": .string("workspace"), "trigger": .string("now")
        ], session: session)
        guard case .text = opened else {
            return XCTFail("Could not open Workspace from the ball: \(opened)")
        }
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        try await waitUntil {
            page.isPageReady
        }
        let web = try webView(page)
        session.setChatPanel(.full)
        ui.viewController.applySessionChatPanel(.full, animated: false)
        try await waitUntil {
            ui.viewController.chatPanelCoordinator.isFullyCollapsed
        }
        XCTAssertFalse(ui.viewController.inputBar.isCollapsed)
        XCTAssertFalse(ui.viewController.chatPanelContainer.isHidden)
        XCTAssertTrue(ui.viewController.chatPanelContainer.isUserInteractionEnabled)
        XCTAssertEqual(ui.viewController.chatPanelCoordinator.currentDetent, .peek)
        let handle = ui.viewController.chatPanelView.dragHandleAreaView
        XCTAssertFalse(handle.isHidden)
        XCTAssertGreaterThan(handle.bounds.height, 0)
        XCTAssertLessThan(handle.convert(handle.bounds, to: ui.viewController.view).minY,
                          ui.viewController.inputBar.frame.minY)
        XCTAssertEqual(session.chatPanel, .full)
        func switchFromPage(_ target: String, fullscreen: Bool = false) async throws -> Bool {
            try await withCheckedThrowingContinuation { continuation in
                web.callAsyncJavaScript("return (await appAgent.workspace.switchView(target, options)).ok",
                                        arguments: ["target": target, "options": ["fullscreen": fullscreen]],
                                        in: nil, in: .page) { result in
                    continuation.resume(with: result.map { value in
                        value as? Bool == true
                    })
                }
            }
        }
        page.suspendInteraction()
        let inactive = try await switchFromPage("chatPanel")
        XCTAssertFalse(inactive)
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertTrue(ui.viewController.isChatPanelYieldingToWorkspace)
        page.setWorkspaceActive(true)
        let response = try await switchFromPage("chatPanel")
        XCTAssertTrue(response)
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertEqual(session.chatPanel, .full)
        try await waitUntil {
            ui.viewController.chatPanelCoordinator.currentDetent == .full
                && !ui.viewController.chatPanelCoordinator.isFullyCollapsed
        }
        XCTAssertFalse(ui.viewController.isChatPanelYieldingToWorkspace)
        let fullscreen = try await switchFromPage("workspace", fullscreen: true)
        XCTAssertTrue(fullscreen)
        XCTAssertEqual(page.workspaceLayoutPayload()?["inputMode"] as? String, "ball")
        XCTAssertTrue(container.currentChild === page)
        XCTAssertEqual(session.chatPanel, .full)
        let restored = try await switchFromPage("chatPanel")
        XCTAssertTrue(restored)
        XCTAssertEqual(page.workspaceLayoutPayload()?["inputMode"] as? String, "expanded")
        XCTAssertEqual(ui.viewController.chatPanelCoordinator.currentDetent, .full)
        XCTAssertThrowsError(try ui.switchView(to: .workspace, for: AISession(id: session.id)))
        let impostor = AISession(id: session.id)
        XCTAssertFalse(ui.workspace.revealHostInterface(for: impostor))
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertTrue(ui.workspace.revealHostInterface(for: session))
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertFalse(ui.viewController.inputBar.isCollapsed)
        XCTAssertTrue(ui.viewController.chatPanelCoordinator.isAtPeekDetent)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertNotNil(session.workspace.h5.files["index.html"])
        XCTAssertEqual(session.chatPanel, .collapsed)
        try ui.switchView(to: .workspace, for: session)
        try await waitUntil {
            page.isPageReady
        }
        let folded = try await switchFromPage("workspace")
        XCTAssertTrue(folded)
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertFalse(ui.viewController.chatPanelContainer.isHidden)
        XCTAssertTrue(ui.viewController.isChatPanelYieldingToWorkspace)
        XCTAssertTrue(ui.viewController.chatPanelCoordinator.isFullyCollapsed)
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertEqual(session.chatPanel, .collapsed)

        ui.viewController.setChatPanelDetent(.half, animated: false)
        try await waitUntil {
            !ui.viewController.isChatPanelYieldingToWorkspace && session.chatPanel == .half
        }
        XCTAssertTrue(session.workspace.isShown)

        try ui.switchView(to: .workspace, for: session, animated: false)
        try session.updateWorkspace { data in
            data.isShown = false
        }
        try await waitUntil {
            !ui.viewController.isChatPanelYieldingToWorkspace
                && ui.viewController.chatPanelCoordinator.currentDetent == .half
        }
        XCTAssertEqual(session.chatPanel, .half)
    }

    func testFullscreenKeepsWorkspaceLiveAcrossInputChangesAndAllowsExplicitHide() async throws {
        let agent = makeIsolatedAgent()
        let session = await agent.createSession()
        session.setChatPanel(.full)
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        let controller = ui.viewController
        let tool = AppAgentWorkspaceTool()
        let write = try await tool.execute(arguments: [
            "op": .string("write"), "trigger": .string("now"), "fullscreen": .bool(true),
            "files": .object(["index.html": .string("<main>全屏浏览</main>")])
        ], session: session)
        guard case .json(.object(let preview)) = write else {
            return XCTFail("Missing fullscreen write receipt")
        }
        XCTAssertEqual(preview["focused"], .bool(true))
        XCTAssertEqual(ui.displayState, .collapsed)
        XCTAssertFalse(controller.chatPanelContainer.isUserInteractionEnabled)
        XCTAssertTrue(ui.state.isWorkspaceExpanded)
        XCTAssertNotNil(ui.workspace.liveReport(session: session))
        XCTAssertEqual(session.chatPanel, .full)

        try ui.switchView(to: .workspace, for: session, fullscreen: true, animated: false)
        XCTAssertEqual(session.uiBinding?.isWorkspaceVisible, true)
        XCTAssertEqual(session.uiBinding?.isChatPanelVisible, false)
        let overlays = ui.workspaceOverlays(in: controller.view).compactMap { area in
            area["kind"] as? String
        }
        XCTAssertEqual(overlays, ["ball"])

        controller.inputBarDidRequestExpand(controller.inputBar)
        try await waitUntil {
            controller.chatPanelCoordinator.currentDetent == .full && !controller.inputBar.isCollapsed
        }
        XCTAssertEqual(session.chatPanel, .full)
        XCTAssertEqual(session.uiBinding?.isChatPanelVisible, true)
        XCTAssertTrue(ui.state.isWorkspaceExpanded)

        let show = try await tool.execute(arguments: [
            "op": .string("show_layer"), "trigger": .string("now"), "fullscreen": .bool(true)
        ], session: session)
        guard case .json(.object(let shown)) = show else {
            return XCTFail("Missing fullscreen show receipt")
        }
        XCTAssertEqual(shown["onScreen"], .bool(true))
        XCTAssertTrue(ui.state.isInputBarCollapsed)
        ui.setDisplayState(.collapsed, animated: false)
        XCTAssertTrue(ui.state.isWorkspaceExpanded)
        XCTAssertNotNil(ui.workspace.liveReport(session: session))

        _ = try await tool.execute(arguments: ["op": .string("hide_layer")], session: session)
        try await waitUntil {
            !ui.state.isWorkspaceExpanded && ui.workspace.liveReport(session: session) == nil
        }
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertTrue(ui.state.isInputBarCollapsed)

        let opened = try await tool.execute(arguments: [
            "op": .string("switch_view"), "target": .string("workspace"),
            "trigger": .string("now"), "fullscreen": .bool(true)
        ], session: session)
        guard case .text = opened else {
            return XCTFail("Could not reopen fullscreen Workspace from the ball")
        }
        XCTAssertTrue(ui.state.isInputBarCollapsed)
        XCTAssertNotNil(ui.workspace.liveReport(session: session))
        let other = await agent.createSession()
        try other.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>另一会话</main>"
            data.isShown = true
        }
        try ui.setSession(other)
        XCTAssertNil(session.uiBinding)
        XCTAssertFalse(ui.state.isWorkspaceExpanded)
        XCTAssertEqual(session.chatPanel, .full)
    }

    func testFirstLayoutRevealsLiveProgressUntilChatReopensOrTurnEnds() async throws {
        let agent = makeIsolatedAgent()
        let session = await agent.createSession()
        let background = await agent.createSession()
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow(), displayState: .expanded)
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        let turn = session.addUserMessage("展示布局")
        let run = UUID()
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        let record = try XCTUnwrap(session.turnRecord(turnID: turn))
        session.uiState.beginRunActivity(runID: run)
        session.uiState.openRunActivity(runID: run, turnID: turn, startedAt: record.startedAt)
        let tool = AppAgentWorkspaceTool()
        let arguments: [String: JSONValue] = [
            "op": .string("write"), "trigger": .string("preview"),
            "files": .object(["index.html": .string("<main>页面框架</main>")])
        ]
        let receipt = try await tool.execute(arguments: arguments, session: background)
        guard case .json(.object(let fields)) = receipt else {
            return XCTFail("Missing write receipt")
        }
        XCTAssertEqual(fields["previewError"], .string("not_foreground"))
        XCTAssertEqual(fields["focused"], .bool(false))
        XCTAssertTrue(background.workspace.hasContent)
        XCTAssertEqual(ui.displayState, .expanded)

        let firstWrite = try await AIAgentTurnRecord.$executingRunID.withValue(run) {
            try await tool.execute(arguments: arguments, session: session)
        }
        guard case .json(.object(let preview)) = firstWrite else {
            return XCTFail("Missing preview receipt")
        }
        XCTAssertEqual(preview["focused"], .bool(true))
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertFalse(ui.viewController.chatPanelContainer.isHidden)
        XCTAssertTrue(ui.viewController.isChatPanelYieldingToWorkspace)
        XCTAssertEqual(ui.viewController.chatPanelCoordinator.currentDetent, .peek)
        XCTAssertTrue(session.workspace.isShown)
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        try await waitUntil {
            page.isPageReady
        }
        func waitForDetail(_ expected: String?) async throws {
            let web = try webView(page)
            for _ in 0..<100 {
                let detail: String? = try await withCheckedThrowingContinuation { continuation in
                    web.callAsyncJavaScript("return globalThis.appAgentProgressCard?.body.textContent ?? null",
                                            arguments: [:], in: nil, in: .defaultClient) { result in
                        continuation.resume(with: result.map { value in
                            value as? String
                        })
                    }
                }
                if detail == expected {
                    return
                }
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            XCTFail("Workspace progress did not reach the expected state")
        }
        try await waitUntil {
            ui.viewController.chatPanelCoordinator.isFullyCollapsed
        }
        let hiddenActivity = ui.viewController.chatPanelView.listView.messages.last?.activity
        session.uiState.appendStreamingText("已处理的上一阶段")
        session.uiState.beginActivityAttempt(runID: run, turnID: turn)
        session.advanceTurnStage(turnID: turn, stage: .streaming, runID: run)
        session.uiState.appendRunActivity(.reasoning("这一阶段的思考"), runID: run, turnID: turn)
        try await waitForDetail("")
        try await waitUntil {
            !page.view.subviews.contains { view in
                view is AppAgentWorkspaceProgressView && !view.isHidden
            }
        }
        session.uiState.appendStreamingText("正在补充 <详情>")
        try await waitForDetail("正在补充 <详情>")
        let web = try webView(page)
        let animationCheck = """
            const card = globalThis.appAgentProgressCard;
            if (card.label.data !== '正在生成' || card.dots.hidden || card.dots.textContent !== '...') {
                return false;
            }
            const animation = card.dots.getAnimations()[0];
            if (matchMedia('(prefers-reduced-motion: reduce)').matches) {
                return !animation;
            }
            if (!animation) {
                return false;
            }
            animation.pause();
            const frames = [50, 450, 850, 1250].map(time => {
                animation.currentTime = time;
                return getComputedStyle(card.dots).clipPath;
            });
            animation.play();
            return new Set(frames).size === 3 && frames[0] === frames[3];
            """
        let cycles: Bool = try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(animationCheck, arguments: [:], in: nil, in: .defaultClient) { result in
                continuation.resume(with: result.map { value in
                    value as? Bool == true
                })
            }
        }
        XCTAssertTrue(cycles)
        let placement = try await evaluate("""
            (() => {
                const host = document.querySelector('[data-appagent-progress]');
                const bounds = host.getBoundingClientRect();
                return String(bounds.left > innerWidth / 4 && bounds.top >= 0 && bounds.height > 0
                    && bounds.height <= 72 && getComputedStyle(host).pointerEvents === 'none'
                    && !host.shadowRoot && !host.textContent);
            })()
            """, on: webView(page))
        XCTAssertEqual(placement, "true")
        XCTAssertEqual(ui.viewController.chatPanelView.listView.messages.last?.activity, hiddenActivity)

        try ui.switchView(to: .chatPanel, for: session, animated: false)
        try await waitForDetail(nil)
        try await waitUntil {
            ui.viewController.lastChatContent == ChatContentVersion(session)
        }
        let read = try await tool.execute(arguments: ["op": .string("read")], session: session)
        guard case .json(.object(let covered)) = read else {
            return XCTFail("Missing Workspace visibility")
        }
        XCTAssertEqual(covered["onScreen"], .bool(true))
        XCTAssertEqual(covered["focused"], .bool(false))
        _ = try await AIAgentTurnRecord.$executingRunID.withValue(run) {
            try await tool.execute(arguments: [
                "op": .string("edit"), "path": .string("index.html"),
                "old": .string("页面框架"), "new": .string("分区详情")
            ], session: session)
        }
        XCTAssertEqual(ui.displayState, .expanded)
        try ui.switchView(to: .workspace, for: session, animated: false)
        try await waitUntil {
            page.isPageReady
        }
        try await waitForDetail("正在补充 <详情>")
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        session.uiState.setStreaming(false)
        try await waitForDetail(nil)
        XCTAssertTrue(session.workspace.isShown)
    }

    func testReplyButtonsSelectContentIndependentlyOfWorkspaceVisibility() async throws {
        let agent = makeIsolatedAgent()
        let session = await agent.createSession()
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow(), displayState: .expanded)
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        var answers: [ChatMessage] = []
        for text in ["A", "B", "C"] {
            let turn = session.addUserMessage(text)
            let run = UUID()
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
            if text != "B" {
                try AIAgentTurnRecord.$executingRunID.withValue(run) {
                    try session.updateWorkspace { data in
                        data.h5.files["index.html"] = "<main>\(text)</main>"
                    }
                }
            }
            session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
            let reply = AIAgentMessage(role: .assistant, content: [.text(text)], turnID: turn)
            let rows = ChatMessageAssembler.assemble(session.messages + [reply], turnRecords: session.turnRecords)
            answers.append(try XCTUnwrap(rows.last))
        }
        let list = ui.viewController.chatPanelView.listView
        try await waitUntil {
            list.workspaceButtonState?(answers[2]).selected == true
        }
        XCTAssertEqual(answers.map(\.offersWorkspace), [true, false, true])
        list.setMessages(answers)
        let table = try XCTUnwrap(list.subviews.compactMap { view in
            view as? UITableView
        }.first)
        func replyButton(_ row: Int) throws -> UIButton {
            let index = IndexPath(row: row, section: 0)
            table.scrollToRow(at: index, at: .middle, animated: false)
            table.layoutIfNeeded()
            return try XCTUnwrap((table.cellForRow(at: index) as? ChatMessageCell)?.browseButton)
        }
        XCTAssertTrue(try replyButton(2).isSelected)
        XCTAssertTrue(try replyButton(1).isHidden)
        let firstButton = try replyButton(0)
        let firstCell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)) as? ChatMessageCell)
        let glyph = try XCTUnwrap(firstButton.subviews.compactMap { view in
            view as? AppAgentPageToggleGlyph
        }.first)
        let icon = glyph.convert(glyph.bounds, to: firstCell)
        let text = firstCell.messageTextView.convert(firstCell.messageTextView.bounds, to: firstCell)
        XCTAssertEqual(icon.minX, text.minX, accuracy: 0.5)
        XCTAssertEqual(icon.minY - text.maxY, 8, accuracy: 0.5)
        XCTAssertEqual(icon.size, CGSize(width: 18, height: 15))
        XCTAssertEqual(glyph.layer.borderWidth, 0)
        let pane = try XCTUnwrap(glyph.subviews.first)
        let unselectedSize = pane.frame.size
        XCTAssertEqual(pane.backgroundColor, AppAgentAppearance.secondaryText)
        XCTAssertEqual(firstButton.bounds.size, CGSize(width: 44, height: 44))
        XCTAssertNil(firstButton.currentTitle)
        XCTAssertEqual(firstButton.accessibilityLabel, "填充到工作区")
        XCTAssertFalse(firstButton.isSelected)
        firstButton.sendActions(for: .touchUpInside)
        XCTAssertTrue(firstButton.isSelected)
        XCTAssertEqual(pane.frame.size, unselectedSize)
        XCTAssertEqual(pane.backgroundColor, AppAgentAppearance.accent)
        XCTAssertTrue(ui.workspace.buttonState(for: answers[0]).selected)
        XCTAssertFalse(ui.workspace.buttonState(for: answers[2]).selected)
        XCTAssertEqual(ui.displayState, .expanded)
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        try await waitUntil {
            page.isPageReady
        }
        let shown = try await evaluate("document.querySelector('main').textContent", on: webView(page))
        XCTAssertEqual(shown, "A")
        ui.viewController.onWorkspaceTapped?()
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertTrue(ui.workspace.buttonState(for: answers[0]).selected)
        list.onBrowseWorkspace?(answers[2])
        XCTAssertTrue(ui.workspace.buttonState(for: answers[2]).selected)
        XCTAssertEqual(session.workspace.h5.files["index.html"], "<main>C</main>")
        list.onBrowseWorkspace?(answers[2])
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertTrue(ui.workspace.buttonState(for: answers[2]).selected)
        ui.viewController.onWorkspaceTapped?()
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertTrue(ui.workspace.buttonState(for: answers[2]).selected)
    }

    func testBrowseBelongsToAnsweredTurnAndSurvivesEncoding() async throws {
        let session = try session("browse")
        let id = session.addUserMessage("生成页面")
        let run = UUID()
        session.openTurnRecord(turnID: id, modelRef: nil, runID: run)
        let tool = AppAgentWorkspaceTool()
        let arguments: [String: JSONValue] = [
            "op": .string("switch_view"), "target": .string("workspace"), "trigger": .string("button")
        ]
        let wrongRun = try await AIAgentTurnRecord.$executingRunID.withValue(UUID()) {
            try await tool.execute(arguments: arguments, session: session)
        }
        guard case .error = wrongRun else {
            return XCTFail("Attached button to another run")
        }
        let attached = try await AIAgentTurnRecord.$executingRunID.withValue(run) {
            try await tool.execute(arguments: arguments, session: session)
        }
        guard case .text = attached else {
            return XCTFail("Missing button")
        }
        let messages = session.messages + [AIAgentMessage(role: .assistant, content: [.text("完成")], turnID: id)]
        XCTAssertFalse(ChatMessageAssembler.assemble(messages, turnRecords: session.turnRecords).last!.offersWorkspace)
        session.closeTurnRecord(turnID: id, outcome: .answered, runID: run)
        let restored = try JSONDecoder().decode([Int: AIAgentTurnRecord].self, from: JSONEncoder().encode(session.turnRecords))
        XCTAssertEqual(ChatMessageAssembler.assemble(messages, turnRecords: restored).map(\.offersWorkspace), [false, true])
    }

    func testOpeningHostPageWaitsForReceiptAndKeepsInputBarExpanded() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host actions require an active application")
        }
        let agent = AIAgent(id: "workspace-navigation", profile: .init(autoPersist: false, registerBuiltInTools: false),
                            sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession()
        session.setChatPanel(.half)
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = "<main>workspace</main>"
        }
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow(), displayState: .expanded)
        let host = WorkspaceActionHost()
        ui.workspace.configure(host: host)
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        try await waitUntil {
            page.isPageReady
        }
        let web = try webView(page)
        _ = try await evaluate("window.hostApp.invoke('refused', {}).then(r => window.reason = r.error); null", on: web)
        var reason: String?
        for _ in 0..<100 {
            reason = try await evaluate("window.reason", on: web)
            if reason != nil {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(reason, "destination unavailable")
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertTrue(container.currentChild === page)
        ui.setDisplayState(.expanded, animated: false)
        let send = """
            window.hostApp.send('open', {
                parameters: {
                    navigate: true
                }
            });
            null
            """
        _ = try await evaluate(send, on: web)
        try await waitUntil {
            !session.workspace.isShown
        }
        XCTAssertEqual(host.calls, ["refused", "open"])
        XCTAssertEqual(host.lastParams?["parameters"]?["navigate"], .bool(true))
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertEqual(session.chatPanel, .collapsed)
    }

    func testNewDocumentDoesNotWaitForOldInvoke() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host actions require an active application")
        }
        let agent = AIAgent(id: "workspace-actions", profile: .init(autoPersist: false, registerBuiltInTools: false),
                            sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>first</main>"
        }
        let ui = AgentUI(agent: agent, session: session,
                         window: AgentUITestWindow())
        ui.viewController.decisionCardController = AppAgentDecisionCardController()
        let workspace = ui.workspace
        let host = WorkspaceActionHost()
        workspace.configure(host: host)
        ui.show()
        XCTAssertNil(ui.viewController.view.window, "Headless coverage must not depend on a real UIKit window")
        XCTAssertTrue(ui.state.isWindowVisible)
        XCTAssertTrue(ui.viewController.allowsUIUpdates)
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        page.host = host
        page.setWorkspaceActive(true)
        defer {
            host.pending?.resume(returning: .text("old-result"))
            host.pending = nil
            page.releaseResources()
            ui.hide()
            workspace.tearDown()
        }
        try page.render(session: session)
        try await waitUntil {
            page.isPageReady
        }
        _ = try await evaluate("window.hostApp.invoke('slow', {}); null", on: webView(page))
        try await waitUntil {
            host.pending != nil
        }
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>second</main>"
        }
        try page.render(session: session)
        try await waitUntil {
            page.isPageReady
        }
        let nextWebView = try webView(page)
        _ = try await evaluate(
            "window.result = ''; window.hostApp.invoke('fast', {}).then(r => window.result = r.result || r.error); null",
            on: nextWebView
        )
        try await waitUntil {
            host.calls.contains("fast")
        }
        // 等已排队的 JS 回调，不依赖旧文档的 12 秒超时。
        let result = try await evaluate("window.result", on: nextWebView)
        XCTAssertEqual(result, "new-result")
        host.pending?.resume(returning: .text("old-result"))
        host.pending = nil
        await Task.yield()
        let after = try await evaluate("window.result", on: nextWebView)
        XCTAssertEqual(after, "new-result")

        // 隐藏 UI 只禁止宿主动作，绑定文档仍可回写自己的 Session 数据。
        ui.hide()
        let callCount = host.calls.count
        _ = try await evaluate(
            "window.hiddenResult = ''; window.appAgent.workspace.setState('tab', 'hidden'); window.hostApp.invoke('fast', {}).then(r => window.hiddenResult = String(r.ok)); null",
            on: nextWebView
        )
        var hiddenResult: String?
        for _ in 0..<100 {
            hiddenResult = try await evaluate("window.hiddenResult", on: nextWebView)
            if hiddenResult == "false" {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(hiddenResult, "false")
        XCTAssertEqual(host.calls.count, callCount)
        try await waitUntil {
            session.workspace.h5.state["tab"] == "hidden"
        }
    }

    func testManagedHostOpenCanRetryAndRevealAfterDocumentReload() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host actions require an active application")
        }
        let agent = AIAgent(id: "managed-host-opening", profile: .init(autoPersist: false, registerBuiltInTools: false),
                            sessionStorage: InMemorySessionStorage())
        let session = await agent.createSession()
        session.setChatPanel(.half)
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = "<main>first</main>"
        }
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow(), displayState: .expanded)
        let host = WorkspaceActionHost()
        host.openingWorkspace = ui.workspace
        ui.workspace.configure(host: host)
        ui.show()
        defer {
            host.pendingOpen?.resume(returning: false)
            host.pendingOpen = nil
            ui.hide()
            ui.workspace.tearDown()
        }
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        try await waitUntil {
            page.isPageReady
        }
        let invoke = "window.hostApp.invoke('managed', {}).then(r => window.openError = r.error); null"
        _ = try await evaluate(invoke, on: webView(page))
        try await waitUntil {
            host.pendingOpen != nil
        }
        host.pendingOpen?.resume(returning: false)
        host.pendingOpen = nil
        var error: String?
        for _ in 0..<100 {
            error = try await evaluate("window.openError", on: webView(page))
            if error != nil {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(error, "destination unavailable")
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertEqual(session.chatPanel, .half)

        _ = try await evaluate(invoke, on: webView(page))
        try await waitUntil {
            host.pendingOpen != nil
        }
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>second</main>"
        }
        try page.render(session: session)
        try await waitUntil {
            page.isPageReady
        }
        XCTAssertTrue(session.workspace.isShown)
        host.pendingOpen?.resume(returning: true)
        host.pendingOpen = nil
        try await waitUntil {
            !session.workspace.isShown
        }
        XCTAssertEqual(session.chatPanel, .collapsed)
        XCTAssertEqual(ui.displayState, .expanded)
    }
}

@MainActor
private final class WorkspaceActionHost: AppAgentWorkspaceHost {
    var calls: [String] = []
    var lastParams: JSONValue?
    var pending: CheckedContinuation<Tool.Output, Never>?
    weak var openingWorkspace: AgentWorkspaceUI?
    var pendingOpen: CheckedContinuation<Bool, Never>?

    func workspaceIsEnabled() -> Bool {
        true
    }

    func workspaceCanPerformPageAction(_ name: String) -> Bool {
        true
    }

    func workspacePageActionHidesWorkspace(_ name: String) -> Bool {
        name == "refused" || name == "open" || name == "managed"
    }

    func workspacePageActionUsesHostOpening(_ name: String) -> Bool {
        name == "managed"
    }

    func workspacePerformPageAction(_ name: String, params: JSONValue, session: AISession) async -> Tool.Output {
        guard name == "managed", let openingWorkspace else {
            return await workspacePerformPageAction(name, params: params)
        }
        do {
            let opened = try await openingWorkspace.withHostPageOpening(for: session) { _ in
                await withCheckedContinuation { continuation in
                    pendingOpen = continuation
                }
            }
            return opened ? .text("opened") : .error("destination unavailable")
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func workspacePerformPageAction(_ name: String, params: JSONValue) async -> Tool.Output {
        lastParams = params
        calls.append(name)
        if name == "refused" {
            return .error("destination unavailable")
        }
        if name == "slow" {
            return await withCheckedContinuation { continuation in
                pending = continuation
            }
        }
        return .text("new-result")
    }
}
#endif
