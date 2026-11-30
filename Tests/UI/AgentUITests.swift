#if canImport(UIKit)
import XCTest
import UIKit
@testable import AppAgent

@MainActor
final class AgentUITests: XCTestCase {
    private func makeAgent(storage: any SessionStorage = InMemorySessionStorage()) -> AIAgent {
        AIAgent(
            id: UUID().uuidString,
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            toolCentral: ToolCentral(),
            providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: storage,
            sessionSelectionStore: AgentUITestSelectionStore()
        )
    }

    private func makeUI(
        agent: AIAgent, session: AISession, showMode: AgentUI.ShowMode = .expanded,
        presenter: AppAgentDecisionPresenter = AppAgentDecisionPresenter()
    ) -> AgentUI {
        let ui = AgentUI(
            agent: agent, session: session,
            window: AgentUITestWindow(),
            showMode: showMode
        )
        // Hidden construction cannot attach a presenter; keep these tests out of the shared registry.
        ui.viewController.decisionPresenter = presenter
        return ui
    }

    private func dispose(_ ui: AgentUI) {
        ui.hide()
        ui.workspace.tearDown()
    }

    // A main-queue turn drains SessionUIState callbacks; yields let Core actors make progress.
    // No wall-clock sleeps, simulator, provider requests or unbounded polling.
    private func advanceTasks() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        await Task.yield()
    }

    private func eventually(
        _ message: String, file: StaticString = #filePath, line: UInt = #line,
        until predicate: () -> Bool
    ) async -> Bool {
        for _ in 0..<200 {
            if predicate() {
                return true
            }
            await advanceTasks()
        }
        XCTFail(message, file: file, line: line)
        return false
    }

    private func drainTasks() async {
        for _ in 0..<8 {
            await advanceTasks()
        }
    }

    func testHiddenModeAndSessionChangesNeverRevealUI() async throws {
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession()
        let ui = makeUI(agent: agent, session: first, showMode: .collapsed)
        defer {
            dispose(ui)
        }
        XCTAssertTrue(ui.agent === agent)
        XCTAssertTrue(ui.session === first)
        XCTAssertFalse(ui.isVisible)
        XCTAssertEqual(ui.showMode, .collapsed)
        XCTAssertNil(agent.activateSessionHandler)

        ui.setShowMode(.expanded, animated: false)
        try ui.setSession(second)
        second.setChatPanel(.full)
        second.uiState.appendStreamingText("hidden update")
        await drainTasks()
        XCTAssertTrue(ui.session === second)
        XCTAssertTrue(agent.lastSelectedSession === second)
        XCTAssertEqual(ui.showMode, .expanded)
        XCTAssertFalse(ui.isVisible)
        XCTAssertFalse(ui.state.isWindowVisible)
        XCTAssertTrue(ui.state.areas.isEmpty, "Hidden UI must not report even the ball as occluding")
        XCTAssertFalse(ui.viewController.allowsUIUpdates)
        XCTAssertNil(second.uiState.onChange)

        ui.show()
        XCTAssertTrue(ui.isVisible)
        XCTAssertFalse(ui.viewController.inputBar.isCollapsed)
        ui.hide()
        ui.setShowMode(.collapsed, animated: false)
        try ui.setSession(first)
        XCTAssertFalse(ui.isVisible)
        XCTAssertEqual(ui.showMode, .collapsed)
        ui.show()
        XCTAssertTrue(ui.viewController.inputBar.isCollapsed, "The stored hidden mode must survive first/next layout")
    }

    func testSetSessionRejectsForeignAndReplacedSameIDInstancesWithoutChangingBinding() async throws {
        let agent = makeAgent()
        let selected = try await agent.prepareInitialSession()
        let archived = await agent.createSession()
        let foreignAgent = makeAgent()
        let foreign = await foreignAgent.createSession()
        let ui = makeUI(agent: agent, session: selected)
        defer {
            dispose(ui)
        }
        let forged = AISession(id: selected.id, agentMask: selected.agentMask)
        for rejected in [foreign, forged] {
            XCTAssertThrowsError(try ui.setSession(rejected)) { error in
                XCTAssertTrue(error is AgentUIError)
            }
            XCTAssertTrue(ui.session === selected)
            XCTAssertTrue(agent.lastSelectedSession === selected)
        }

        try await agent.sessionManager.archiveSession(archived.id)
        XCTAssertThrowsError(try ui.setSession(archived))
        let restored = try await agent.sessionManager.restoreArchivedSession(archived.id)
        XCTAssertEqual(restored.id, archived.id)
        XCTAssertFalse(restored === archived)
        XCTAssertTrue(agent.sessionManager.isActive(restored))
        XCTAssertThrowsError(try ui.setSession(archived), "An active matching ID cannot revive the old instance")
        XCTAssertTrue(ui.session === selected)
        XCTAssertTrue(agent.lastSelectedSession === selected)
        try ui.setSession(restored)
        XCTAssertTrue(ui.session === restored)
        XCTAssertFalse(ui.isVisible)
    }

    func testBackgroundSessionAndHiddenUICreationDoNotStealCurrentBinding() async throws {
        let agent = makeAgent()
        let selected = try await agent.prepareInitialSession()
        let ui = makeUI(agent: agent, session: selected)
        ui.show()
        XCTAssertNotNil(agent.activateSessionHandler)
        let background = await agent.createSession(title: "Background")
        background.addUserMessage("Background data must not become the current conversation")
        XCTAssertTrue(agent.lastSelectedSession === selected)

        let hidden = makeUI(agent: agent, session: selected)
        defer {
            dispose(hidden)
            dispose(ui)
        }
        await drainTasks()
        XCTAssertTrue(ui.session === selected)
        XCTAssertTrue(AgentUI.foreground === ui)
        XCTAssertTrue(AgentWorkspaceUI.active === ui.workspace)
        XCTAssertFalse(hidden.isVisible)
        XCTAssertFalse(hidden.viewController.allowsUIUpdates)
        XCTAssertNotNil(selected.uiState.onChange, "Constructing another hidden UI must not detach the foreground observer")
        let activation = try XCTUnwrap(agent.activateSessionHandler)
        XCTAssertTrue(activation(background.id))
        guard await eventually("Existing foreground activation must still target the original UI", until: {
            ui.session === background
        }) else {
            return
        }
        XCTAssertTrue(hidden.session === selected)
        XCTAssertTrue(agent.lastSelectedSession === background)
        XCTAssertNil(selected.uiState.onChange)
        XCTAssertNotNil(background.uiState.onChange)
    }

    func testShowHideTransfersForegroundOwnershipAndInvalidatesOldActivation() async throws {
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession()
        let oldUI = makeUI(agent: agent, session: first)
        let newUI = makeUI(agent: agent, session: second)
        defer {
            dispose(oldUI)
            dispose(newUI)
        }
        oldUI.show()
        let oldActivation = try XCTUnwrap(agent.activateSessionHandler)
        // Admit work, then transfer ownership before its MainActor task executes.
        XCTAssertTrue(oldActivation(second.id))
        newUI.show()
        XCTAssertFalse(oldUI.isVisible)
        XCTAssertTrue(newUI.isVisible)
        XCTAssertTrue(AgentUI.foreground === newUI)
        XCTAssertTrue(AgentWorkspaceUI.active === newUI.workspace)
        XCTAssertNil(first.uiState.onChange)
        XCTAssertNotNil(second.uiState.onChange)
        XCTAssertFalse(oldActivation(first.id))

        oldUI.hide()
        newUI.show()
        let newActivation = try XCTUnwrap(agent.activateSessionHandler)
        XCTAssertTrue(newActivation(first.id))
        guard await eventually("New foreground UI must own activation", until: {
            newUI.session === first
        }) else {
            return
        }
        XCTAssertTrue(oldUI.session === first, "Previously admitted old work must not run after ownership changes")
        XCTAssertNotNil(first.uiState.onChange)
        XCTAssertNil(second.uiState.onChange)
        newUI.hide()
        XCTAssertNil(AgentUI.foreground)
        XCTAssertNil(AgentWorkspaceUI.active)
        XCTAssertNil(agent.activateSessionHandler)
        XCTAssertNil(first.uiState.onChange)
        XCTAssertFalse(newActivation(second.id))
    }

    func testCollapseReleasesDecisionPresentationButKeepsWaitingAndBackgroundWrites() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        let background = await agent.createSession()
        let presenter = AppAgentDecisionPresenter()
        let responders = DecisionResponderCentral()
        responders.register(presenter)
        session.decisionResponders = responders
        let ui = makeUI(agent: agent, session: session, presenter: presenter)
        defer {
            dispose(ui)
            presenter.settlePendingDecisions()
        }
        ui.show()
        var outcome: DecisionOutcome?
        let answer = Task { @MainActor in
            outcome = await session.requestDecision(.clarification(question: "Choose", choices: ["One", "Two"]))
        }
        defer {
            answer.cancel()
        }
        guard await eventually("Expanded UI must accept the decision", until: {
            ui.viewController.pendingDecisions[session.id]?.count == 1
        }) else {
            return
        }

        ui.setShowMode(.collapsed, animated: false)
        XCTAssertTrue(ui.isVisible, "Collapse is not hide")
        XCTAssertFalse(ui.viewController.allowsDecisionPresentation)
        XCTAssertFalse(ui.viewController.decisionPresenterAttached)
        XCTAssertTrue(ui.viewController.pendingDecisions.isEmpty)
        XCTAssertTrue(ui.viewController.chatPanelView.decisionCard.isHidden)
        XCTAssertNotNil(session.uiState.onChange, "Collapse retains data observation, unlike hide")
        XCTAssertFalse(ui.viewController.enqueueDecision(
            .clarification(question: "Not eligible", choices: []), sessionId: session.id,
            requestId: UUID(), complete: { _ in
                XCTFail("Collapsed UI cannot answer a rejected request")
            }
        ))

        let tool = AppAgentWorkspaceTool()
        for target in [session, background] {
            let output = try await tool.execute(arguments: [
                "op": .string("write"),
                "files": .object(["index.html": .string("<main>\(target.id)</main>")])
            ], session: target)
            guard case .json(let report) = output else {
                return XCTFail(output.stringValue)
            }
            XCTAssertEqual(report["onScreen"], .bool(false))
            XCTAssertEqual(target.workspace.h5.files["index.html"], "<main>\(target.id)</main>")
            XCTAssertFalse(ui.workspace.canAffectHostUI(session: target))
        }
        await drainTasks()
        XCTAssertNil(outcome, "Collapse must not settle or deny the user's pending decision")
        XCTAssertEqual(presenter.pendingCount, 1)
        XCTAssertEqual(session.uiState.pendingDecisionCount, 1)
        XCTAssertEqual(ui.showMode, .collapsed, "Background mutations cannot expand the UI")
        XCTAssertTrue(ui.session === session)

        ui.setShowMode(.expanded, animated: false)
        XCTAssertEqual(ui.viewController.pendingDecisions[session.id]?.count, 1)
        XCTAssertNil(outcome)
        answer.cancel()
        guard await eventually("Cancellation must release the decision wait", until: {
            outcome != nil && presenter.pendingCount == 0 && session.uiState.pendingDecisionCount == 0
        }) else {
            return
        }
        XCTAssertEqual(outcome, .answer(nil))
    }

    func testArchivingLastSessionRecoversWithoutStaleShowStealingForeground() async throws {
        let storage = AgentUITestGatedStorage()
        let agent = makeAgent(storage: storage)
        // Ordinary creation leaves restore pending, giving recovery a deterministic storage gate.
        let archived = await agent.createSession()
        let ui = makeUI(agent: agent, session: archived)
        let otherAgent = makeAgent()
        let otherSession = try await otherAgent.prepareInitialSession()
        let foreground = makeUI(agent: otherAgent, session: otherSession)
        defer {
            dispose(ui)
            dispose(foreground)
            Task {
                await storage.release.signal()
            }
        }
        try await agent.sessionManager.archiveSession(archived.id)
        guard await eventually("Archiving the last bound session must request Core recovery", until: {
            storage.loadStarted.wrappedValue
        }) else {
            return
        }
        XCTAssertFalse(ui.isVisible)
        XCTAssertTrue(agent.allSessions.isEmpty)
        ui.show()
        ui.hide() // Invalidate showWhenReady before any preparation can complete.
        foreground.show()
        await storage.release.signal()
        guard await eventually("Recovery must bind one fresh active session even while hidden", until: {
            guard let session = ui.session else {
                return false
            }
            return session !== archived && agent.sessionManager.isActive(session)
        }) else {
            return
        }
        await drainTasks()
        let recovered = try XCTUnwrap(ui.session)
        XCTAssertNotEqual(recovered.id, archived.id)
        XCTAssertEqual(agent.allSessions.count, 1)
        XCTAssertTrue(agent.lastSelectedSession === recovered)
        XCTAssertThrowsError(try ui.setSession(archived))
        XCTAssertFalse(ui.isVisible)
        XCTAssertTrue(ui.state.areas.isEmpty)
        XCTAssertNil(recovered.uiState.onChange)
        XCTAssertTrue(foreground.isVisible)
        XCTAssertTrue(AgentUI.foreground === foreground)
        XCTAssertTrue(AgentWorkspaceUI.active === foreground.workspace)
    }

    func testDeferredDeinitCleanupReleasesResourcesWithoutClearingNewOwnersBindings() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        var retired: AgentUI? = makeUI(agent: agent, session: session)
        let window = try XCTUnwrap(retired?.window)
        var controller: AppAgentViewController? = try XCTUnwrap(retired?.viewController)
        weak var weakUI = retired
        weak var weakWorkspace = retired?.workspace
        weak var weakController = controller
        retired?.show()
        let oldActivation = try XCTUnwrap(agent.activateSessionHandler)
        let replacement = makeUI(agent: agent, session: session)
        defer {
            dispose(replacement)
        }

        // No explicit hide/tearDown: release the owner and immediately acquire the same shared bindings.
        // AgentUI's deferred MainActor disposal must only retire resources that still belong to it.
        retired = nil
        replacement.show()
        guard await eventually("Released UI/workspace and window root must be cleaned up", until: {
            weakUI == nil && weakWorkspace == nil && window.isHidden && window.rootViewController == nil
        }) else {
            return
        }
        XCTAssertNil(controller?.uiOwner)
        XCTAssertEqual(controller?.allowsUIUpdates, false, "A retained internal VC cannot become standalone when its owner dies")
        XCTAssertFalse(oldActivation(session.id))
        XCTAssertTrue(replacement.isVisible)
        XCTAssertTrue(AgentUI.foreground === replacement)
        XCTAssertTrue(AgentWorkspaceUI.active === replacement.workspace)
        XCTAssertNotNil(session.uiState.onChange, "Old disposal must not clear the new owner's observer on the same session")
        let activation = try XCTUnwrap(
            agent.activateSessionHandler, "Old disposal must not clear the new owner's agent activation handler"
        )
        XCTAssertTrue(activation(session.id))
        controller = nil
        _ = await eventually("Retired controller must release once its external reference and window root are gone", until: {
            weakController == nil
        })
    }
}

private final class AgentUITestSelectionStore: SessionSelectionStore, @unchecked Sendable {
    private let selections = Locked<[String: String]>(wrappedValue: [:])

    func selectedSessionID(agentID: String) -> String? {
        selections.wrappedValue[agentID]
    }

    func record(sessionID: String, agentID: String) {
        selections.mutate {
            $0[agentID] = sessionID
        }
    }
}

private actor AgentUITestGatedStorage: SessionStorage {
    nonisolated let loadStarted = Locked(wrappedValue: false)
    let release = ReadySignal()
    private let backing = InMemorySessionStorage()

    func save(session: SessionSnapshot) async throws {
        try await backing.save(session: session)
    }

    func load(id: String) async throws -> SessionSnapshot? {
        try await backing.load(id: id)
    }

    func loadAll() async throws -> [SessionSnapshot] {
        loadStarted.wrappedValue = true
        await release.wait()
        return try await backing.loadAll()
    }

    func delete(id: String) async throws {
        try await backing.delete(id: id)
    }

    func archive(session: SessionSnapshot) async throws {
        try await backing.archive(session: session)
    }
}
#endif
