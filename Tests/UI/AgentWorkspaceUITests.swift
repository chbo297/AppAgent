#if canImport(UIKit)
import XCTest
import UIKit
import WebKit
@testable import AppAgent

@MainActor
final class AgentWorkspaceUITests: XCTestCase {
    private func agent(toolCentral: ToolCentral = ToolCentral(), disabledTools: Set<String> = []) -> AIAgent {
        AIAgent(id: UUID().uuidString, profile: .init(autoPersist: false, disabledBuiltInTools: disabledTools),
                toolCentral: toolCentral, memoryStorage: InMemoryMemoryStorage(),
                sessionStorage: InMemorySessionStorage())
    }

    private func targets(_ tool: AppAgentWorkspaceTool) -> [String]? {
        guard case .string(_, let values, _)? = tool.parameters.properties["target"] else {
            return nil
        }
        return values
    }

    private func assertNoLazyControllers(_ workspace: AgentWorkspaceUI, file: StaticString = #filePath, line: UInt = #line) {
        let fields = Mirror(reflecting: workspace).children
        for name in ["container", "page"] {
            let field = fields.first { field in
                field.label == name
            }
            XCTAssertNotNil(field, file: file, line: line)
            if let field {
                XCTAssertTrue(Mirror(reflecting: field.value).children.isEmpty, file: file, line: line)
            }
        }
    }

    func testDefaultEnabledAndConfigurationNeverCreatesUI() async throws {
        let agent = agent()
        let session = await agent.createSession()
        let controller = AppAgentViewController()
        controller.agent = agent
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        defer {
            workspace.tearDown()
        }
        XCTAssertTrue(workspace.isEnabled)
        XCTAssertTrue(controller.workspace === workspace)
        XCTAssertTrue(workspace.slotNames.isEmpty)
        assertNoLazyControllers(workspace)
        XCTAssertFalse(controller.isViewLoaded)

        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        await workspace.installTools(for: agent)
        XCTAssertEqual(workspace.slotNames, ["canvas"])
        XCTAssertEqual(host.makeCount, 0)
        assertNoLazyControllers(workspace)
        XCTAssertFalse(controller.isViewLoaded)
        XCTAssertTrue(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self)).description.contains("canvas"))

        workspace.configure(host: nil)
        await workspace.installTools(for: agent)
        XCTAssertTrue(workspace.isEnabled)
        XCTAssertTrue(workspace.slotNames.isEmpty)
        XCTAssertFalse(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self)).description.contains("canvas"))
        assertNoLazyControllers(workspace)
    }

    func testDefaultToolWritesSessionWithoutUIOrHost() async throws {
        let agent = agent()
        let session = await agent.createSession()
        let other = await agent.createSession()
        let tool = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
        let write = try await tool.execute(arguments: [
            "op": .string("write"),
            "files": .object(["index.html": .string("<main>first</main>")])
        ], session: session)
        guard case .json(let overview) = write else {
            return XCTFail(write.stringValue)
        }
        XCTAssertEqual(overview["onScreen"], .bool(false))
        _ = try await tool.execute(arguments: [
            "op": .string("edit"), "path": .string("index.html"),
            "old": .string("first"), "new": .string("second")
        ], session: session)
        _ = try await tool.execute(arguments: [
            "op": .string("set_state"), "state": .object(["tab": .string("two")])
        ], session: session)
        _ = try await tool.execute(arguments: ["op": .string("show")], session: session)
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertEqual(session.workspace.h5.files["index.html"], "<main>second</main>")
        XCTAssertEqual(session.workspace.h5.state["tab"], "two")
        XCTAssertTrue(other.workspace.h5.files.isEmpty)

        let controller = AppAgentViewController()
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        defer {
            workspace.tearDown()
        }
        workspace.isEnabled = false
        _ = try await tool.execute(arguments: ["op": .string("hide")], session: session)
        _ = try await tool.execute(arguments: ["op": .string("clear")], session: session)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
        assertNoLazyControllers(workspace)
    }

    func testSDKAndHostAccessoriesHaveIndependentOwnersAndFrames() throws {
        let bar = AppAgentChatPanelNavigationBar(frame: CGRect(x: 0, y: 0, width: 390, height: 48))
        let host = AppAgentNavigationAccessory(isActive: true, accessibilityName: "Host page")
        bar.accessory = host
        bar.workspaceAccessory = AppAgentNavigationAccessory(isActive: false, accessibilityName: "Workspace")
        var hostTaps = 0
        var workspaceTaps = 0
        bar.onAccessoryTapped = {
            hostTaps += 1
        }
        bar.onWorkspaceTapped = {
            workspaceTaps += 1
        }
        bar.layoutIfNeeded()
        XCTAssertFalse(bar.accessoryButton.frame.intersects(bar.workspaceButton.frame))
        XCTAssertLessThan(bar.accessoryButton.frame.maxX, bar.workspaceButton.frame.minX)
        try invokeRegisteredAction(bar.workspaceButton)
        XCTAssertEqual(workspaceTaps, 1)
        XCTAssertEqual(hostTaps, 0)
        XCTAssertEqual(bar.accessory, host)
        bar.workspaceAccessory = nil
        XCTAssertFalse(bar.accessoryButton.isHidden)
        try invokeRegisteredAction(bar.accessoryButton)
        XCTAssertEqual(hostTaps, 1)
        XCTAssertEqual(workspaceTaps, 1)
    }

    /// 插槽铺满整页（不再在顶部安全区下留白），系统边缘作为安全区；改成横屏尺寸、带上左右安全区后
    /// 插槽重新收到安全区，且收到时 frame 已经是新尺寸。
    func testSlotFillsPageAndReceivesSystemSafeAreaAcrossRotation() throws {
        let workspace = AgentWorkspaceUI(chatViewController: AppAgentViewController())
        let host = WorkspaceExtensionSpy()
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        page.host = host
        workspace.configure(host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = page
        window.isHidden = false
        defer {
            page.releaseResources()
            workspace.tearDown()
            window.isHidden = true
        }
        let session = AISession(id: UUID().uuidString)
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.isShown = false
            data.slots["canvas"] = SessionWorkspace.Slot(isShown: true)
        }
        try page.render(session: session)
        window.layoutIfNeeded()
        let slot = try XCTUnwrap(page.slotView as? WorkspaceSlotSpy)
        XCTAssertEqual(slot.view.frame, page.view.bounds)
        let portrait = try XCTUnwrap(slot.safeAreas.last)
        XCTAssertEqual(portrait.bottom, window.safeAreaInsets.bottom, accuracy: 0.5)
        XCTAssertEqual(portrait.top, window.safeAreaInsets.top, accuracy: 0.5)

        // 横屏：窗口变宽，并带上左右安全区（模拟刘海在侧边）。
        window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        page.additionalSafeAreaInsets.left = 47
        page.additionalSafeAreaInsets.right = 47
        window.layoutIfNeeded()
        let landscape = try XCTUnwrap(slot.safeAreas.last)
        XCTAssertEqual(slot.view.frame.size, CGSize(width: 844, height: 390))
        XCTAssertEqual(slot.frameAtSafeArea.size, CGSize(width: 844, height: 390))
        XCTAssertGreaterThanOrEqual(landscape.left, 47)
        XCTAssertGreaterThanOrEqual(landscape.right, 47)
        XCTAssertEqual(landscape.bottom, window.safeAreaInsets.bottom, accuracy: 0.5)
    }

    /// H5 页面拿到的 env(safe-area-inset-bottom) 只包含系统边缘，layout 事件带同样的 insets；旋转后两者跟着变。
    func testH5SystemSafeAreaFollowsRotation() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Workspace H5 layout requires an active UIKit application")
        }
        let workspace = AgentWorkspaceUI(chatViewController: AppAgentViewController())
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = page
        window.isHidden = false
        defer {
            page.releaseResources()
            workspace.tearDown()
            window.isHidden = true
        }
        let session = AISession(id: UUID().uuidString)
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = """
            <meta name="viewport" content="width=device-width,initial-scale=1">
            <div id="bar" style="position:fixed;left:0;right:0;bottom:0;padding-bottom:env(safe-area-inset-bottom);\
            padding-left:env(safe-area-inset-left)"></div>
            <script>
            window.addEventListener("appagent:layout", e => {
                window.lastInsets = e.detail.insets;
            });
            </script>
            """
        }
        try page.render(session: session)
        page.setWorkspaceActive(true)
        let web = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).compactMap { view in
            view as? WKWebView
        }.first)
        let script = """
        (() => {
            const s = getComputedStyle(document.getElementById("bar"));
            const i = window.lastInsets;
            return [parseFloat(s.paddingBottom), parseFloat(s.paddingLeft), i ? i.bottom : -1, i ? i.left : -1].join(",");
        })()
        """
        func measure(expectedBottom: CGFloat, expectedLeft: CGFloat) async throws -> [Double] {
            var values: [Double] = []
            for _ in 0..<150 {
                try await Task.sleep(nanoseconds: 20_000_000)
                window.layoutIfNeeded()
                if page.isPageReady, let text = try? await web.evaluateJavaScript(script) as? String {
                    values = text.split(separator: ",").compactMap { part in
                        Double(part)
                    }
                    if values.count == 4, abs(values[0] - expectedBottom) < 0.5, abs(values[2] - expectedBottom) < 0.5,
                       abs(values[1] - expectedLeft) < 0.5, abs(values[3] - expectedLeft) < 0.5 {
                        return values
                    }
                }
            }
            return values
        }
        let portraitBottom = window.safeAreaInsets.bottom
        let portrait = try await measure(expectedBottom: portraitBottom, expectedLeft: 0)
        XCTAssertEqual(portrait, [portraitBottom, 0, portraitBottom, 0].map(Double.init))

        let viewport = try await web.evaluateJavaScript("window.innerHeight")
        XCTAssertEqual(viewport as? CGFloat, web.bounds.height)
        for collapsed in [false, true] {
            let width: CGFloat = collapsed ? 48 : 300
            page.updateOverlayLayout(AppAgentUIState(
                reason: .layout, animation: .immediate, isWindowVisible: true, isInputBarCollapsed: collapsed,
                isWorkspaceExpanded: true, keyboardHeight: 0,
                areas: [.init(kind: .inputBar, frame: CGRect(x: 8, y: 700, width: width, height: 48), opacity: 1)]
            ))
            let values = try await web.evaluateJavaScript("""
                (() => {
                    const l = appAgent.workspace.layout;
                    return [l.version, l.inputMode, l.overlays[0].kind, l.overlays[0].rect.width, l.insets.bottom].join(",");
                })()
                """)
            let mode = collapsed ? "ball" : "expanded"
            let kind = collapsed ? "ball" : "inputBar"
            XCTAssertEqual(values as? String, "3,\(mode),\(kind),\(Int(width)),\(Int(portraitBottom))")
        }

        window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        page.additionalSafeAreaInsets.left = 47
        window.layoutIfNeeded()
        let landscapeBottom = window.safeAreaInsets.bottom
        let landscapeLeft = window.safeAreaInsets.left + 47
        let landscape = try await measure(expectedBottom: landscapeBottom, expectedLeft: landscapeLeft)
        XCTAssertEqual(landscape, [landscapeBottom, landscapeLeft, landscapeBottom, landscapeLeft].map(Double.init))
    }

    func testHostlessH5IgnoresStoredSlotsAndExtensionDisable() throws {
        let controller = AppAgentViewController()
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        defer {
            page.releaseResources()
            workspace.tearDown()
        }
        let session = AISession(id: UUID().uuidString)
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>pure H5</main>"
            data.slots["canvas"] = SessionWorkspace.Slot(isShown: true)
        }
        try page.render(session: session)
        XCTAssertNil(page.slotView)
        XCTAssertNil(page.slotName)
        XCTAssertTrue(page.view.subviews.flatMap(\.subviews).contains { view in
            view is WKWebView
        })
        let host = WorkspaceExtensionSpy()
        host.enabled = false
        workspace.configure(host: host)
        page.host = host
        try page.render(session: session)
        XCTAssertTrue(workspace.isEnabled)
        XCTAssertNil(page.slotView)
        XCTAssertEqual(host.makeCount, 0)
    }

    func testSlotsAreLazyReusedAndUnboundAtActiveBoundaries() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Slot UI lifecycle requires an active UIKit application")
        }
        let agent = agent()
        let first = await agent.createSession()
        let second = await agent.createSession()
        for session in [first, second] {
            try session.updateWorkspace { data in
                data.isShown = true
                data.h5.isShown = false
                data.slots["canvas"] = SessionWorkspace.Slot(isShown: true)
            }
        }
        let ui = AgentUI(agent: agent, session: first,
                         window: AgentUITestWindow())
        ui.viewController.decisionPresenter = AppAgentDecisionPresenter()
        let controller = ui.viewController
        let workspace = ui.workspace
        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        defer {
            ui.hide()
            workspace.tearDown()
        }
        XCTAssertEqual(host.makeCount, 0)
        ui.show()
        XCTAssertNil(controller.view.window, "Headless coverage must not depend on a real UIKit window")
        XCTAssertTrue(ui.state.isWindowVisible)
        XCTAssertTrue(controller.allowsUIUpdates)
        let slot = try XCTUnwrap(workspace.slotView(named: "canvas", forSession: first.id) as? WorkspaceSlotSpy)
        let container = try XCTUnwrap(controller.children.first { child in
            child is AppAgentWorkspaceContainerVC
        } as? AppAgentWorkspaceContainerVC)
        let page = try XCTUnwrap(container.currentChild)
        XCTAssertEqual(host.makeCount, 1)
        XCTAssertTrue(slot.session === first)
        XCTAssertEqual(slot.bindCount, 1)
        try first.updateH5State(["tab": "unchanged-slot"])
        workspace.chatViewController(controller, didSwitchSessionTo: first.id)
        XCTAssertEqual(slot.bindCount, 1)
        try first.updateSlotContent(["items": "first-data"], slot: "canvas")
        workspace.chatViewController(controller, didSwitchSessionTo: first.id)
        XCTAssertEqual(slot.lastContent, ["items": "first-data"])
        XCTAssertTrue(container.view.superview === controller.sessionContainer)
        XCTAssertNotNil(workspace.liveReport(session: first))
        XCTAssertNil(workspace.liveReport(session: AISession(id: first.id)))

        ui.hide()
        XCTAssertNil(slot.session)
        XCTAssertNil(workspace.slotView(named: "canvas", forSession: first.id))
        XCTAssertNil(workspace.liveReport(session: first))
        XCTAssertEqual(slot.unbindCount, 1)
        try second.updateSlotContent(["items": "latest-hidden-data"], slot: "canvas")
        try ui.setSession(second)
        ui.show()
        XCTAssertTrue(slot.session === second)
        XCTAssertEqual(slot.lastContent, ["items": "latest-hidden-data"])
        XCTAssertTrue(container.currentChild === page)
        XCTAssertEqual(host.makeCount, 1)

        AgentWorkspaceUI.active = nil
        XCTAssertNil(slot.session)
        XCTAssertEqual(slot.unbindCount, 2)
        XCTAssertFalse(workspace.canAffectHostUI(sessionId: second.id))
        AgentWorkspaceUI.active = workspace
        XCTAssertTrue(slot.session === second)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertNil(slot.session)
        XCTAssertFalse(workspace.canAffectHostUI(sessionId: second.id))
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(slot.session === second)
        workspace.isEnabled = false
        XCTAssertNil(slot.session)
        XCTAssertEqual(slot.disposeCount, 1)
        XCTAssertTrue(first.workspace.isShown)
        XCTAssertTrue(second.workspace.isShown)
    }

    func testForegroundH5NeedsNoHostAndWorkspaceToggleLeavesHostAccessoryAlone() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Foreground workspace requires an active UIKit application")
        }
        let agent = agent()
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = "<main>H5 without a host</main>"
        }
        let ui = AgentUI(agent: agent, session: session,
                         window: AgentUITestWindow())
        ui.viewController.decisionPresenter = AppAgentDecisionPresenter()
        let controller = ui.viewController
        let workspace = ui.workspace
        defer {
            ui.hide()
            workspace.tearDown()
        }
        let hostAccessory = AppAgentNavigationAccessory(isActive: true, accessibilityName: "Host")
        controller.navigationAccessory = hostAccessory
        var hostTaps = 0
        controller.onNavigationAccessoryTapped = {
            hostTaps += 1
        }
        ui.show()
        XCTAssertNil(controller.view.window, "Headless coverage must not depend on a real UIKit window")
        XCTAssertTrue(ui.state.isWindowVisible)
        XCTAssertTrue(controller.allowsUIUpdates)
        XCTAssertNotNil(workspace.liveReport(session: session))
        XCTAssertNotNil(controller.workspaceAccessory)
        try invokeRegisteredAction(controller.chatPanelView.navigationBar.workspaceButton)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertEqual(controller.navigationAccessory, hostAccessory)
        XCTAssertEqual(hostTaps, 0)
        XCTAssertNil(workspace.liveReport(session: session))
        try invokeRegisteredAction(controller.chatPanelView.navigationBar.accessoryButton)
        XCTAssertEqual(hostTaps, 1)
    }

    func testCollapsingToBallKeepsWorkspaceUntilItsCollapseButton() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Foreground workspace requires an active UIKit application")
        }
        let agent = agent()
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = "<main>stays while collapsed</main>"
        }
        let ui = AgentUI(agent: agent, session: session,
                         window: AgentUITestWindow())
        ui.viewController.decisionPresenter = AppAgentDecisionPresenter()
        let controller = ui.viewController
        let workspace = ui.workspace
        defer {
            ui.hide()
            workspace.tearDown()
        }
        ui.show()
        let container = try XCTUnwrap(controller.children.first { child in
            child is AppAgentWorkspaceContainerVC
        } as? AppAgentWorkspaceContainerVC)
        let page = try XCTUnwrap(container.currentChild)
        XCTAssertEqual(session.uiBinding, SessionUIBinding(isUIVisible: true, isChatPanelExpanded: true,
                                                           isWorkspaceExpanded: true, isApplicationActive: true))
        XCTAssertTrue(ui.state.isWorkspaceExpanded)

        ui.setShowMode(.collapsed, animated: false)
        XCTAssertTrue(ui.state.isInputBarCollapsed)
        XCTAssertTrue(ui.state.isWorkspaceExpanded)
        XCTAssertEqual(controller.chatPanelContainer.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(controller.sessionContainer.alpha, 1, accuracy: 0.001)
        XCTAssertTrue(container.currentChild === page, "Collapsing to the ball must not hide the workspace")
        XCTAssertFalse(container.view.isHidden)
        XCTAssertNotNil(workspace.liveReport(session: session))
        XCTAssertTrue(workspace.canAffectHostUI(session: session))
        let ballBinding = try XCTUnwrap(session.uiBinding)
        XCTAssertFalse(ballBinding.isChatPanelExpanded)
        XCTAssertTrue(ballBinding.isWorkspaceVisible)
        XCTAssertTrue(ballBinding.isForeground, "Workspace alone keeps the session in the foreground")

        // 界面暂时隐藏：会话仍绑定着，各自的展开状态原样保留，只是不在前台。
        ui.hide()
        let hiddenBinding = try XCTUnwrap(session.uiBinding)
        XCTAssertFalse(hiddenBinding.isUIVisible)
        XCTAssertTrue(hiddenBinding.isWorkspaceExpanded)
        XCTAssertFalse(hiddenBinding.isForeground)
        XCTAssertFalse(workspace.canAffectHostUI(session: session))
        ui.show()
        XCTAssertTrue(container.currentChild === page)

        page.onCollapse?()
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertNil(container.currentChild)
        XCTAssertFalse(ui.state.isWorkspaceExpanded)
        XCTAssertEqual(session.uiBinding?.isWorkspaceExpanded, false)
        XCTAssertEqual(session.uiBinding?.isForeground, false)
        XCTAssertFalse(workspace.canAffectHostUI(session: session), "Ball with no workspace shows no session content")

        // 切到别的会话：旧会话解除绑定，新会话带着同一套界面状态绑定上来。
        let other = await agent.createSession()
        try ui.setSession(other)
        XCTAssertNil(session.uiBinding)
        XCTAssertEqual(other.uiBinding?.isUIVisible, true)
        XCTAssertEqual(other.uiBinding?.isChatPanelExpanded, false)
    }

    func testConfigurationUpdatesExistingAndFutureToolsWithoutCrossAgentSlots() async throws {
        let agent = agent(toolCentral: .default)
        let unrelated = self.agent(toolCentral: .default)
        let existing = await agent.createSession()
        let unrelatedSession = await unrelated.createSession()
        let guide = "HOST NOTES: this agent's canvas actions only."
        agent.workspaceToolOverride = AppAgentWorkspaceTool(hostGuide: guide)
        let controller = AppAgentViewController()
        controller.agent = agent
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        defer {
            workspace.tearDown()
        }
        await workspace.installTools(for: agent)
        let rawRegistry = await ToolCentral.default.resolveTools()
        XCTAssertEqual(targets(try XCTUnwrap(rawRegistry["workspace"] as? AppAgentWorkspaceTool)), ["h5", "workspace", "chatPanel"])
        let unrelatedFuture = await unrelated.createSession()
        let future = await agent.createSession()
        for session in [existing, future] {
            XCTAssertEqual(targets(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), ["h5", "canvas", "workspace", "chatPanel"])
            XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide,
                           AppAgentWorkspaceTool(hostGuide: guide).usageGuide)
            let offered = await LLMExecutor(session: session).availableTools(session: session)
            XCTAssertEqual(targets(try XCTUnwrap(offered.first { tool in
                tool.name == "workspace"
            } as? AppAgentWorkspaceTool)), ["h5", "canvas", "workspace", "chatPanel"])
            let output = try await XCTUnwrap(session.tool(AppAgentWorkspaceTool.self)).execute(arguments: [
                "op": .string("show"), "target": .string("canvas")
            ], session: session)
            guard case .json = output else {
                return XCTFail(output.stringValue)
            }
            XCTAssertTrue(session.workspace.slots["canvas"]?.isShown == true)
        }
        for session in [unrelatedSession, unrelatedFuture] {
            await session.reinstallTools(replacing: ["workspace"])
            let tool = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
            XCTAssertEqual(targets(tool), ["h5", "workspace", "chatPanel"])
            XCTAssertEqual(tool.usageGuide, AppAgentWorkspaceTool().usageGuide)
            let offered = await LLMExecutor(session: session).availableTools(session: session)
            XCTAssertEqual(targets(try XCTUnwrap(offered.first { tool in
                tool.name == "workspace"
            } as? AppAgentWorkspaceTool)), ["h5", "workspace", "chatPanel"])
            let rejected = try await tool.execute(arguments: [
                "op": .string("show"), "target": .string("canvas")
            ], session: session)
            guard case .error = rejected else {
                return XCTFail("Shared registry must not leak another agent's slot schema or execution")
            }
        }
        // 第二个 UI 的默认配置和后续内置工具重注册不得擦掉第一个 agent 的覆盖。
        let otherController = AppAgentViewController()
        otherController.agent = unrelated
        let otherWorkspace = AgentWorkspaceUI(chatViewController: otherController)
        let otherHost = WorkspaceExtensionSpy()
        otherHost.slots = [AppAgentWorkspaceSlot(name: "gallery", summary: "Other agent's gallery")]
        otherWorkspace.configure(host: otherHost)
        defer {
            otherWorkspace.tearDown()
        }
        await otherWorkspace.installTools(for: unrelated)
        XCTAssertEqual(targets(try XCTUnwrap(unrelatedSession.tool(AppAgentWorkspaceTool.self))), ["h5", "gallery", "workspace", "chatPanel"])
        await unrelated.registerBuiltInTools()
        await existing.reinstallTools(replacing: ["workspace"])
        XCTAssertEqual(targets(try XCTUnwrap(existing.tool(AppAgentWorkspaceTool.self))), ["h5", "canvas", "workspace", "chatPanel"])
        try await agent.sessionManager.saveSession(future)
        try await agent.deleteSession(future.id)
        let restored = try await agent.sessionManager.restoreArchivedSession(future.id)
        XCTAssertEqual(targets(try XCTUnwrap(restored.tool(AppAgentWorkspaceTool.self))), ["h5", "canvas", "workspace", "chatPanel"])
        workspace.configure(host: nil)
        await workspace.installTools(for: agent)
        XCTAssertEqual(targets(try XCTUnwrap(existing.tool(AppAgentWorkspaceTool.self))), ["h5", "workspace", "chatPanel"])
        XCTAssertEqual(host.makeCount, 0)
    }

    func testRegisteredWorkspaceMetadataSurvivesInstallationReinstallAndRequestMergeWithoutUI() async throws {
        let agent = agent()
        await agent.ensureReady()
        let registered = AppAgentWorkspaceTool(
            slots: [AppAgentWorkspaceSlot(name: "canvas", summary: "Use the host canvas tool")],
            hostGuide: "HOST NOTES: invoke only the registered page actions; never use sample items as real choices."
        )
        await agent.toolCentral.register(registered)
        let session = await agent.createSession()
        let future = await agent.createSession()
        for session in [session, future] {
            for replacing: Set<String> in [[], ["workspace"]] {
                let installed = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
                XCTAssertEqual(targets(installed), ["h5", "canvas", "workspace", "chatPanel"])
                XCTAssertEqual(installed.usageGuide, registered.usageGuide)
                await session.reinstallTools(replacing: replacing)
                let reinstalled = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
                XCTAssertEqual(targets(reinstalled), ["h5", "canvas", "workspace", "chatPanel"])
                XCTAssertEqual(reinstalled.usageGuide, registered.usageGuide)
                let offered = await LLMExecutor(session: session).availableTools(session: session)
                let requestTool = try XCTUnwrap(offered.first { tool in
                    tool.name == "workspace"
                } as? AppAgentWorkspaceTool)
                XCTAssertEqual(targets(requestTool), ["h5", "canvas", "workspace", "chatPanel"])
                XCTAssertEqual(requestTool.usageGuide, registered.usageGuide)
            }
        }
        XCTAssertNil(agent.workspaceToolOverride)
    }

    func testSlotsOnlyOverridePreservesOriginalGuideWithoutBypassingPolicies() throws {
        let agent = agent()
        let original = AppAgentWorkspaceTool(
            slots: [AppAgentWorkspaceSlot(name: "canvas", summary: "Original canvas")],
            hostGuide: "HOST NOTES: only registered page actions are available."
        )
        agent.workspaceToolOverride = AppAgentWorkspaceTool(
            slots: [AppAgentWorkspaceSlot(name: "gallery", summary: "Updated gallery")]
        )
        let configured = AppAgentWorkspaceTool.configuredTools(["workspace": original], for: agent, policies: [])
        let tool = try XCTUnwrap(configured["workspace"] as? AppAgentWorkspaceTool)
        XCTAssertEqual(targets(tool), ["h5", "gallery", "workspace", "chatPanel"])
        XCTAssertEqual(tool.usageGuide, original.usageGuide)
        XCTAssertEqual(tool.safetyLevel(for: ["op": .string("read")]), .safe)
        XCTAssertEqual(tool.safetyLevel(for: [:]), .moderate)
        for policy in [ToolCentral.ToolPolicy(excludedNames: ["workspace"]),
                       ToolCentral.ToolPolicy(excludedGroups: ["app-workspace"])] {
            XCTAssertNil(AppAgentWorkspaceTool.configuredTools(
                ["workspace": original], for: agent, policies: [policy]
            )["workspace"])
        }
        XCTAssertNil(AppAgentWorkspaceTool.configuredTools([:], for: agent, policies: [])["workspace"])
    }

    func testUIConfigurationPreservesRegisteredGuideAcrossRefreshAndDefaultToolReregistration() async throws {
        let agent = agent()
        await agent.ensureReady()
        let registered = AppAgentWorkspaceTool(
            slots: [AppAgentWorkspaceSlot(name: "canvas", summary: "Registered canvas")],
            hostGuide: "HOST NOTES: invoke uses the registered route arguments; never navigate to sample items."
        )
        await agent.toolCentral.register(registered)
        let session = await agent.createSession()
        let controller = AppAgentViewController()
        controller.agent = agent
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        defer {
            workspace.tearDown()
        }
        // AgentUI.start installs before configure(host:); this must not erase registered metadata.
        await workspace.installTools(for: agent)
        XCTAssertNil(agent.workspaceToolOverride)
        XCTAssertEqual(targets(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), ["h5", "canvas", "workspace", "chatPanel"])
        XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)

        // UI configuration must recover the original session guide even if the registry is now default H5.
        await agent.registerBuiltInTools()
        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        await workspace.installTools(for: agent)
        XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)
        let registryAfterConfiguration = await agent.toolCentral.resolveTools()
        XCTAssertEqual((registryAfterConfiguration["workspace"] as? AppAgentWorkspaceTool)?.usageGuide,
                       AppAgentWorkspaceTool().usageGuide)

        // The full override must survive the shared default tool being registered again.
        await agent.registerBuiltInTools()
        host.slots = [AppAgentWorkspaceSlot(name: "gallery", summary: "Refreshed gallery")]
        workspace.configure(host: host)
        await workspace.installTools(for: agent)
        let future = await agent.createSession()
        for session in [session, future] {
            await session.reinstallTools(replacing: ["workspace"])
            XCTAssertEqual(targets(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), ["h5", "gallery", "workspace", "chatPanel"])
            XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)
            let offered = await LLMExecutor(session: session).availableTools(session: session)
            XCTAssertEqual(offered.first { tool in
                tool.name == "workspace"
            }?.usageGuide, registered.usageGuide)
        }
        try await agent.sessionManager.saveSession(future)
        try await agent.deleteSession(future.id)
        let restored = try await agent.sessionManager.restoreArchivedSession(future.id)
        XCTAssertEqual(targets(try XCTUnwrap(restored.tool(AppAgentWorkspaceTool.self))), ["h5", "gallery", "workspace", "chatPanel"])
        XCTAssertEqual(restored.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)
        workspace.configure(host: nil)
        await workspace.installTools(for: agent)
        XCTAssertEqual(targets(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), ["h5", "workspace", "chatPanel"])
        XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)
        XCTAssertFalse(workspace.canAffectHostUI(sessionId: session.id))
        XCTAssertEqual(host.makeCount, 0)
        assertNoLazyControllers(workspace)
        let rawRegistry = await agent.toolCentral.resolveTools()
        let defaultTool = try XCTUnwrap(rawRegistry["workspace"] as? AppAgentWorkspaceTool)
        XCTAssertEqual(targets(defaultTool), ["h5", "workspace", "chatPanel"])
        XCTAssertEqual(defaultTool.usageGuide, AppAgentWorkspaceTool().usageGuide)
    }

    func testWorkspaceOverrideHonorsGroupPoliciesAndDisabledTools() async throws {
        let agent = agent()
        let session = await agent.createSession()
        let controller = AppAgentViewController()
        controller.agent = agent
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        defer {
            workspace.tearDown()
        }
        await workspace.installTools(for: agent)
        session.toolPolicy = ToolCentral.ToolPolicy(excludedGroups: ["app-workspace"])
        await session.reinstallTools(replacing: ["workspace"])
        XCTAssertNil(session.tool(AppAgentWorkspaceTool.self))
        let offered = await LLMExecutor(session: session).availableTools(session: session)
        XCTAssertFalse(offered.contains { tool in
            tool.name == "workspace"
        })
        let disabled = self.agent(toolCentral: .default, disabledTools: ["workspace"])
        await disabled.ensureReady()
        let disabledSession = await disabled.createSession()
        await disabledSession.reinstallTools(replacing: ["workspace"])
        XCTAssertNil(disabledSession.tool(AppAgentWorkspaceTool.self))
    }

    func testSlotDescriptorsRejectReservedInvalidAndDuplicateNamesWithoutViews() {
        let controller = AppAgentViewController()
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        let host = WorkspaceExtensionSpy()
        host.slots = [
            AppAgentWorkspaceSlot(name: "h5", summary: "Reserved H5 layer"),
            AppAgentWorkspaceSlot(name: "../bad", summary: "Invalid slot"),
            AppAgentWorkspaceSlot(name: "canvas", summary: "Valid slot"),
            AppAgentWorkspaceSlot(name: "canvas", summary: "Duplicate")
        ]
        defer {
            workspace.tearDown()
        }
        workspace.configure(host: host)
        XCTAssertEqual(workspace.slotNames, ["canvas"])
        XCTAssertEqual(targets(AppAgentWorkspaceTool(slots: host.slots)), ["h5", "canvas", "workspace", "chatPanel"])
        XCTAssertEqual(host.makeCount, 0)
        assertNoLazyControllers(workspace)
    }

    func testHiddenSlotCacheDisposesOnceOnReconfigurationMemoryWarningAndRelease() async throws {
        let controller = AppAgentViewController()
        var workspace: AgentWorkspaceUI? = AgentWorkspaceUI(chatViewController: controller)
        let first = WorkspaceExtensionSpy()
        let second = WorkspaceExtensionSpy()
        workspace?.configure(host: first)
        let firstSlot = try XCTUnwrap(workspace?.sharedSlotView(named: "canvas") as? WorkspaceSlotSpy)
        workspace?.configure(host: second)
        XCTAssertEqual(firstSlot.disposeCount, 1)
        let secondSlot = try XCTUnwrap(workspace?.sharedSlotView(named: "canvas") as? WorkspaceSlotSpy)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertEqual(secondSlot.disposeCount, 1)
        let finalSlot = try XCTUnwrap(workspace?.sharedSlotView(named: "canvas") as? WorkspaceSlotSpy)
        weak var released = workspace
        workspace = nil
        for _ in 0..<100 {
            if released == nil && finalSlot.disposeCount == 1 {
                break
            }
            await Task.yield()
        }
        XCTAssertNil(released, "Weak active/controller bridges must not retain workspace UI")
        XCTAssertEqual(finalSlot.disposeCount, 1, "Release cleans cached resources without explicit tearDown")
        XCTAssertEqual(firstSlot.disposeCount, 1)
        XCTAssertEqual(secondSlot.disposeCount, 1)
    }
}

@MainActor
private final class WorkspaceExtensionSpy: AppAgentWorkspaceHost {
    var enabled = true
    var makeCount = 0
    var slots = [AppAgentWorkspaceSlot(name: "canvas", summary: "A native canvas")]
    var workspaceSlots: [AppAgentWorkspaceSlot] {
        slots
    }

    func workspaceIsEnabled() -> Bool {
        enabled
    }

    func makeWorkspaceSlotView(named name: String) throws -> any AppAgentWorkspaceSlotView {
        makeCount += 1
        return WorkspaceSlotSpy()
    }
}

@MainActor
private final class WorkspaceSlotSpy: AppAgentWorkspaceSlotView {
    let view = UIView()
    private(set) var session: AISession?
    private(set) var bindCount = 0
    private(set) var lastContent: [String: String] = [:]
    private(set) var unbindCount = 0
    private(set) var disposeCount = 0
    private(set) var safeAreas: [UIEdgeInsets] = []
    private(set) var frameAtSafeArea: CGRect = .zero

    func safeAreaDidChange(_ insets: UIEdgeInsets) {
        safeAreas.append(insets)
        frameAtSafeArea = view.frame
    }

    func bind(session: AISession, content: [String: String], state: [String: String]) throws {
        bindCount += 1
        self.session = session
        lastContent = content
    }

    func unbind() {
        unbindCount += 1
        session = nil
    }

    func dispose() {
        disposeCount += 1
    }
}
#endif
