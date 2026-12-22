#if canImport(UIKit)
import XCTest
import UIKit
import WebKit
import BODragScroll
@testable import AppAgent

@MainActor
final class AgentWorkspaceUITests: XCTestCase {
    private func agent(toolCentral: ToolCentral = ToolCentral(), disabledTools: Set<String> = []) -> AIAgent {
        AIAgent(id: UUID().uuidString, profile: .init(autoPersist: false, disabledBuiltInTools: disabledTools),
                toolCentral: toolCentral, memoryStorage: InMemoryMemoryStorage(),
                sessionStorage: InMemorySessionStorage())
    }

    private func registeredSlots(_ tool: AppAgentWorkspaceTool) -> [String] {
        tool.slots.map(\.name)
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

    func testVerificationMatchesCSSAndNativeSafeArea() async throws {
        let html = """
            <div id="tool" style="position:fixed;top:calc(env(safe-area-inset-top) + 42px)">Tool</div>
            <div id="bar" style="height:env(safe-area-inset-bottom)"></div>
            """
        let workspace = SessionWorkspace(h5: .init(files: ["index.html": html]))
        let layout: [String: Any] = ["width":430, "height":932, "epoch":1, "active":true, "hasSlot":false,
                                     "insets":["top":59, "bottom":34]]
        let result = try await AppAgentWorkspaceVerifier.run(workspace: workspace, layout: layout, steps: [
            .object(["action":.string("assert"),"target":.string("#tool"),"property":.string("top"),"equals":.number(101)]),
            .object(["action":.string("assert"),"target":.string("#bar"),"property":.string("height"),"equals":.number(34)])
        ])
        XCTAssertEqual(result["passed"], .bool(true), "\(result)")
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

    func testUnchangedWorkspaceConfigurationSkipsSessionToolResolution() async throws {
        let agent = agent()
        let session = await agent.createSession()
        let controller = AppAgentViewController()
        controller.agent = agent
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        let host = WorkspaceExtensionSpy()
        defer {
            workspace.tearDown()
        }
        workspace.configure(host: host)
        await workspace.installTools(for: agent)
        let tool = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
        await agent.toolCentral.registerFactory(name: "probe", description: "Resolution probe", parameters: tool.parameters) {
            XCTFail("Unchanged configuration resolved session tools again")
            return tool
        }
        workspace.configure(host: host)
        await workspace.installTools(for: agent)
        XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.slots, host.slots)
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
        _ = try await tool.execute(arguments: ["op": .string("show_layer")], session: session)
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
        _ = try await tool.execute(arguments: ["op": .string("hide_layer")], session: session)
        _ = try await tool.execute(arguments: ["op": .string("clear_h5")], session: session)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
        assertNoLazyControllers(workspace)
    }

    func testExpandedPageToggleFillsFrameWithEqualInsets() throws {
        for style in [AppAgentPageToggleButton.Style.bar, .floating] {
            let button = AppAgentPageToggleButton(style: style)
            button.layoutIfNeeded()
            let frame = try XCTUnwrap(button.subviews.last)
            let pane = try XCTUnwrap(frame.subviews.first)
            let collapsed = pane.frame
            button.setExpanded(true, animated: false)
            XCTAssertGreaterThan(pane.frame.height, collapsed.height)
            let inset = collapsed.minX
            XCTAssertGreaterThan(inset, frame.layer.borderWidth)
            XCTAssertEqual(pane.frame, frame.bounds.insetBy(dx: inset, dy: inset))
            button.setExpanded(false, animated: false)
            XCTAssertEqual(pane.frame, collapsed)
        }
    }

    func testSDKAndHostAccessoriesHaveIndependentOwnersAndFrames() throws {
        let bar = AppAgentChatPanelNavigationBar(frame: CGRect(x: 0, y: 0, width: 390, height: 48))
        let host = AppAgentNavigationAccessory(isActive: true, accessibilityName: "Host page")
        bar.accessory = host
        bar.addSubview(bar.workspaceButton)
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
        let reservedFrame = bar.workspaceToggleFrame
        let hostAccessoryFrame = bar.accessoryButton.frame
        let titleLabel = try XCTUnwrap(bar.subviews.compactMap {
            $0 as? UILabel
        }.first)
        let titleFrame = titleLabel.frame
        try invokeRegisteredAction(bar.workspaceButton)
        XCTAssertEqual(workspaceTaps, 1)
        XCTAssertEqual(hostTaps, 0)
        XCTAssertEqual(bar.accessory, host)
        bar.workspaceButton.removeFromSuperview()
        bar.setNeedsLayout()
        bar.layoutIfNeeded()
        XCTAssertEqual(bar.workspaceToggleFrame, reservedFrame)
        XCTAssertEqual(bar.accessoryButton.frame, hostAccessoryFrame)
        XCTAssertEqual(titleLabel.frame, titleFrame)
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
        XCTAssertEqual(portrait.bottom, page.view.safeAreaInsets.bottom, accuracy: 0.5)
        XCTAssertEqual(portrait.top, page.view.safeAreaInsets.top, accuracy: 0.5)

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

        // WebKit applies viewport-fit after the document loads. Wait for its first full-height layout.
        var viewportHeight: CGFloat?
        for _ in 0..<150 {
            viewportHeight = try await web.evaluateJavaScript("window.innerHeight") as? CGFloat
            if viewportHeight == web.bounds.height {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(viewportHeight, web.bounds.height)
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
            XCTAssertEqual(values as? String, "6,\(mode),\(kind),\(Int(width)),\(Int(portraitBottom))")
        }

        window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        page.additionalSafeAreaInsets.left = 47
        window.layoutIfNeeded()
        let landscapeBottom = window.safeAreaInsets.bottom
        let landscapeLeft = window.safeAreaInsets.left + 47
        let landscape = try await measure(expectedBottom: landscapeBottom, expectedLeft: landscapeLeft)
        XCTAssertEqual(landscape, [landscapeBottom, landscapeLeft, landscapeBottom, landscapeLeft].map(Double.init))
    }

    func testWorkspaceScreenshotReportsCancellationBeforeInterpretingMissingImage() async {
        let previous = ScreenshotTool.workspaceCapturer
        defer {
            ScreenshotTool.workspaceCapturer = previous
        }
        ScreenshotTool.workspaceCapturer = { _, _, _, _ in
            await Task.yield()
            withUnsafeCurrentTask { $0?.cancel() }
            return nil
        }

        let capture = Task {
            await ScreenshotTool.captureComposite(
                .workspace, session: AISession(id: "cancelled-capture"), maxPixelWidth: 320,
                context: .init()
            )
        }

        guard case .error(let message) = await capture.value else {
            return XCTFail("Expected a cancelled screenshot error")
        }
        XCTAssertEqual(message, "Screenshot cancelled.")
    }

    func testWorkspaceScreenshotResolvesSourceAfterHostGate() async throws {
        let gate = WorkspaceScreenshotGate()
        let tools = ToolCentral()
        let tool = ScreenshotTool()
        await tools.register(tool)
        let agent = makeIsolatedAgent(
            profile: AIAgentProfile(autoPersist: false, toolExecutionGate: gate, registerBuiltInTools: false),
            toolCentral: tools
        )
        let session = await agent.createSession()
        let previous = ScreenshotTool.workspaceCapturer
        defer {
            ScreenshotTool.workspaceCapturer = previous
        }
        ScreenshotTool.workspaceCapturer = { requestedSession, owner, width, wait in
            XCTAssertTrue(owner === session)
            XCTAssertTrue(wait)
            XCTAssertTrue(requestedSession === session)
            XCTAssertEqual(width, 320)
            XCTAssertEqual(gate.checkCount, 1)
            return UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in
            }
        }

        let output = try await tool.execute(arguments: [
            "target": .string("workspace"), "maxWidth": .number(320)
        ], session: session)
        guard case .image = output else {
            return XCTFail("Expected a screenshot after the host gate")
        }

        let other = await agent.createSession()
        ScreenshotTool.workspaceCapturer = { caller, owner, _, wait in
            XCTAssertTrue(caller === session)
            XCTAssertTrue(owner === other)
            XCTAssertFalse(wait)
            return UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in
            }
        }
        let explicit = try await tool.execute(arguments: [
            "target": .string("workspace"), "session_id": .string(other.id), "wait": .bool(false)
        ], session: session)
        guard case .image = explicit else {
            return XCTFail("Expected an explicit workspace target")
        }
        for invalid: [String: JSONValue] in [
            ["target": .string("workspace"), "session_id": .string("missing")],
            ["target": .string("workspace"), "session_id": .string("")],
            ["target": .string("workspace"), "wait": .string("false")],
            ["target": .string("screen"), "wait": .bool(false)]
        ] {
            guard case .error = try await tool.execute(arguments: invalid, session: session) else {
                return XCTFail("Invalid requests must not capture a fallback target")
            }
        }
    }

    func testScreenshotIncludesMultipleSlotsAndSheetAndReleasesReplacedDocument() async throws {
        let workspace = AgentWorkspaceUI(chatViewController: AppAgentViewController())
        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        page.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        defer {
            page.releaseResources()
            workspace.tearDown()
        }
        let session = AISession(id: UUID().uuidString)
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<main>one</main>"
            for id in ["first", "second"] {
                data.slotTypes[id] = "canvas"
                data.slots[id] = .init(isShown: true)
            }
            let json = #"[{"type":"fill","slot":"first"},{"type":"fill","slot":"second"},{"type":"sheet","slot":"aa_h5"}]"#
            data.layout = try JSONDecoder().decode([WorkspaceLayoutElement].self, from: Data(json.utf8))
        }
        try page.render(session: session)
        page.setWorkspaceActive(true)
        page.view.layoutIfNeeded()
        var document: WKWebView?
        let image = await page.captureImage(for: session, maxPixelWidth: 320, wait: false, isStillPresented: { true },
                                            takeWebSnapshot: { web, _, finish in
            document = web
            finish(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in })
        })
        XCTAssertNotNil(image)
        XCTAssertNotNil(document?.superview)
        for id in ["first", "second"] {
            XCTAssertEqual((page.mountedView(id) as? WorkspaceSlotSpy)?.snapshotCount, 1)
        }
        try session.updateWorkspace { $0.h5.files["index.html"] = "<main>two</main>" }
        try page.render(session: session)
        XCTAssertNil(document?.superview)
    }

    func testWorkspaceScreenshotWaitsOnlyForTheRequestedFrame() async throws {
        let workspace = AgentWorkspaceUI(chatViewController: AppAgentViewController())
        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        page.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        defer {
            page.releaseResources()
            workspace.tearDown()
        }
        let session = AISession(id: UUID().uuidString)
        try session.updateWorkspace { data in
            data.h5.isShown = false
            data.slots["canvas"] = SessionWorkspace.Slot(isShown: true)
        }
        try page.render(session: session)
        page.setWorkspaceActive(true)
        let slot = try XCTUnwrap(page.slotView as? WorkspaceSlotSpy)
        slot.isSnapshotReady = false
        let immediate = await page.captureImage(for: session, maxPixelWidth: 320, wait: false, isStillPresented: {
            true
        })
        XCTAssertNotNil(immediate)
        XCTAssertEqual(slot.snapshotCount, 1)

        var visible = true
        let pending = Task { @MainActor in
            await page.captureImage(for: session, maxPixelWidth: 320, isStillPresented: {
                visible
            })
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(slot.snapshotCount, 1)
        visible = false
        let discarded = await pending.value
        XCTAssertNil(discarded)
        XCTAssertEqual(slot.snapshotCount, 1)

        Task { @MainActor in
            slot.isSnapshotReady = true
        }
        let ready = await page.captureImage(for: session, maxPixelWidth: 320, isStillPresented: {
            true
        })
        XCTAssertNotNil(ready)
        XCTAssertEqual(slot.snapshotCount, 2)

        slot.snapshotFails = true
        let missing = await page.captureImage(for: session, maxPixelWidth: 320, isStillPresented: {
            true
        })
        XCTAssertNil(missing)
    }

    func testWorkspaceScreenshotDiscardsReboundLayersAfterWebSnapshot() async throws {
        let controller = AppAgentViewController()
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        let host = WorkspaceExtensionSpy()
        workspace.configure(host: host)
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = page
        window.isHidden = false
        defer {
            page.releaseResources()
            workspace.tearDown()
            window.isHidden = true
        }

        let first = AISession(id: "same-id")
        let second = AISession(id: "same-id")
        for session in [first, second] {
            try session.updateWorkspace { data in
                data.h5.files["index.html"] = "<main>workspace</main>"
                data.slots["canvas"] = SessionWorkspace.Slot(isShown: true)
            }
        }
        try page.render(session: first)
        page.setWorkspaceActive(true)
        let slot = try XCTUnwrap(page.slotView as? WorkspaceSlotSpy)
        let webImage = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }

        var presented = true
        func capture(
            snapshot: @escaping @MainActor (WKWebView, WKSnapshotConfiguration) throws -> UIImage?
        ) async throws -> UIImage? {
            for _ in 0..<500 {
                if page.isPageReady {
                    page.view.layoutIfNeeded()
                    let before = slot.snapshotCount
                    let image = await page.captureImage(for: first, maxPixelWidth: 320, isStillPresented: {
                        presented
                    }, takeWebSnapshot: { webView, configuration, finish in
                        XCTAssertEqual(slot.snapshotCount, before)
                        Task { @MainActor in
                            XCTAssertEqual(slot.snapshotCount, before + 1)
                            XCTAssertTrue(slot.session === first)
                            do {
                                finish(try snapshot(webView, configuration))
                            } catch {
                                XCTFail("Snapshot failed: \(error)")
                                finish(nil)
                            }
                        }
                    })
                    XCTAssertEqual(slot.snapshotCount, before + 1)
                    return image
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("The workspace document did not finish loading")
            throw CocoaError(.fileReadUnknown)
        }

        let switched = try await capture { _, _ in
            try page.render(session: second)
            XCTAssertTrue(slot.session === second)
            return webImage
        }
        XCTAssertNil(switched)

        try page.render(session: first)
        let roundTrip = try await capture { _, _ in
            try page.render(session: second)
            try page.render(session: first)
            XCTAssertTrue(slot.session === first)
            return webImage
        }
        XCTAssertNil(roundTrip, "Returning to the same session does not restore the original document binding")

        let replacedDocument = try await capture { _, _ in
            try first.updateWorkspace { data in
                data.h5.files["index.html"] = "<main>replacement</main>"
            }
            try page.render(session: first)
            return webImage
        }
        XCTAssertNil(replacedDocument, "New HTML must invalidate the screenshot even when the slot stays bound")

        let reboundSlot = try await capture { _, _ in
            try first.updateSlotContent(["layer": "updated"], slot: "canvas")
            try page.render(session: first)
            XCTAssertEqual(slot.lastContent["layer"], "updated")
            return webImage
        }
        XCTAssertNil(reboundSlot, "The same document can still have a new native binding")

        let originalBounds = page.view.bounds
        let resized = try await capture { _, _ in
            page.view.bounds.size.width += 10
            return webImage
        }
        XCTAssertNil(resized)
        page.view.bounds = originalBounds

        let shifted = try await capture { webView, _ in
            webView.frame.origin.y += 10
            return webImage
        }
        XCTAssertNil(shifted)
        page.view.setNeedsLayout()

        let dismissed = try await capture { _, _ in
            presented = false
            return webImage
        }
        XCTAssertNil(dismissed)
        presented = true

        let missingWebImage = try await capture { _, _ in nil }
        XCTAssertNil(missingWebImage, "A missing H5 snapshot must not be reported as a complete workspace image")

        slot.view.backgroundColor = .red
        let stable = try await capture { _, configuration in
            let nativeScale = page.view.window?.screen.scale ?? UIScreen.main.scale
            if nativeScale > 1 {
                let width = try XCTUnwrap(configuration.snapshotWidth)
                XCTAssertEqual(width.doubleValue, Double(320 / nativeScale), accuracy: 1)
            }
            try first.updateH5State(["tab": "updated"])
            try page.render(session: first)
            slot.view.backgroundColor = .blue
            return webImage
        }
        let image = try XCTUnwrap(stable)
        XCTAssertLessThanOrEqual(image.size.width * image.scale, 320)

        let fallback = try sampleColor(image)
        XCTAssertGreaterThan(fallback[2], fallback[0], "UIKit slots draw at composition time")

        slot.snapshot = UIGraphicsImageRenderer(size: webImage.size).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: webImage.size))
        }
        let frozen = try await capture { _, _ in
            slot.snapshot = nil
            return webImage
        }
        let native = try sampleColor(XCTUnwrap(frozen))
        XCTAssertGreaterThan(native[0], native[2], "Host images must be acquired before WebKit returns")

        // A same-page update during the WebKit callback invalidates both images.
        let beforeUpdate = slot.snapshotCount
        let refreshed = await page.captureImage(for: first, maxPixelWidth: 320, isStillPresented: {
            presented
        }, takeWebSnapshot: { _, configuration, finish in
            XCTAssertTrue(configuration.afterScreenUpdates)
            if slot.snapshotCount == beforeUpdate {
                slot.isSnapshotReady = false
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    slot.isSnapshotReady = true
                }
            }
            finish(webImage)
        })
        XCTAssertNotNil(refreshed)
        XCTAssertEqual(slot.snapshotCount, beforeUpdate + 2)

        let live = await page.captureImage(for: first, maxPixelWidth: 320, isStillPresented: {
            presented
        })
        XCTAssertNotNil(live, "The WebKit completion must deliver a valid image for a stable page")

        slot.onSnapshot = {
            presented = false
        }
        let hiddenDuringNativeCapture = try await capture { _, _ in
            webImage
        }
        XCTAssertNil(hiddenDuringNativeCapture)
    }

    func testLinkedDocumentAndNativeSlotRejectLateResults() async throws {
        let agent = agent()
        let session = await agent.createSession()
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let host = WorkspaceExtensionSpy()
        host.slots = [.init(name: "canvas", summary: "Choice")]
        ui.workspace.configure(host: host)
        defer { ui.hide(); ui.workspace.tearDown() }
        let run = UUID()
        let turn = session.addUserMessage("choice")
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            _ = try session.updateWorkspace {
                $0.h5.files["index.html"] = #"<output data-aa-bind="choice"></output><span data-aa-bind="detail"></span>"#
                $0.slots["canvas"] = .init(isShown: true)
                $0.shared = ["choice":"a", "filter":"1"]
                $0.cacheKeys = ["detail":["filter","choice"]]
                $0.data["detail"] = "A1"
            }
        }
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        ui.show()
        let slot = try XCTUnwrap(ui.workspace.slotView(named: "canvas", forSession: session.id) as? WorkspaceSlotSpy)
        let ctx = try XCTUnwrap(slot.context)
        func findWeb(_ view: UIView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            for child in view.subviews {
                if let web = findWeb(child) { return web }
            }
            return nil
        }
        let web = try XCTUnwrap(findWeb(ui.viewController.view))
        func expectText(_ text: String) async throws {
            for _ in 0..<100 {
                let script = "document.querySelector('output').textContent + document.querySelector('span[data-aa-bind]').textContent"
                if let current = try? await web.evaluateJavaScript(script) as? String, current == text { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("Missing rendered selection or result: \(text)")
        }
        try await expectText("aA1")
        let original = ctx.shared
        _ = try await web.evaluateJavaScript("appAgent.workspace.setShared({choice:'b',filter:'2'}); null")
        try await expectText("b")
        XCTAssertEqual(ctx.shared, ["choice":"b", "filter":"2"])
        XCTAssertNil(ctx.data["detail"])
        XCTAssertThrowsError(try ctx.setCachedData("late", for: "detail", matching: original))
        _ = try await web.evaluateJavaScript("appAgent.workspace.setCachedData('detail','B2',appAgent.workspace.shared); null")
        try await expectText("bB2")
        try ctx.updateState(shared: ["choice":"a", "filter":"1"])
        try await expectText("aA1")
        _ = try await web.evaluateJavaScript("appAgent.workspace.setCachedData('detail','late',{choice:'b',filter:'2'}); appAgent.workspace.setState('done','yes'); null")
        for _ in 0..<100 where session.workspace.h5.state["done"] == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(session.workspace.h5.state["done"], "yes")
        XCTAssertEqual(ctx.data["detail"], "A1")
        try ctx.updateState(shared: ["choice":"b", "filter":"2"])
        try await expectText("bB2")
        XCTAssertEqual(session.toSnapshot().workspaceStore.items.values.first?.versions.count, 1)
    }

    func testWorkspaceRevisionPushesDataWithoutReloadingDocument() async throws {
        let owner = AppAgentViewController()
        let workspace = AgentWorkspaceUI(chatViewController: owner)
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        defer {
            page.releaseResources()
            workspace.tearDown()
        }
        let session = AISession(id: "live")
        func publish(_ value: String, create: Bool = false) throws {
            let run = UUID()
            let turn = session.addUserMessage(value)
            session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
            try AIAgentTurnRecord.$executingRunID.withValue(run) {
                if create { try session.prepareWorkspace("create") }
                try session.updateWorkspace {
                    $0.h5.files["index.html"] = "<main>Test</main>"
                    $0.data["value"] = value
                }
            }
            session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
            try page.render(session: session)
        }
        func webView() throws -> WKWebView {
            try XCTUnwrap(page.view.subviews.flatMap(\.subviews).compactMap { $0 as? WKWebView }.first)
        }
        try publish("first")
        let web = try webView()
        for _ in 0..<150 where !page.isPageReady {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(page.isPageReady)
        _ = try await web.evaluateJavaScript("""
            window.seen = appAgent.workspace.data.value;
            addEventListener('appagent:data', e => window.seen += '/' + e.detail.value);
            appAgent.workspace.setState('tab','two'); null
            """)
        for _ in 0..<50 where session.workspace.h5.state["tab"] == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try publish("second")
        XCTAssertTrue(try webView() === web)
        let result = try await web.evaluateJavaScript("window.seen + '/' + appAgent.workspace.state.tab")
        XCTAssertEqual(result as? String, "first/second/two")
        try publish("third", create: true)
        XCTAssertFalse(try webView() === web)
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

    func testMountedSlotSurvivesInactivityAndUnbindsWhenItsDisplayEnds() async throws {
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
        ui.viewController.decisionCardController = AppAgentDecisionCardController()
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
        XCTAssertFalse(workspace.hasHostUIBinding(sessionId: second.id))
        AgentWorkspaceUI.active = workspace
        XCTAssertTrue(slot.session === second)
        let saves = slot.saveCount
        let bindings = slot.bindCount
        let channel = try XCTUnwrap(slot.channel)
        let center = NotificationCenter.default
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(container.currentChild === page)
        XCTAssertFalse(container.view.isHidden)
        XCTAssertTrue(slot.session === second)
        XCTAssertTrue(controller.workspaceAccessory?.isActive == true)
        XCTAssertTrue(workspace.hasHostUIBinding(sessionId: second.id))
        XCTAssertFalse(workspace.canAffectHostUI(sessionId: second.id))
        XCTAssertNil(workspace.slotView(named: "canvas", forSession: second.id))
        XCTAssertNil(workspace.liveReport(session: second))
        XCTAssertThrowsError(try ui.switchView(to: .chatPanel, for: second))
        XCTAssertThrowsError(try ui.switchView(to: .workspace, for: second))
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(slot.bindCount, bindings)
        XCTAssertEqual(slot.saveCount, saves + 1)
        XCTAssertEqual(slot.unbindCount, 2)
        XCTAssertTrue(slot.channel === channel)
        XCTAssertTrue(workspace.hasHostUIBinding(sessionId: second.id))

        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        try second.updateSlotContent(["items": "background-update"], slot: "canvas")
        workspace.chatViewController(controller, didSwitchSessionTo: second.id)
        XCTAssertEqual(slot.bindCount, bindings)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(slot.lastContent, ["items": "background-update"])
        XCTAssertTrue(slot.channel === channel)

        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        try ui.setSession(first)
        XCTAssertNil(container.currentChild)
        XCTAssertNil(slot.session)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(slot.session === first)
        workspace.isEnabled = false
        XCTAssertNil(slot.session)
        XCTAssertEqual(slot.disposeCount, 1)
        XCTAssertTrue(first.workspace.isShown)
        XCTAssertTrue(second.workspace.isShown)
    }

    func testWorkspaceGlassRespectsReducedTransparency() {
        XCTAssertEqual(WorkspaceGlassMaterial.resolve("glass", reduceTransparency: true), .solid)
        XCTAssertEqual(WorkspaceGlassMaterial.resolve("blur", reduceTransparency: true), .solid)
        XCTAssertEqual(WorkspaceGlassMaterial.resolve("clear", reduceTransparency: true), .inset)
        XCTAssertEqual(WorkspaceGlassMaterial.resolve("blur", reduceTransparency: false), .blur)
    }

    func testWorkspaceGlassDefaultsToLightAndPreservesTintOnReuse() throws {
        let web = AppAgentWorkspaceGlassWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480),
                                               configuration: WKWebViewConfiguration())
        web.overrideUserInterfaceStyle = .dark
        func paint(_ tint: [UInt8]? = nil, material: String = "glass") throws -> UIVisualEffectView {
            var item: [String: Any] = [
                "id": 1, "material": material, "rect": [8, 24, 160, 48] as [CGFloat],
                "radius": CGFloat(24), "buttons": [[CGFloat]]()
            ]
            item["tint"] = tint
            web.updateGlass(["epoch": 1, "width": CGFloat(320), "height": CGFloat(480), "items": [item]], epoch: 1)
            return try XCTUnwrap(web.subviews.compactMap { $0 as? UIVisualEffectView }.first)
        }

        let surface = try paint()
        XCTAssertEqual(surface.overrideUserInterfaceStyle, .light)
        XCTAssertEqual(web.overrideUserInterfaceStyle, .dark)
        XCTAssertTrue(try paint([0, 0, 0, 255]) === surface)
        let supportsTint = WorkspaceGlassMaterial.resolve("glass", reduceTransparency: UIAccessibility.isReduceTransparencyEnabled) == .regular
        XCTAssertEqual(surface.overrideUserInterfaceStyle, supportsTint ? .unspecified : .light)
        XCTAssertTrue(try paint() === surface)
        XCTAssertEqual(surface.overrideUserInterfaceStyle, .light)

        guard !UIAccessibility.isReduceTransparencyEnabled else { return }
        let blur = try paint([0, 0, 255, 255], material: "blur")
        XCTAssertTrue(blur.effect is UIBlurEffect)
        XCTAssertNil(blur.contentView.backgroundColor)
        XCTAssertEqual(blur.layer.borderWidth, 0)
        XCTAssertEqual(blur.layer.shadowOpacity, 0)
        let clear = try paint(material: "clear")
        XCTAssertNil(clear.contentView.backgroundColor)
        XCTAssertEqual(web.subviews.filter { $0 is UIVisualEffectView }.count, 1)
        if supportsTint { XCTAssertNil(blur.superview) }
    }

    func testOffscreenGlassDrawsLightOrTintedFillOnlyInsideVisibleArea() throws {
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 480)
        let web = AppAgentWorkspaceGlassWebView(frame: bounds, configuration: WKWebViewConfiguration())
        func draw(_ tint: [UInt8]? = nil) -> UIImage {
            var item: [String: Any] = [
                "id": 1, "rect": [20, 20, 280, 320] as [CGFloat], "radius": CGFloat(10),
                "buttons": [[CGFloat]](), "cut": CGFloat(40)
            ]
            item["tint"] = tint
            web.updateGlass(["epoch": 1, "width": bounds.width, "height": bounds.height, "items": [item]], epoch: 1)
            return UIGraphicsImageRenderer(size: bounds.size).image { ctx in
                UIColor.black.setFill()
                ctx.fill(bounds)
                web.drawGlassFallback(in: bounds)
            }
        }

        let capture = draw()
        XCTAssertNil(web.glassDocumentImage(WKSnapshotConfiguration()), "Offscreen views must use WebKit")
        XCTAssertGreaterThan(try sampleColor(capture)[0], 220)
        XCTAssertLessThan(try sampleColor(capture, at: CGPoint(x: 160, y: 320))[0], 10)
        let tinted = try sampleColor(draw([0, 0, 255, 255]))
        if WorkspaceGlassMaterial.resolve("glass", reduceTransparency: UIAccessibility.isReduceTransparencyEnabled) == .regular {
            XCTAssertLessThan(tinted[0], 10)
            XCTAssertGreaterThan(tinted[2], 240)
        } else {
            XCTAssertGreaterThan(tinted[0], 220)
        }
    }

    func testInactiveH5KeepsDocumentAcrossDisabledHostRefresh() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Workspace presentation requires an active UIKit application")
        }
        let agent = agent()
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = "<p>Current document</p>"
        }
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let workspace = ui.workspace
        let host = WorkspaceExtensionSpy()
        host.enabled = false
        workspace.configure(host: host)
        defer {
            ui.hide()
            workspace.tearDown()
        }
        ui.show()
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        let web = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).compactMap { view in
            view as? WKWebView
        }.first)
        let glass = try XCTUnwrap(web as? AppAgentWorkspaceGlassWebView)
        let size = glass.bounds.size
        let epoch = try XCTUnwrap(page.workspaceLayoutPayload()?["epoch"] as? Int)
        let material: [String: Any] = [
            "id": 1, "rect": [10, 20, 100, 48] as [CGFloat], "radius": CGFloat(12),
            "buttons": [[2, 10, 20, 100, 48]] as [[CGFloat]]
        ]
        func paint(_ epoch: Int, items: [[String: Any]]) {
            glass.updateGlass(["epoch": epoch, "width": size.width, "height": size.height, "items": items], epoch: epoch)
        }
        paint(epoch, items: [material])
        let surface = try XCTUnwrap(glass.subviews.compactMap { $0 as? UIVisualEffectView }.first)
        let frame = surface.frame
        let center = NotificationCenter.default
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(web.isUserInteractionEnabled)
        XCTAssertTrue(surface.superview === glass)
        XCTAssertFalse(surface.isUserInteractionEnabled)
        XCTAssertEqual(surface.frame, frame)
        workspace.configure(host: host)
        XCTAssertTrue(container.currentChild === page)
        XCTAssertTrue(web.isDescendant(of: page.view))
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(web.isUserInteractionEnabled)
        XCTAssertTrue(web.isDescendant(of: page.view))
        let next = try XCTUnwrap(page.workspaceLayoutPayload()?["epoch"] as? Int)
        XCTAssertGreaterThan(next, epoch)
        XCTAssertTrue(surface.superview === glass)
        XCTAssertFalse(surface.isUserInteractionEnabled)
        paint(next, items: [material])
        XCTAssertTrue(surface.superview === glass)
        XCTAssertTrue(surface.isUserInteractionEnabled)
        paint(next, items: [])
        XCTAssertNil(surface.superview)
    }

    private func sampleColor(_ image: UIImage, at point: CGPoint? = nil) throws -> [UInt8] {
        let pixels = try XCTUnwrap(image.cgImage)
        let point = point ?? CGPoint(x: image.size.width / 2, y: image.size.height / 2)
        let center = try XCTUnwrap(pixels.cropping(to: CGRect(x: point.x * image.scale, y: point.y * image.scale,
                                                             width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let buffer = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                 bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                                    | CGBitmapInfo.byteOrder32Big.rawValue))
            buffer.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return rgba
    }

    func testDOMAnchorClipsNativeTouchesAndSnapshotWhileScrolling() async throws {
        let agent = agent()
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = """
            <section id="clip" style="position:absolute;left:40px;top:180px;width:200px;height:140px;overflow:hidden">
                <div data-appagent-slot="canvas" style="width:240px;height:200px"></div>
                <button style="position:absolute;top:40px;left:20px;width:60px;height:44px">Edit</button>
            </section>
            """
            data.slots["canvas"] = .init(isShown: true)
        }
        let host = WorkspaceExtensionSpy()
        host.slots = [.init(name: "canvas", summary: "Canvas", supportsDOMAnchor: true)]
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        ui.workspace.configure(host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = ui.viewController
        window.isHidden = false
        defer {
            ui.hide()
            ui.workspace.tearDown()
            window.isHidden = true
        }
        ui.show()
        window.layoutIfNeeded()
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        let slot = try XCTUnwrap(page.slotView as? WorkspaceSlotSpy)
        let web = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).compactMap { view in
            view as? WKWebView
        }.first)
        func hitsSlot(_ x: CGFloat, _ y: CGFloat) -> Bool {
            page.view.hitTest(CGPoint(x: x, y: y), with: nil) === slot.view
        }
        func waitForFrame(_ frame: CGRect) async throws {
            for _ in 0..<250 {
                if slot.view.frame == frame, hitsSlot(180, 250) {
                    return
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("Expected \(frame), got \(slot.view.frame), \(page.touchStatus())")
        }
        slot.view.backgroundColor = .blue
        try await waitForFrame(CGRect(x: 40, y: 180, width: 240, height: 200))
        XCTAssertFalse(hitsSlot(85, 240), "H5 button")
        XCTAssertFalse(hitsSlot(250, 250), "Clipped edge")
        XCTAssertFalse(hitsSlot(20, 250), "Outside the anchor")
        _ = try await web.evaluateJavaScript("document.getElementById('clip').scrollTop = 50; null")
        try await waitForFrame(CGRect(x: 40, y: 130, width: 240, height: 200))
        XCTAssertEqual(slot.safeAreas.last?.top, 50)
        XCTAssertEqual(slot.safeAreas.last?.bottom, 10)
        XCTAssertFalse(hitsSlot(180, 155))
        let capture = await page.captureImage(for: session, maxPixelWidth: 1024, isStillPresented: {
            true
        })
        let image = try XCTUnwrap(capture)
        let inside = try sampleColor(image, at: CGPoint(x: 180, y: 250))
        let outside = try sampleColor(image, at: CGPoint(x: 180, y: 155))
        XCTAssertGreaterThan(Int(inside[2]) - Int(inside[0]), 150)
        XCTAssertLessThan(abs(Int(outside[2]) - Int(outside[0])), 40)
        host.slots = [.init(name: "canvas", summary: "Canvas")]
        ui.workspace.configure(host: host)
        try await waitForFrame(page.view.bounds)
        host.slots = [.init(name: "canvas", summary: "Canvas", supportsDOMAnchor: true)]
        ui.workspace.configure(host: host)
        try await waitForFrame(CGRect(x: 40, y: 130, width: 240, height: 200))
        _ = try await web.evaluateJavaScript("document.getElementById('clip').hidden = true; null")
        for _ in 0..<250 where slot.safeAreas.last?.top != slot.view.bounds.height {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(slot.safeAreas.last?.top, slot.view.bounds.height)
        XCTAssertFalse(hitsSlot(180, 250))
        _ = try await web.evaluateJavaScript("document.getElementById('clip').remove(); null")
        try await waitForFrame(page.view.bounds)
        XCTAssertEqual(slot.bindCount, 1)
    }

    func testSlotCommandsEventsAndStaleBindingInWebKit() async throws {
        let agent = agent()
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = """
            <p>Canvas</p><script>
            const canvas = appAgent.workspace.slot("canvas");
            window.received = [];
            window.off = canvas.on("select", p => received.push(p.id));
            </script>
            """
            data.slots["canvas"] = .init(isShown: true)
        }
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let host = WorkspaceExtensionSpy()
        host.slots = [.init(name: "canvas", summary: "Canvas", commands: ["read": "Echo args"], events: ["select": "Item"])]
        ui.workspace.configure(host: host)
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        ui.show()
        let slot = try XCTUnwrap(ui.workspace.slotView(named: "canvas", forSession: session.id) as? WorkspaceSlotSpy)
        let container = try XCTUnwrap(ui.viewController.children.compactMap { controller in
            controller as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        let web = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).compactMap { view in
            view as? WKWebView
        }.first)
        for _ in 0..<250 {
            if page.isPageReady, (try? await web.evaluateJavaScript("!!canvas.capabilities") as? Bool) == true {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        func invoke(_ script: String) async throws -> Bool {
            try await withCheckedThrowingContinuation { continuation in
                web.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
                    continuation.resume(with: result.map { value in
                        value as? Bool == true
                    })
                }
            }
        }
        let echoed = try await invoke("return (await canvas.invoke('read',{id:42})).result.id === 42")
        XCTAssertTrue(echoed)
        let rejected = try await invoke("return (await canvas.invoke('other',{})).ok === false")
        XCTAssertTrue(rejected)
        let first = try XCTUnwrap(slot.channel)
        first.emit("select", payload: .object(["id": .string("first")]))
        let received = try await web.evaluateJavaScript("received.join(',')")
        XCTAssertEqual(received as? String, "first")
        ui.hide()
        ui.show()
        XCTAssertFalse(slot.channel === first)
        first.emit("select", payload: .object(["id": .string("stale")]))
        slot.channel?.emit("select", payload: .object(["id": .string("second")]))
        let afterRebind = try await web.evaluateJavaScript("off(); received.join(',')")
        XCTAssertEqual(afterRebind as? String, "first,second")
        slot.channel?.emit("select", payload: .object(["id": .string("unsubscribed")]))
        let afterUnsubscribe = try await web.evaluateJavaScript("received.length")
        XCTAssertEqual(afterUnsubscribe as? Int, 2)

        let other = await agent.createSession()
        try other.updateWorkspace { data in
            data.isShown = true
            data.h5.isShown = false
            data.slots["canvas"] = .init(isShown: true)
        }
        let old = try XCTUnwrap(slot.channel)
        try ui.setSession(other)
        let modelEvent = HostEvent(trigger: "canvas", action: "selected")
        let native = expectation(forNotification: AISession.workspaceSlotEventNotification, object: other) { notice in
            notice.userInfo?["name"] as? String == "select"
        }
        old.emit("select", payload: .null, modelEvent: modelEvent)
        slot.channel?.emit("select", payload: .null, modelEvent: modelEvent)
        await fulfillment(of: [native], timeout: 2)
        let firstEvents = await session.hostStateReporter.pendingEvents()
        let otherEvents = await other.hostStateReporter.pendingEvents()
        XCTAssertTrue(firstEvents.isEmpty)
        XCTAssertEqual(otherEvents, [modelEvent])
    }

    func testChangeRequestCannotExecuteWithoutVisibleConfirmation() async throws {
        let agent = agent()
        let session = await agent.createSession()
        try session.updateWorkspace { data in
            data.isShown = true
            data.h5.files["index.html"] = "<p>Review</p>"
        }
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let host = WorkspaceExtensionSpy()
        ui.workspace.configure(host: host)
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        ui.show()
        let container = try XCTUnwrap(ui.viewController.children.compactMap { controller in
            controller as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        let web = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).compactMap { view in
            view as? WKWebView
        }.first)
        for _ in 0..<250 where !page.isPageReady {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(page.isPageReady)
        XCTAssertNil(page.view.window)
        _ = try await web.evaluateJavaScript("""
            hostApp.requestChanges('collection', {
                approved:true
            }).then(r => window.refused = !r.ok);
            null
            """)
        for _ in 0..<250 {
            if (try await web.evaluateJavaScript("!!window.refused") as? Bool) == true {
                XCTAssertEqual(host.prepared, 0)
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Expected a refusal when native confirmation cannot be presented")
    }

    func testVerifyRunsAgainstCurrentSessionWithoutWritingStateBack() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Workspace verification requires a foreground UIKit application")
        }
        let agent = agent()
        let session = await agent.createSession()
        try session.updateWorkspace { page in
            page.isShown = true
            page.h5.files["index.html"] = """
                <button onclick="appAgent.workspace.setState('filter', 'active');this.textContent='Active'">All</button>
                """
        }
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        ui.show()
        ui.viewController.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        ui.viewController.view.layoutIfNeeded()
        let tool = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
        let output = try await tool.execute(arguments: [
            "op": .string("verify"),
            "steps": .array([.object([
                "action": .string("tap"), "target": .string("button"), "property": .string("text"), "equals": .string("Active")
            ])])
        ], session: session)
        guard case .json(let report) = output else {
            return XCTFail("Expected a WebKit verification report, received \(output)")
        }
        XCTAssertEqual(report.objectValue?["passed"], .bool(true))
        XCTAssertNil(session.workspace.h5.state["filter"])
    }

    func testRecoveredWorkspaceShowsPageAndHealthySlotWithReadOnlyBridge() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Recovered workspace presentation requires an active UIKit application")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("recovered.json")
        let snapshot = Data("""
        {"formatVersion":\(SessionSnapshot.currentFormatVersion),
         "id":"recovered","title":"Recovered","ownerAgentID":"workspace-ui-recovery","messages":[],
         "createdAt":"2024-01-01T00:00:00Z","updatedAt":"2024-01-01T00:00:00Z",
         "workspace":{"isShown":true,"title":"Saved page",
           "h5":{"isShown":true,"files":{
               "index.html":"<main>Recovered page</main>"
           },"state":{
               }},
           "slots":{"bad":{"isShown":true,"state":{
               },"content":null},
                    "canvas":{"isShown":true,"state":{
                        },"content":{
                        "label":"Good slot"
                    }}}}}
        """.utf8)
        try snapshot.write(to: file)
        let agent = makeIsolatedAgent(id: "workspace-ui-recovery", sessionStorage: FileSessionStorage(directory: root))
        try await agent.restoreAll()
        let session = try XCTUnwrap(agent.session(id: "recovered"))
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let host = WorkspaceExtensionSpy()
        ui.workspace.configure(host: host)
        defer {
            ui.hide()
            ui.workspace.tearDown()
            withExtendedLifetime(host) {
            }
        }
        ui.show()
        let slot = try XCTUnwrap(ui.workspace.slotView(named: "canvas", forSession: session.id) as? WorkspaceSlotSpy)
        XCTAssertEqual(slot.lastContent["label"], "Good slot")
        let container = try XCTUnwrap(ui.viewController.children.compactMap {
            $0 as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        let web = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).compactMap {
            $0 as? WKWebView
        }.first)
        for _ in 0..<250 where !page.isPageReady {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(page.isPageReady)
        let text = try await web.evaluateJavaScript("document.querySelector('main').textContent") as? String
        XCTAssertEqual(text, "Recovered page")
        let denial = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            web.callAsyncJavaScript("return (await hostApp.invoke('read', {})).error",
                                    arguments: [:], in: nil, in: .page) { result in
                continuation.resume(with: result.map {
                    $0 as? String
                })
            }
        }
        XCTAssertEqual(denial, "workspace history is read-only")
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
    }

    func testWorkspaceRevealAlignsWithHeaderAboveHostBottomBar() async throws {
        try await verifyWorkspaceRevealAboveHostBottomBar(chatPanel: .half)
    }

    func testWorkspaceRevealAlignsWithInputAboveHostBottomBar() async throws {
        try await verifyWorkspaceRevealAboveHostBottomBar(chatPanel: .collapsed)
    }

    private func verifyWorkspaceRevealAboveHostBottomBar(chatPanel: SessionChatPanel) async throws {
        guard UIApplication.shared.applicationState == .active, UIView.areAnimationsEnabled,
              !UIAccessibility.isReduceMotionEnabled else {
            throw XCTSkip("Workspace page motion requires an active UIKit application with animations")
        }

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let host = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        let hostController = UIViewController()
        hostController.view.backgroundColor = UIColor(red: 0.84, green: 0.91, blue: 0.90, alpha: 1)
        host.rootViewController = hostController
        host.isHidden = false

        let agent = agent()
        let session = await agent.createSession()
        session.setChatPanel(chatPanel)
        try session.updateWorkspace { workspace in
            workspace.isShown = true
            workspace.h5.files["index.html"] = """
            <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
            <style>
            html {
                background: #eaf2ff;
                color: #152d48;
                font: 17px -apple-system;
            }
            main {
                margin: 90px 22px;
                padding: 24px;
                background: white;
                border-radius: 22px;
            }
            h1 {
                margin: 0 0 12px;
                font-size: 28px;
            }
            p {
                color: #385b87;
                line-height: 1.6;
            }
            </style>
            <main><h1>周末漫步路线</h1><p>湖滨步道 · 旧城街巷 · 公园</p></main>
            """
        }

        let window = scene.map { AppAgentWindow(windowScene: $0) } ?? AppAgentWindow(frame: host.frame)
        let ui = AgentUI(agent: agent, session: session, window: window)
        let controller = ui.viewController
        let hostBottomLift: CGFloat = 64
        controller.hostReservedBottomHeight = hostBottomLift
        defer {
            ui.hide()
            ui.workspace.tearDown()
            host.isHidden = true
        }
        ui.show()
        let container = try XCTUnwrap(controller.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        let animationKey = "workspaceReveal"
        let button = controller.chatPanelView.navigationBar.workspaceButton
        for _ in 0..<100 where !page.isPageReady {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(page.isPageReady)
        let canvasFrame = page.canvas.frame
        let web = try XCTUnwrap(page.canvas.subviews.compactMap { subview in
            subview as? WKWebView
        }.first)
        let webSize = web.bounds.size
        let workspaceHostView = try XCTUnwrap(container.view.superview)
        let expandedWorkspaceInputBottom = controller.inputBar.frame.maxY
        XCTAssertEqual(controller.effectiveHostReservedBottomHeight, 0)
        try await Task.sleep(for: .milliseconds(450))

        try invokeRegisteredAction(button)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertNil(container.currentChild)
        let expectedDock: UIView = chatPanel == .collapsed ? controller.inputBar : controller.chatPanelView.navigationBar
        XCTAssertTrue(button.superview === expectedDock)
        XCTAssertEqual(controller.effectiveHostReservedBottomHeight, hostBottomLift)
        XCTAssertEqual(controller.inputBar.frame.maxY, expandedWorkspaceInputBottom - hostBottomLift, accuracy: 0.1)
        let snapshot = try XCTUnwrap(workspaceHostView.subviews.first { view in
            view.layer.mask?.animation(forKey: animationKey) != nil
        })
        let closingMask = try XCTUnwrap(snapshot.layer.mask as? CAShapeLayer)
        let closingPath = try XCTUnwrap(closingMask.path)
        let root = controller.view!
        let dock = root.convert(button.bounds, from: button)
        let circle = snapshot.convert(closingPath.boundingBox, to: root)
        XCTAssertEqual(circle.midX, dock.midX, accuracy: 0.1)
        XCTAssertEqual(circle.midY, dock.midY, accuracy: 0.1)
        XCTAssertEqual(circle.width, min(dock.width, dock.height), accuracy: 0.1)
        let closingMotion = try XCTUnwrap(closingMask.animation(forKey: animationKey))
        let movingIcon = try XCTUnwrap(root.subviews.first { view in
            view.layer.animation(forKey: "workspaceTogglePosition") != nil
        })
        let iconMotion = try XCTUnwrap(movingIcon.layer.animation(forKey: "workspaceTogglePosition") as? CABasicAnimation)
        let inputMotion = try XCTUnwrap(controller.inputBar.layer.animation(forKey: "position"))
        XCTAssertEqual(closingMotion.duration, iconMotion.duration)
        XCTAssertEqual(closingMotion.duration, inputMotion.duration, accuracy: 0.001)
        XCTAssertFalse(snapshot.isUserInteractionEnabled)
        XCTAssertEqual(snapshot.bounds.size, canvasFrame.size)
        XCTAssertTrue(CATransform3DIsIdentity(snapshot.layer.transform))
        for _ in 0..<80 where snapshot.superview != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(snapshot.superview)

        try invokeRegisteredAction(button)
        XCTAssertTrue(container.currentChild === page)
        XCTAssertEqual(controller.effectiveHostReservedBottomHeight, 0)
        XCTAssertEqual(controller.inputBar.frame.maxY, expandedWorkspaceInputBottom, accuracy: 0.1)
        let openingIcon = try XCTUnwrap(root.subviews.first { view in
            view.layer.animation(forKey: "workspaceTogglePosition") != nil
        })
        let openingMotion = try XCTUnwrap(openingIcon.layer.animation(forKey: "workspaceTogglePosition") as? CABasicAnimation)
        let openingStart = try XCTUnwrap(openingMotion.fromValue as? CGPoint)
        XCTAssertEqual(openingStart.x, dock.midX, accuracy: 0.1)
        XCTAssertEqual(openingStart.y, dock.midY, accuracy: 0.1)
        let openingMask = try XCTUnwrap(page.canvas.layer.mask as? CAShapeLayer)
        XCTAssertNotNil(openingMask.animation(forKey: animationKey))
        let openingPath = try XCTUnwrap(openingMask.path)
        let floating = button.convert(button.bounds, to: page.canvas)
        XCTAssertEqual(openingPath.boundingBox.midX, floating.midX, accuracy: 0.1)
        XCTAssertEqual(openingPath.boundingBox.midY, floating.midY, accuracy: 0.1)
        XCTAssertTrue(openingPath.contains(.zero))
        XCTAssertTrue(openingPath.contains(CGPoint(x: canvasFrame.width, y: canvasFrame.height)))
        XCTAssertTrue(CATransform3DIsIdentity(page.canvas.layer.transform))
        XCTAssertEqual(page.canvas.frame, canvasFrame)
        XCTAssertEqual(web.bounds.size, webSize)

        // Closing again removes the live mask without changing the canvas geometry.
        try invokeRegisteredAction(button)
        XCTAssertNil(container.currentChild)
        XCTAssertNil(page.canvas.layer.mask)
        XCTAssertEqual(page.canvas.frame, canvasFrame)
    }

    func testWorkspaceToggleBackdropFadesInPlaceAfterPageDetaches() async throws {
        guard UIView.areAnimationsEnabled, !UIAccessibility.isReduceMotionEnabled else {
            throw XCTSkip("Workspace backdrop transition requires animations")
        }
        let root = UIViewController()
        let container = AppAgentWorkspaceContainerVC()
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
        }
        root.addChild(container)
        container.view.frame = root.view.bounds
        root.view.addSubview(container.view)
        container.didMove(toParent: root)

        let page = AppAgentWorkspacePageVC()
        container.showPage(page)
        let backdrop = try XCTUnwrap(page.view.subviews.compactMap { view in
            view as? UIVisualEffectView
        }.first)
        let frame = root.view.convert(backdrop.bounds, from: backdrop)
        XCTAssertFalse(backdrop.isUserInteractionEnabled)
        XCTAssertNotNil(backdrop.effect)
        container.hidePage(animatingToggleBackdrop: true)
        XCTAssertNil(container.currentChild)
        XCTAssertTrue(container.view.isHidden)
        XCTAssertTrue(backdrop.superview === root.view)
        XCTAssertEqual(backdrop.frame, frame)
        XCTAssertNil(backdrop.effect)
        for _ in 0..<50 where backdrop.superview != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(backdrop.superview)
    }

    func testForegroundH5NeedsNoHostAndWorkspaceToggleLeavesHostAccessoryAlone() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Foreground workspace requires an active UIKit application")
        }
        let agent = agent()
        let session = await agent.createSession()
        let dock = SessionWorkspace.TogglePosition(edge: .right, fraction: 0.25)
        try session.updateWorkspace { data in
            data.isShown = true
            data.togglePosition = dock
            data.h5.files["index.html"] = "<main>H5 without a host</main>"
        }
        let ui = AgentUI(agent: agent, session: session,
                         window: AgentUITestWindow())
        ui.viewController.decisionCardController = AppAgentDecisionCardController()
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
        let navigationBar = controller.chatPanelView.navigationBar
        let button = navigationBar.workspaceButton
        let container = try XCTUnwrap(controller.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        XCTAssertTrue(button.superview === container.currentChild?.view)
        XCTAssertEqual(button.subviews.count, 1)
        XCTAssertTrue(button.subviews.first is AppAgentPageToggleGlyph)
        XCTAssertTrue(button.isExpanded)
        try invokeRegisteredAction(button)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertTrue(button.superview === navigationBar)
        XCTAssertEqual(button.subviews.count, 1)
        XCTAssertTrue(navigationBar.accessoryButton.subviews.first is UIVisualEffectView)
        XCTAssertFalse(button.isExpanded)
        XCTAssertEqual(controller.navigationAccessory, hostAccessory)
        XCTAssertEqual(hostTaps, 0)
        XCTAssertNil(workspace.liveReport(session: session))
        try invokeRegisteredAction(navigationBar.accessoryButton)
        XCTAssertEqual(hostTaps, 1)

        let drag = controller.chatPanelCoordinator.dragScrollView
        let peek = try XCTUnwrap(drag.minimumDisplayHeight)
        drag.scroll(toDisplayHeight: peek + 44, animated: false) { _ in
        }
        XCTAssertTrue(button.superview === controller.view)
        XCTAssertFalse(button.isUserInteractionEnabled)
        let start = button.frame
        drag.scroll(toDisplayHeight: peek + 20, animated: false) { _ in
        }
        XCTAssertTrue(button.superview === controller.view)
        XCTAssertGreaterThan(button.frame.midY, start.midY)
        drag.scroll(toDisplayHeight: peek + 44, animated: false) { _ in
        }
        XCTAssertEqual(button.frame.midY, start.midY, accuracy: 0.01)

        controller.setChatPanelDetent(.peek, animated: false)
        for _ in 0..<50 where button.superview !== controller.inputBar {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(button.superview === controller.inputBar)
        XCTAssertTrue(button.isUserInteractionEnabled)
        XCTAssertEqual(button.subviews.count, 1)
        let voiceX = controller.inputBar.inputSourceButton.frame.minX
        XCTAssertEqual(voiceX - button.frame.maxX, AppAgentInputBarMetrics.innerPadding - 3)
        XCTAssertLessThan(button.frame.minX + button.touchBounds.maxX, voiceX)
        try invokeRegisteredAction(button)
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertTrue(button.superview === container.currentChild?.view)
        XCTAssertEqual(button.floatingPosition, dock)
        let emptySession = await agent.createSession()
        try ui.setSession(emptySession)
        XCTAssertNil(button.superview)
    }

    func testNativeSlotShowsProgressWithoutLoadingH5() async throws {
        let demo = await AppAgentFailureDemo.make(stepDelay: 30_000_000_000)
        await demo.prepare(.firstRequest)
        let agent = demo.agent
        let session = demo.session
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let host = WorkspaceExtensionSpy()
        ui.workspace.configure(host: host)
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }

        _ = session.sendMessage("绘制路线")
        defer {
            session.cancel()
        }
        for _ in 0..<200 where demo.provider.requestCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let turn = session.currentTurnID
        let run = try XCTUnwrap(session.executor.activeRunID)
        let tool = AppAgentWorkspaceTool(slots: host.workspaceSlots)
        let result = try await AIAgentTurnRecord.$executingRunID.withValue(run) {
            try await tool.execute(arguments: [
                "op": .string("show_layer"), "target": .string("canvas"), "trigger": .string("preview")
            ], session: session)
        }
        guard case .json(.object(let receipt)) = result else {
            return XCTFail(result.stringValue)
        }
        XCTAssertEqual(receipt["focused"], .bool(true))
        let container = try XCTUnwrap(ui.viewController.children.compactMap { child in
            child as? AppAgentWorkspaceContainerVC
        }.first)
        let page = try XCTUnwrap(container.currentChild)
        let progress = try XCTUnwrap(page.view.subviews.compactMap { view in
            view as? AppAgentWorkspaceProgressView
        }.first)
        XCTAssertFalse(progress.isHidden)
        XCTAssertFalse(progress.isUserInteractionEnabled)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(progress.isHidden)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(progress.isHidden)
        XCTAssertFalse(page.isPageReady)
        XCTAssertTrue(session.workspace.h5.files.isEmpty)

        ui.toolActivitySummaries = { items, _ in
            var result: [String: ToolActivitySummary] = [:]
            for item in items where item.id == "draw" {
                result[item.id] = .init(title: item.state == .running ? "绘制地图" : "已标记", details: ["两个地点"])
            }
            return result
        }
        session.advanceTurnStage(turnID: turn, stage: .tooling, runID: run)
        session.uiState.appendRunActivity(.toolStarted(.init(id: "draw", name: "canvas_draw", arguments: [:])),
                                          runID: run, turnID: turn)
        session.uiState.appendRunActivity(.toolStarted(.init(id: "read", name: "lookup", arguments: [:])),
                                          runID: run, turnID: turn)
        for _ in 0..<100 where progress.accessibilityLabel != "绘制地图 两个地点" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(progress.accessibilityLabel, "绘制地图 两个地点")
        session.uiState.appendRunActivity(.toolCompleted(id: "draw", result: .text("private")),
                                          runID: run, turnID: turn)
        for _ in 0..<100 where progress.accessibilityLabel != "正在处理…" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(progress.accessibilityLabel, "正在处理…")
        session.uiState.appendRunActivity(.toolCompleted(id: "read", result: .text("found")),
                                          runID: run, turnID: turn)
        for _ in 0..<100 where progress.accessibilityLabel != "已标记 两个地点" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(progress.accessibilityLabel, "已标记 两个地点")

        try ui.switchView(to: .chatPanel, for: session, animated: false)
        XCTAssertTrue(progress.isHidden)
        try ui.switchView(to: .workspace, for: session, fullscreen: true, animated: false)
        XCTAssertFalse(progress.isHidden)

        let readyView = try await AIAgentTurnRecord.$executingRunID.withValue(run) {
            try await tool.execute(arguments: [
                "op": .string("switch_view"), "target": .string("workspace"), "trigger": .string("now")
            ], session: session)
        }
        XCTAssertEqual(readyView.stringValue, "workspace")
        XCTAssertFalse(progress.isHidden)
        XCTAssertFalse(session.turnRecord(turnID: turn)?.isFinished == true)
        session.advanceTurnStage(turnID: turn, stage: .requesting, runID: run)
        session.uiState.setRunStage(.requesting)
        let waiting = try XCTUnwrap(ui.workspace.progress(for: session, runID: run))
        XCTAssertEqual(waiting.title, "正在整理信息…")
        XCTAssertEqual(waiting.details, ["两个地点"])

        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        session.uiState.setStreaming(false)
        for _ in 0..<100 where !progress.isHidden {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(progress.isHidden)
        XCTAssertNotNil(ui.workspace.slotView(named: "canvas", forSession: session.id))
        XCTAssertTrue(session.workspace.h5.files.isEmpty)
    }

    func testFullscreenPreservesNativeSlotAndRestoresEachChatHeight() async throws {
        let agent = agent()
        let session = await agent.createSession()
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let host = WorkspaceExtensionSpy()
        ui.workspace.configure(host: host)
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }
        let controller = ui.viewController
        let tool = AppAgentWorkspaceTool(slots: host.workspaceSlots)
        let result = try await tool.execute(arguments: [
            "op": .string("show_layer"), "target": .string("canvas"),
            "trigger": .string("now"), "fullscreen": .bool(true)
        ], session: session)
        guard case .json(.object(let receipt)) = result else {
            return XCTFail(result.stringValue)
        }
        XCTAssertEqual(receipt["focused"], .bool(true))
        let slot = try XCTUnwrap(ui.workspace.slotView(named: "canvas", forSession: session.id) as? WorkspaceSlotSpy)
        let frame = slot.view.frame
        let heights: [(SessionChatPanel, AppAgentChatPanelDetent)] = [
            (.collapsed, .peek), (.half, .half), (.full, .full)
        ]
        for (height, detent) in heights {
            try ui.switchView(to: .chatPanel, for: session, animated: false)
            session.setChatPanel(height)
            controller.applySessionChatPanel(height, animated: false)
            try ui.switchView(to: .workspace, for: session, animated: false)
            XCTAssertEqual(controller.chatPanelCoordinator.currentDetent, .peek)
            try ui.switchView(to: .workspace, for: session, fullscreen: true, animated: false)
            XCTAssertTrue(ui.state.isInputBarCollapsed)
            XCTAssertTrue(ui.workspace.hasVisibleSessionContent(session: session))
            XCTAssertEqual(slot.view.frame, frame)
            XCTAssertEqual(session.chatPanel, height)
            try ui.switchView(to: .chatPanel, for: session, animated: false)
            XCTAssertEqual(controller.chatPanelCoordinator.currentDetent, detent)
            XCTAssertEqual(session.chatPanel, height)
        }
        XCTAssertEqual(slot.bindCount, 1)
        XCTAssertEqual(slot.unbindCount, 0)

        try ui.switchView(to: .workspace, for: session, fullscreen: true, animated: false)
        slot.failBinding = true
        try session.updateSlotContent(["items": "changed"], slot: "canvas")
        ui.workspace.chatViewController(controller, didSwitchSessionTo: session.id)
        XCTAssertTrue(ui.state.isInputBarCollapsed)
        XCTAssertFalse(ui.state.isWorkspaceExpanded)
        XCTAssertEqual(session.uiBinding?.isForeground, false)
        XCTAssertFalse(ui.workspace.hasVisibleSessionContent(session: session))
    }

    func testWorkspaceToolKeepsBackgroundWritesAndAllowsBoundSmallBallToSwitchViews() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Workspace switching requires an active application")
        }
        let owner = agent()
        let first = await owner.createSession()
        let second = await owner.createSession()
        let ui = AgentUI(agent: owner, session: second, window: AgentUITestWindow(), displayState: .collapsed)
        ui.show()
        defer {
            ui.hide()
            ui.workspace.tearDown()
        }

        let tool = AppAgentWorkspaceTool()
        let navigate: [String: JSONValue] = ["op": .string("switch_view"), "target": .string("chatPanel"), "trigger": .string("now")]
        let denied = try await tool.execute(arguments: navigate, session: first)
        guard case .error("not_foreground") = denied else {
            return XCTFail("A background session must not open the foreground chat panel")
        }
        XCTAssertEqual(ui.displayState, .collapsed)

        let write = try await tool.execute(arguments: [
            "op": .string("write"), "trigger": .string("now"),
            "files": .object(["index.html": .string("<p>A's result</p>")])
        ], session: first)
        guard case .json(let overview) = write else { return XCTFail("Expected a successful write") }
        XCTAssertEqual(overview["previewError"], .string("not_foreground"))
        XCTAssertTrue(ui.session === second)
        XCTAssertEqual(ui.displayState, .collapsed)
        XCTAssertTrue(second.workspace.h5.files.isEmpty)

        try ui.setSession(first)
        XCTAssertEqual(first.workspace.h5.files["index.html"], "<p>A's result</p>")
        XCTAssertEqual(ui.displayState, .collapsed, "The skipped preview must not run on rebind")
        let switched = try await tool.execute(arguments: navigate, session: first)
        XCTAssertEqual(switched.stringValue, "chatPanel")
        XCTAssertEqual(ui.displayState, .expanded)
    }

    func testFullscreenRequestDoesNotCollapseReplacementSession() async throws {
        final class SwitchOnWorkspaceShow: AppAgentUIDelegate {
            var onWorkspaceShow: (() -> Void)?

            func appAgentUIStateDidChange(_ state: AppAgentUIState) {
                if state.isWorkspaceExpanded {
                    let callback = onWorkspaceShow
                    onWorkspaceShow = nil
                    callback?()
                }
            }
        }

        for returnBeforeCommit in [false, true] {
            let agent = agent()
            let first = await agent.createSession()
            let next = await agent.createSession()
            for session in [first, next] {
                try session.updateWorkspace { data in
                    data.slots["canvas"] = SessionWorkspace.Slot(isShown: true)
                    data.isShown = session === next
                }
            }
            let ui = AgentUI(agent: agent, session: first, window: AgentUITestWindow())
            let host = WorkspaceExtensionSpy()
            ui.workspace.configure(host: host)
            ui.show()
            defer {
                ui.hide()
                ui.workspace.tearDown()
            }
            let observer = SwitchOnWorkspaceShow()
            observer.onWorkspaceShow = {
                do {
                    try ui.setSession(next)
                    if returnBeforeCommit {
                        try ui.setSession(first)
                    }
                } catch {
                    XCTFail(error.localizedDescription)
                }
            }
            ui.delegate = observer
            XCTAssertThrowsError(try ui.switchView(to: .workspace, for: first, fullscreen: true, animated: false))
            let selected = returnBeforeCommit ? first : next
            XCTAssertTrue(ui.session === selected)
            XCTAssertFalse(ui.state.isInputBarCollapsed)
            XCTAssertEqual(selected.uiBinding?.isChatPanelVisible, true)
            XCTAssertNotNil(ui.workspace.liveReport(session: selected))
        }
    }

    func testCollapsingInputBarKeepsWorkspaceUntilItsOwnButtonClosesIt() async throws {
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
        ui.viewController.decisionCardController = AppAgentDecisionCardController()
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

        controller.inputBarDidRequestCollapse(controller.inputBar)
        XCTAssertTrue(ui.state.isInputBarCollapsed)
        XCTAssertTrue(ui.state.isWorkspaceExpanded)
        XCTAssertTrue(container.currentChild === page)
        XCTAssertNotNil(workspace.liveReport(session: session))
        XCTAssertTrue(session.workspace.isShown)
        XCTAssertEqual(session.uiBinding?.isWorkspaceVisible, true)
        XCTAssertEqual(session.uiBinding?.isChatPanelVisible, false)

        let center = NotificationCenter.default
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        defer {
            if !controller.isApplicationActive {
                center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
        }
        let turn = session.addUserMessage("Refresh the workspace")
        let run = UUID()
        session.openTurnRecord(turnID: turn, modelRef: nil, runID: run)
        try AIAgentTurnRecord.$executingRunID.withValue(run) {
            try session.updateWorkspace { data in
                data.h5.files["index.html"] = "<main>new workspace result</main>"
            }
        }
        session.closeTurnRecord(turnID: turn, outcome: .answered, runID: run)
        XCTAssertEqual(session.selectedWorkspaceRunID, run)
        workspace.activityDidChange()
        XCTAssertTrue(container.currentChild === page)
        XCTAssertFalse(workspace.hasVisibleSessionContent(session: session))
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(container.currentChild === page)
        XCTAssertTrue(page.isBound(to: session))
        XCTAssertTrue(ui.state.isInputBarCollapsed)

        let toggle = try XCTUnwrap(page.view.subviews.compactMap { view in
            view as? AppAgentPageToggleButton
        }.first)
        try invokeRegisteredAction(toggle)
        XCTAssertTrue(ui.state.isInputBarCollapsed)
        XCTAssertFalse(ui.state.isWorkspaceExpanded)
        XCTAssertTrue(container.view.isHidden)
        XCTAssertNil(workspace.liveReport(session: session))
        XCTAssertEqual(session.uiBinding?.isForeground, false)

        ui.setDisplayState(.expanded, animated: false)
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertNil(container.currentChild)
        ui.setDisplayState(.collapsed, animated: false)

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
        XCTAssertEqual(registeredSlots(try XCTUnwrap(rawRegistry["workspace"] as? AppAgentWorkspaceTool)), [])
        let unrelatedFuture = await unrelated.createSession()
        let future = await agent.createSession()
        for session in [existing, future] {
            XCTAssertEqual(registeredSlots(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), ["canvas"])
            XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide,
                           AppAgentWorkspaceTool(hostGuide: guide).usageGuide)
            let offered = await LLMExecutor(session: session).availableTools(session: session)
            XCTAssertEqual(registeredSlots(try XCTUnwrap(offered.first { tool in
                tool.name == "workspace"
            } as? AppAgentWorkspaceTool)), ["canvas"])
            let output = try await XCTUnwrap(session.tool(AppAgentWorkspaceTool.self)).execute(arguments: [
                "op": .string("show_layer"), "target": .string("canvas")
            ], session: session)
            guard case .json = output else {
                return XCTFail(output.stringValue)
            }
            XCTAssertTrue(session.workspace.slots["canvas"]?.isShown == true)
        }
        for session in [unrelatedSession, unrelatedFuture] {
            await session.reinstallTools(replacing: ["workspace"])
            let tool = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
            XCTAssertEqual(registeredSlots(tool), [])
            XCTAssertEqual(tool.usageGuide, AppAgentWorkspaceTool().usageGuide)
            let offered = await LLMExecutor(session: session).availableTools(session: session)
            XCTAssertEqual(registeredSlots(try XCTUnwrap(offered.first { tool in
                tool.name == "workspace"
            } as? AppAgentWorkspaceTool)), [])
            let rejected = try await tool.execute(arguments: [
                "op": .string("show_layer"), "target": .string("canvas")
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
        XCTAssertEqual(registeredSlots(try XCTUnwrap(unrelatedSession.tool(AppAgentWorkspaceTool.self))), ["gallery"])
        await unrelated.registerBuiltInTools()
        await existing.reinstallTools(replacing: ["workspace"])
        XCTAssertEqual(registeredSlots(try XCTUnwrap(existing.tool(AppAgentWorkspaceTool.self))), ["canvas"])
        try await agent.sessionManager.saveSession(future)
        try await agent.archiveSession(future.id)
        let restored = try await agent.sessionManager.restoreArchivedSession(future.id)
        XCTAssertEqual(registeredSlots(try XCTUnwrap(restored.tool(AppAgentWorkspaceTool.self))), ["canvas"])
        workspace.configure(host: nil)
        await workspace.installTools(for: agent)
        XCTAssertEqual(registeredSlots(try XCTUnwrap(existing.tool(AppAgentWorkspaceTool.self))), [])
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
                XCTAssertEqual(registeredSlots(installed), ["canvas"])
                XCTAssertEqual(installed.usageGuide, registered.usageGuide)
                await session.reinstallTools(replacing: replacing)
                let reinstalled = try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))
                XCTAssertEqual(registeredSlots(reinstalled), ["canvas"])
                XCTAssertEqual(reinstalled.usageGuide, registered.usageGuide)
                let offered = await LLMExecutor(session: session).availableTools(session: session)
                let requestTool = try XCTUnwrap(offered.first { tool in
                    tool.name == "workspace"
                } as? AppAgentWorkspaceTool)
                XCTAssertEqual(registeredSlots(requestTool), ["canvas"])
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
        XCTAssertEqual(registeredSlots(tool), ["gallery"])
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
        XCTAssertEqual(registeredSlots(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), ["canvas"])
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
            XCTAssertEqual(registeredSlots(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), ["gallery"])
            XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)
            let offered = await LLMExecutor(session: session).availableTools(session: session)
            XCTAssertEqual(offered.first { tool in
                tool.name == "workspace"
            }?.usageGuide, registered.usageGuide)
        }
        try await agent.sessionManager.saveSession(future)
        try await agent.archiveSession(future.id)
        let restored = try await agent.sessionManager.restoreArchivedSession(future.id)
        XCTAssertEqual(registeredSlots(try XCTUnwrap(restored.tool(AppAgentWorkspaceTool.self))), ["gallery"])
        XCTAssertEqual(restored.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)
        workspace.configure(host: nil)
        await workspace.installTools(for: agent)
        XCTAssertEqual(registeredSlots(try XCTUnwrap(session.tool(AppAgentWorkspaceTool.self))), [])
        XCTAssertEqual(session.tool(AppAgentWorkspaceTool.self)?.usageGuide, registered.usageGuide)
        XCTAssertFalse(workspace.hasHostUIBinding(sessionId: session.id))
        XCTAssertEqual(host.makeCount, 0)
        assertNoLazyControllers(workspace)
        let rawRegistry = await agent.toolCentral.resolveTools()
        let defaultTool = try XCTUnwrap(rawRegistry["workspace"] as? AppAgentWorkspaceTool)
        XCTAssertEqual(registeredSlots(defaultTool), [])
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

    func testNativeFloatingPressPreservesHitAreaAndNeighbors() throws {
        var data = SessionWorkspace()
        let json = """
        [{"type":"floating","id":"zoom","material":"solid","buttons":[
            {
                "icon":"plus","text":"Zoom","action":"map.zoom"
            },
            {
                "icon":"minus","action":"map.out"
            }
        ]}]
        """
        data.layout = try JSONDecoder().decode([WorkspaceLayoutElement].self, from: Data(json.utf8))
        let layout = WorkspaceCanvasLayout()
        let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        var actions: [String] = []
        layout.configure(canvas: canvas, data: data, views: [:], save: { _, _ in
        }, action: {
            actions.append($0.action)
        })
        defer {
            layout.reset()
        }
        canvas.layoutIfNeeded()
        let group = try XCTUnwrap(canvas.subviews.first)
        let stack = try XCTUnwrap(group.subviews.last as? UIStackView)
        let first = try XCTUnwrap(stack.arrangedSubviews.first as? UIButton)
        let second = try XCTUnwrap(stack.arrangedSubviews.last as? UIButton)
        let frame = first.frame
        XCTAssertGreaterThanOrEqual(frame.height, 46)
        first.isHighlighted = true
        XCTAssertEqual(try XCTUnwrap(first.imageView).alpha, 0.84, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(first.titleLabel).alpha, 0.84, accuracy: 0.001)
        XCTAssertEqual(first.backgroundColor?.cgColor.alpha ?? 0, 0)
        XCTAssertEqual(first.frame, frame)
        XCTAssertEqual(group.alpha, 1)
        XCTAssertEqual(second.imageView?.alpha, 1)
        first.isHighlighted = false
        XCTAssertEqual(first.imageView?.alpha, 1)
        XCTAssertEqual(first.titleLabel?.alpha, 1)
        XCTAssertTrue(actions.isEmpty)
        first.sendActions(for: .touchUpInside)
        XCTAssertEqual(actions, ["map.zoom"])
    }

    func testSheetWithImplicitIDUsesItsOwnSavedDetent() async throws {
        var data = SessionWorkspace()
        let json = #"[{"type":"sheet","slot":"aa_h5","detents":[0.25,0.75],"follow":false},{"type":"fill","slot":"front","layer":20}]"#
        data.layout = try JSONDecoder().decode([WorkspaceLayoutElement].self, from: Data(json.utf8))
        data.h5.state = ["detent": "0.75"]
        data.local["sheet:aa_h5"] = ["detent": "0.25"]
        let layout = WorkspaceCanvasLayout()
        let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        var saved: [String: Double] = [:]
        let base = UIView(), front = UIView(), page = UIView()
        layout.configure(canvas: canvas, data: data, views: ["aa_h5": page, "base": base, "front": front],
                         save: { saved[$0] = $1 }, action: { _ in })
        defer { layout.reset() }
        let position = try XCTUnwrap(layout.sheetPosition(over: base))
        XCTAssertEqual(position.top, 600, accuracy: 1)
        XCTAssertFalse(position.allowsFollowing)
        XCTAssertNil(layout.sheetPosition(over: front))
        XCTAssertNil(layout.sheetPosition(over: page))
        let drag = try XCTUnwrap(canvas.subviews.compactMap { $0 as? BODragScrollView }.first)
        var events: [Bool] = []
        layout.onSheetTarget = { events.append($0) }
        drag.eventDelegate?.dragScrollView(drag, didChangeDisplayHeight: 310)
        XCTAssertEqual(layout.sheetPosition(over: base)?.top, 600)
        drag.eventDelegate?.dragScrollView(drag, willMoveToDisplayHeight: 600, reason: .dragRelease)
        XCTAssertEqual(layout.sheetPosition(over: base)?.top, 200)
        XCTAssertEqual(events, [true])
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(saved, ["sheet:aa_h5":0.75])
        drag.eventDelegate?.dragScrollView(drag, didBecomeIdleAtDisplayHeight: 600)
        XCTAssertEqual(events, [true])
        drag.eventDelegate?.dragScrollView(drag, willMoveToDisplayHeight: 200, reason: .programmatic)
        drag.eventDelegate?.dragScrollView(drag, didBecomeIdleAtDisplayHeight: 600)
        XCTAssertEqual(layout.sheetPosition(over: base)?.top, 200)
        XCTAssertEqual(events, [true, false, false])
    }

    func testMultipleNativeMountsShareInputAndDetachTogether() async throws {
        let agent = agent()
        let session = await agent.createSession()
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow())
        let host = WorkspaceExtensionSpy()
        host.slots = [.init(name: "canvas", summary: "View", commands: ["read":"Echo"])]
        ui.workspace.configure(host: host)
        defer { ui.hide(); ui.workspace.tearDown() }
        let layout = """
        [{"slot":"first","type":"fill"},{"type":"sheet","id":"panel","slot":"second","detents":[0.5]},
         {"type":"floating","id":"zoom","anchor":"panel","buttons":[{"icon":"plus","action":"first.read"}]}]
        """
        try session.updateWorkspace {
            $0.isShown = true
            $0.slots = ["first": .init(isShown: true), "second": .init(isShown: true)]
            $0.slotTypes = ["first":"canvas", "second":"canvas"]
            $0.layout = try JSONDecoder().decode([WorkspaceLayoutElement].self, from: Data(layout.utf8))
        }
        ui.show()
        let first = try XCTUnwrap(ui.workspace.slotView(named:"first", forSession:session.id) as? WorkspaceSlotSpy)
        let second = try XCTUnwrap(ui.workspace.slotView(named:"second", forSession:session.id) as? WorkspaceSlotSpy)
        XCTAssertFalse(first === second)
        XCTAssertGreaterThan(first.view.bounds.height, second.view.bounds.height)
        XCTAssertGreaterThan(second.view.bounds.height, 0)
        let ctx = try XCTUnwrap(first.context)
        try ctx.updateState(shared:["id":"two"], local:["position":"4"])
        XCTAssertEqual(second.context?.shared["id"], "two")
        XCTAssertNil(second.context?.local["position"])
        ui.workspace.configure(host: nil)
        XCTAssertFalse(ctx.isCurrent)
        XCTAssertThrowsError(try ctx.updateState(shared:["id":"late"]))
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
        XCTAssertEqual(registeredSlots(AppAgentWorkspaceTool(slots: host.slots)), ["canvas"])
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
private final class WorkspaceExtensionSpy: AppAgentWorkspaceChangeHost {
    var prepared = 0

    func prepareWorkspaceChange(_ name: String, params: JSONValue, session: AISession) throws -> AppAgentWorkspaceChange {
        prepared += 1
        return AppAgentWorkspaceChange(title: "Review", details: name) { _ in
            XCTFail("A script must never approve its own request")
            return .error("unexpected")
        }
    }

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
private final class WorkspaceSlotSpy: AppAgentWorkspaceInteractiveSlot {
    private(set) var channel: AppAgentWorkspaceSlotChannel?

    func connect(_ channel: AppAgentWorkspaceSlotChannel) {
        self.channel = channel
    }

    func handleCommand(_ name: String, arguments: [String: JSONValue]) throws -> JSONValue {
        .object(arguments)
    }

    let view = UIView()
    private(set) var session: AISession?
    private(set) var bindCount = 0
    private(set) var lastContent: [String: String] = [:]
    private(set) var saveCount = 0
    private(set) var unbindCount = 0
    private(set) var disposeCount = 0
    var snapshot: UIImage?
    var onSnapshot: (() -> Void)?
    var isSnapshotReady = true
    private(set) var snapshotCount = 0
    private(set) var safeAreas: [UIEdgeInsets] = []
    private(set) var frameAtSafeArea: CGRect = .zero

    func safeAreaDidChange(_ insets: UIEdgeInsets) {
        safeAreas.append(insets)
        frameAtSafeArea = view.frame
    }

    var context: WorkspaceSlotContext?
    func bind(_ context: WorkspaceSlotContext) throws {
        self.context = context
        try bind(session: context.owner, content: context.content, state: context.local)
    }

    var failBinding = false

    func bind(session: AISession, content: [String: String], state: [String: String]) throws {
        if failBinding {
            throw AppAgentViewSwitchError.unavailable
        }
        bindCount += 1
        self.session = session
        lastContent = content
    }

    func saveInteractionState() -> [String: String]? {
        saveCount += 1
        return nil
    }

    var snapshotFails = false

    func snapshotImage() throws -> UIImage? {
        if snapshotFails {
            throw AppAgentWorkspaceH5Error.invalid("Snapshot failed")
        }
        snapshotCount += 1
        onSnapshot?()
        return snapshot
    }

    func unbind() {
        unbindCount += 1
        session = nil
    }

    func dispose() {
        disposeCount += 1
    }
}
@MainActor
private final class WorkspaceScreenshotGate: ToolExecutionGate {
    private(set) var checkCount = 0

    func rejection(for tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession) async -> String? {
        checkCount += 1
        return nil
    }
}
#endif
