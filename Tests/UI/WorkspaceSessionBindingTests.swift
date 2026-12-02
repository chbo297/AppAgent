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

    func testOpeningHostPageWaitsForReceiptAndPreservesChatDetent() async throws {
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
        let ui = AgentUI(agent: agent, session: session, window: AgentUITestWindow(), showMode: .collapsed)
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
        ui.setShowMode(.expanded, animated: false)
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
        XCTAssertEqual(ui.showMode, .collapsed)
        XCTAssertEqual(session.chatPanel, .half)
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
        ui.viewController.decisionPresenter = AppAgentDecisionPresenter()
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
}

@MainActor
private final class WorkspaceActionHost: AppAgentWorkspaceHost {
    var calls: [String] = []
    var lastParams: JSONValue?
    var pending: CheckedContinuation<Tool.Output, Never>?

    func workspaceIsEnabled() -> Bool {
        true
    }

    func workspaceCanPerformPageAction(_ name: String) -> Bool {
        true
    }

    func workspacePageActionHidesWorkspace(_ name: String) -> Bool {
        name == "refused" || name == "open"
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
