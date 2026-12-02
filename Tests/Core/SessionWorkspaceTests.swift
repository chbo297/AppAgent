import XCTest
#if canImport(UIKit)
import UIKit
import WebKit
#endif
@testable import AppAgent

/// 面板档位和工作区数据属于会话：随会话落盘、进出废纸篓，超限整笔拒绝。
final class SessionWorkspaceTests: XCTestCase {
    private func agent(_ storage: any SessionStorage) -> AIAgent {
        AIAgent(id: "workspace", profile: .init(autoPersist: false, registerBuiltInTools: false),
                toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
                memoryStorage: InMemoryMemoryStorage(), sessionStorage: storage)
    }

    func testHeadlessSlotAPIsPersistAndIsolateSessionInstances() async throws {
        let storage = InMemorySessionStorage()
        let owner = agent(storage)
        let session = await owner.createSession()
        let other = AISession(id: session.id)
        XCTAssertEqual(session.slotContent(slot: "missing"), [:])
        XCTAssertEqual(session.slotState(slot: "missing"), [:])
        try await Task.detached {
            try session.updateSlotContent(["items": "one", "remove": "x"], slot: "canvas")
            try session.updateSlotContent(["remove": nil], slot: "canvas")
            try session.updateSlotState(["zoom": "12"], slot: "canvas")
            try session.updateH5State(["tab": "2"])
        }.value
        XCTAssertEqual(session.slotContent(slot: "canvas"), ["items": "one"])
        XCTAssertEqual(session.slotState(slot: "canvas"), ["zoom": "12"])
        XCTAssertEqual(other.slotContent(slot: "canvas"), [:], "Same id must not imply shared data")
        XCTAssertFalse(session.workspace.isShown)
        XCTAssertFalse(session.workspace.slots["canvas"]?.isShown ?? true)
        XCTAssertThrowsError(try session.updateSlotState(["x": "bad"], slot: "../invalid"))
        XCTAssertThrowsError(try session.updateH5State([
            "big": String(repeating: "a", count: SessionWorkspaceLimits.maximumStateBytes + 1)
        ]))
        for _ in 0..<100 {
            if try await storage.load(id: session.id)?.workspace == session.workspace {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let saved = try await storage.load(id: session.id)
        XCTAssertEqual(saved?.workspace, session.workspace, "No UI installation or manual save needed")
        let restarted = agent(storage)
        try await restarted.restoreAll()
        XCTAssertEqual(restarted.session(id: session.id)?.workspace, session.workspace)
    }

    func testInterfaceSaveRetriesLatestSnapshotAndCapturesUpdatesDuringSaving() async throws {
        // 分别锁住“只靠重试恢复”和“saving 期间新写另排保存”，避免两者互相掩盖回归。
        for updateDuringSave in [false, true] {
            let began = expectation(description: "first save began")
            let saved = expectation(description: "latest state saved")
            let storage = WorkspaceRetryStorage(began: began, saved: saved)
            let owner = agent(storage)
            let session = await owner.createSession()
            try session.updateSlotContent(["items": "old"], slot: "canvas")
            await fulfillment(of: [began], timeout: 2)
            XCTAssertFalse(session.interfaceSavePending, "Clear queue flag before saving")
            if updateDuringSave {
                try session.updateSlotContent(["items": "new"], slot: "canvas")
                try session.updateSlotState(["zoom": "13"], slot: "canvas")
                try await Task.sleep(nanoseconds: 400_000_000)
            }
            await storage.releaseFirstSave()
            await fulfillment(of: [saved], timeout: 3)
            try await Task.sleep(nanoseconds: 400_000_000)
            let attempts = await storage.attempts
            XCTAssertEqual(attempts.count, updateDuringSave ? 3 : 2)
            XCTAssertEqual(attempts.first?.workspace?.slots["canvas"]?.content["items"], "old")
            XCTAssertEqual(attempts.last?.workspace, session.workspace, "Retry takes latest snapshot")
        }
    }

    func testRestoreRejectsInvalidWorkspaceButRetainsChat() async throws {
        let storage = InMemorySessionStorage()
        let invalidWorkspaces = [
            SessionWorkspace(h5: .init(files: ["../escape.js": "bad"])),
            SessionWorkspace(slots: ["a": .init(isShown: true), "b": .init(isShown: true)]),
            SessionWorkspace(slots: ["a": .init(content: [
                "x": String(repeating: "a", count: SessionWorkspaceLimits.maximumSlotContentBytes)
            ])])
        ]
        for (index, workspace) in invalidWorkspaces.enumerated() {
            try await storage.save(session: SessionSnapshot(
                id: "invalid-\(index)", title: "Keep chat", createdAt: Date(), updatedAt: Date(),
                messages: [.init(role: .user, content: [.text("keep chat")])],
                ownerAgentID: "workspace", workspace: workspace
            ))
        }
        let owner = agent(storage)
        try await owner.restoreAll()
        XCTAssertEqual(owner.allSessions.count, invalidWorkspaces.count)
        for session in owner.allSessions {
            XCTAssertEqual(session.title, "Keep chat")
            XCTAssertEqual(session.messages.first?.text, "keep chat")
            XCTAssertEqual(session.workspace, SessionWorkspace())
        }
    }

    func testPanelAndWorkspaceSurviveRestartAndTrash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let first = agent(FileSessionStorage(directory: root))
        let session = await first.createSession(title: "Demo")
        session.setChatPanel(.full)
        try session.updateWorkspace { workspace in
            workspace.isShown = true
            workspace.h5.files["index.html"] = "<p>hi</p>"
            workspace.h5.state["tab"] = "2"
            workspace.slots["map"] = SessionWorkspace.Slot(
                isShown: true, content: ["items": "business data"], state: ["camera": "{\"zoom\":12.5}"]
            )
        }
        try await first.sessionManager.saveSession(session)
        try await first.deleteSession(session.id)
        let restarted = agent(FileSessionStorage(directory: root))
        try await restarted.restoreAll()
        let restored = try await restarted.sessionManager.restoreArchivedSession(session.id)
        XCTAssertEqual(restored.chatPanel, .full)
        XCTAssertEqual(restored.workspace, session.workspace)
        XCTAssertEqual(restored.workspace.slots["map"]?.state["camera"], "{\"zoom\":12.5}")
        XCTAssertEqual(restored.workspace.slots["map"]?.content, ["items": "business data"])
    }

    func testOversizedOrInvalidChangeIsRejectedWhole() async throws {
        let session = await agent(InMemorySessionStorage()).createSession(title: "Limits")
        try session.updateWorkspace { workspace in
            workspace.h5.files["index.html"] = "ok"
        }
        XCTAssertThrowsError(try session.updateWorkspace { workspace in
            workspace.title = "changed"
            workspace.h5.files["../escape.js"] = "x"
        })
        XCTAssertThrowsError(try session.updateWorkspace { workspace in
            workspace.h5.state["big"] = String(repeating: "a", count: SessionWorkspaceLimits.maximumStateBytes + 1)
        })
        XCTAssertThrowsError(try session.updateWorkspace { workspace in
            workspace.slots["map"] = SessionWorkspace.Slot(isShown: true)
            workspace.slots["chart"] = SessionWorkspace.Slot(isShown: true)
        })
        XCTAssertEqual(session.workspace.title, "")
        XCTAssertTrue(session.workspace.slots.isEmpty)
        XCTAssertEqual(session.workspace.h5.files, ["index.html": "ok"])
        XCTAssertTrue(session.workspace.h5.state.isEmpty)
    }

    func testHiddenH5WithoutShownSlotHasNoContent() {
        var workspace = SessionWorkspace(isShown: true, h5: SessionWorkspace.H5(files: ["index.html": "<p>hi</p>"]))
        XCTAssertTrue(workspace.hasContent)
        workspace.h5.isShown = false
        XCTAssertFalse(workspace.hasContent)
        workspace.slots["map"] = SessionWorkspace.Slot(isShown: true)
        XCTAssertTrue(workspace.hasContent)
    }

    func testSlotContentAndStateHaveIndependentTwoMiBBudgets() throws {
        let session = AISession(id: "slot-budgets")
        XCTAssertEqual(SessionWorkspace.Slot().content, [:])
        XCTAssertEqual(SessionWorkspace.Slot().state, [:])
        let limit = 2_097_152
        try session.updateWorkspace { workspace in
            workspace.slots["canvas"] = .init(
                content: ["x": String(repeating: "a", count: limit - 1)],
                state: ["x": String(repeating: "b", count: limit - 1)]
            )
        }
        let accepted = session.workspace
        for content in [true, false] {
            XCTAssertThrowsError(try session.updateWorkspace { workspace in
                workspace.title = "rejected"
                if content {
                    workspace.slots["canvas"]?.content["x"] = String(repeating: "a", count: limit)
                } else {
                    workspace.slots["canvas"]?.state["x"] = String(repeating: "b", count: limit)
                }
            })
            XCTAssertEqual(session.workspace, accepted)
        }
        let data = try JSONEncoder().encode(accepted)
        XCTAssertEqual(try JSONDecoder().decode(SessionWorkspace.self, from: data), accepted)
    }

    func testChatPanelOperationOnlyChangesSessionData() async throws {
        let session = await agent(InMemorySessionStorage()).createSession(title: "Panel")
        XCTAssertEqual(session.chatPanel, .half)
        let output = try await SessionTool().execute(
            arguments: ["op": .string("chat_panel"), "state": .string("collapsed")], session: session
        )
        XCTAssertEqual(session.chatPanel, .collapsed)
        if case .error(let message) = output {
            XCTFail(message)
        }
        let rejected = try await SessionTool().execute(
            arguments: ["op": .string("chat_panel"), "state": .string("expanded")], session: session
        )
        guard case .error = rejected else {
            return XCTFail("bad state should be rejected")
        }
        XCTAssertEqual(session.chatPanel, .collapsed)
    }

    /// 四个绑定状态各自独立：对话面板收成小球、只剩工作区展开也算前台；App 不 active 或界面隐藏都不算。
    /// 别的界面绑定着时，只有前台界面能接管；解除只清自己写的那份。
    func testUIBindingStatesStayIndependentAndOwnedByWriter() {
        let session = AISession(id: "binding")
        XCTAssertNil(session.uiBinding)

        let ballWithWorkspace = SessionUIBinding(isUIVisible: true, isChatPanelExpanded: false,
                                                 isWorkspaceExpanded: true, isApplicationActive: true)
        XCTAssertFalse(ballWithWorkspace.isChatPanelVisible)
        XCTAssertTrue(ballWithWorkspace.isWorkspaceVisible)
        XCTAssertTrue(ballWithWorkspace.isForeground)

        var inactive = ballWithWorkspace
        inactive.isApplicationActive = false
        XCTAssertFalse(inactive.isForeground)
        var hidden = ballWithWorkspace
        hidden.isUIVisible = false
        XCTAssertFalse(hidden.isForeground, "Hidden UI keeps the binding but nothing is on screen")
        var ballOnly = ballWithWorkspace
        ballOnly.isWorkspaceExpanded = false
        XCTAssertFalse(ballOnly.isForeground)

        let first = ObjectIdentifier(SessionWorkspaceTests.self)
        let second = ObjectIdentifier(AISession.self)
        session.setUIBinding(ballWithWorkspace, owner: first, takesOver: false)
        XCTAssertEqual(session.uiBinding, ballWithWorkspace)
        session.setUIBinding(hidden, owner: second, takesOver: false)
        XCTAssertEqual(session.uiBinding, ballWithWorkspace, "A background UI cannot overwrite another UI's binding")
        session.clearUIBinding(owner: second)
        XCTAssertEqual(session.uiBinding, ballWithWorkspace)
        session.setUIBinding(hidden, owner: second, takesOver: true)
        XCTAssertEqual(session.uiBinding, hidden)
        session.clearUIBinding(owner: second)
        XCTAssertNil(session.uiBinding)
    }
}

private actor WorkspaceRetryStorage: SessionStorage {
    let began: XCTestExpectation
    let saved: XCTestExpectation
    private var firstSave: CheckedContinuation<Void, Never>?
    private(set) var attempts: [SessionSnapshot] = []

    init(began: XCTestExpectation, saved: XCTestExpectation) {
        self.began = began
        self.saved = saved
    }

    func save(session: SessionSnapshot) async throws {
        attempts.append(session)
        if attempts.count == 1 {
            await withCheckedContinuation { continuation in
                firstSave = continuation
                began.fulfill()
            }
            throw CocoaError(.fileWriteUnknown)
        }
        if attempts.count == 2 {
            saved.fulfill()
        }
    }

    func releaseFirstSave() {
        firstSave?.resume()
        firstSave = nil
    }

    func load(id: String) async throws -> SessionSnapshot? {
        attempts.last
    }

    func loadAll() async throws -> [SessionSnapshot] {
        []
    }

    func delete(id: String) async throws {
    }
}

#if canImport(UIKit)
extension SessionWorkspaceTests {
    @MainActor
    func testSlotAPIsAndPageBindBothDictionariesWithoutH5Reload() async throws {
        let agent = agent(InMemorySessionStorage())
        let session = await agent.createSession()
        let background = await agent.createSession()
        let controller = AppAgentViewController()
        controller.agent = agent
        let host = WorkspaceSlotSpy()
        let workspace = AgentWorkspaceUI(chatViewController: controller)
        workspace.configure(host: host)
        defer {
            workspace.tearDown()
        }
        try session.updateSlotContent(["items": "one"], slot: "canvas")
        try session.updateSlotState(["zoom": "12"], slot: "canvas")
        try background.updateSlotContent(["items": "background"], slot: "canvas")
        XCTAssertEqual(session.slotContent(slot: "canvas"), ["items": "one"])
        XCTAssertEqual(session.slotState(slot: "canvas"), ["zoom": "12"])
        XCTAssertEqual(background.slotContent(slot: "canvas"), ["items": "background"])
        XCTAssertEqual(session.slotContent(slot: "missing"), [:])
        try session.updateWorkspace { data in
            data.h5.files["index.html"] = "<p>content</p>"
            data.slots["canvas"]?.isShown = true
        }
        let page = AppAgentWorkspacePageVC()
        page.workspace = workspace
        defer {
            page.releaseResources()
        }
        try page.render(session: session)
        XCTAssertEqual(host.binds, 1)
        XCTAssertTrue(host.session === session)
        XCTAssertEqual(host.content, ["items": "one"])
        XCTAssertEqual(host.state, ["zoom": "12"])
        let webView = try XCTUnwrap(page.view.subviews.flatMap(\.subviews).first { view in
            view is WKWebView
        })
        try session.updateSlotContent(["items": "two"], slot: "canvas")
        try page.render(session: session)
        XCTAssertEqual(host.binds, 2)
        XCTAssertEqual(host.content, ["items": "two"])
        XCTAssertTrue(webView.superview != nil, "Slot content must not replace the WebView")
        try session.updateH5State(["tab": "changed"])
        try page.render(session: session)
        XCTAssertEqual(host.binds, 2, "H5 state must not rebind the slot")
        try session.updateSlotContent(["items": nil], slot: "canvas")
        XCTAssertEqual(session.slotContent(slot: "canvas"), [:])
        XCTAssertEqual(session.slotState(slot: "canvas"), ["zoom": "12"])
    }
}

@MainActor
private final class WorkspaceSlotSpy: AppAgentWorkspaceHost, AppAgentWorkspaceSlotView {
    let view = UIView()
    var binds = 0
    weak var session: AISession?
    var content: [String: String] = [:]
    var state: [String: String] = [:]

    func workspaceIsEnabled() -> Bool {
        true
    }

    var workspaceSlots: [AppAgentWorkspaceSlot] {
        [AppAgentWorkspaceSlot(name: "canvas", summary: "Native test canvas")]
    }

    func makeWorkspaceSlotView(named name: String) throws -> any AppAgentWorkspaceSlotView {
        self
    }

    func bind(session: AISession, content: [String: String], state: [String: String]) throws {
        binds += 1
        self.session = session
        self.content = content
        self.state = state
    }

    func unbind() {
        session = nil
    }

    func dispose() {
    }
}
#endif
