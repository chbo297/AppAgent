#if canImport(UIKit)
import XCTest
import UIKit
@testable import AppAgent

@MainActor
final class AgentUITests: XCTestCase {
    func testCommandRepliesSynchronouslyAndRejectsBackgroundDelivery() async {
        let command = "test.echoDate"
        AgentUICommandChannel.shared.register(command) { arguments in
            ["code": arguments["date"] is Date ? "ok" : "missing_date"]
        }
        XCTAssertEqual(Self.postCommand(command), "ok")
        let backgroundCode = await Task.detached {
            Self.postCommand(command)
        }.value
        XCTAssertEqual(backgroundCode, "main_thread_required")
    }

    private nonisolated static func postCommand(_ command: String) -> String? {
        let id = UUID().uuidString
        let reply = Locked<String?>(wrappedValue: nil)
        let center = NotificationCenter.default
        let observer = center.addObserver(forName: AgentUICommandChannel.result, object: nil, queue: nil) { note in
            guard note.userInfo?["requestID"] as? String == id else {
                return
            }
            reply.wrappedValue = (note.userInfo?["result"] as? [String: Any])?["code"] as? String
        }
        defer {
            center.removeObserver(observer)
        }
        center.post(name: AgentUICommandChannel.request, object: nil, userInfo: [
            "requestID": id, "version": "1", "command": command, "arguments": ["date": Date()]
        ])
        return reply.wrappedValue
    }

    private func makeAgent(
        storage: any SessionStorage = InMemorySessionStorage(), gate: (any ToolExecutionGate)? = nil,
        permissions: (any ToolPermissionPolicy)? = nil
    ) -> AIAgent {
        AIAgent(
            id: UUID().uuidString,
            profile: .init(autoPersist: false, toolExecutionGate: gate, toolPermissionPolicy: permissions,
                           registerBuiltInTools: false),
            toolCentral: ToolCentral(),
            providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: storage,
            sessionSelectionStore: AgentUITestSelectionStore()
        )
    }

    private func makeUI(
        agent: AIAgent, session: AISession, displayState: AgentUI.DisplayState = .expanded,
        cardController: AppAgentDecisionCardController = AppAgentDecisionCardController()
    ) -> AgentUI {
        let ui = AgentUI(
            agent: agent, session: session,
            window: AgentUITestWindow(),
            displayState: displayState
        )
        // Hidden construction cannot attach a cardController; keep these tests out of the shared registry.
        ui.viewController.decisionCardController = cardController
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

    func testInactiveChatRebuildsFromLatestSessionOnActivation() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        let window = AgentUITestWindow()
        let ui = AgentUI(agent: agent, session: session, window: window, displayState: .expanded)
        ui.viewController.decisionCardController = AppAgentDecisionCardController()
        ui.show()
        defer { dispose(ui) }
        await drainTasks()
        let vc = ui.viewController
        window.sceneActivationState = .background
        for text in ["first", "latest"] {
            session.updateMessages([.assistant(text, turnID: 1)])
            session.uiState.notifyChange(SessionUIState.runEndedKey)
            await drainTasks()
            XCTAssertTrue(vc.chatMessages.isEmpty)
        }
        window.sceneActivationState = .foregroundActive
        XCTAssertEqual(vc.chatMessages.map(\.text), ["latest"])
        let id = vc.chatMessages.first?.id
        window.sceneActivationState = .foregroundActive
        XCTAssertEqual(vc.chatMessages.first?.id, id)
    }

    func testIndependentHostActionsQueueAcrossSceneWaitAndCanCancel() async throws {
        let agent = makeAgent()
        agent.profile.toolTimeout = 0.3
        let probe = HostUIProbe()
        try await agent.toolCentral.registerHost(HostToolSet(namespace: "product", displayName: "Product",
                                                            summary: "Actions", tools: [probe]))
        let session = try await agent.prepareInitialSession()
        let target = AgentUITestWindow()
        let ui = AgentUI(agent: agent, session: session, window: target, displayState: .collapsed)
        ui.show()
        defer { dispose(ui) }
        target.sceneActivationState = .background
        func submit(_ value: String) -> Task<String?, Never> {
            let action = ChatAction(toolName: "product_show", arguments: ["value": .string(value)],
                                    content: .init(title: value))
            return Task { await LLMExecutor.performChatAction(action, session: session) }
        }
        let first = submit("first")
        defer { first.cancel() }
        guard await eventually("First request must prepare", until: { !probe.prepared.wrappedValue.isEmpty }) else { return }
        let middle = submit("cancel")
        defer { middle.cancel() }
        for _ in 0..<200 {
            if await session.uiSubmissions.pendingWaiters == 1 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let last = submit("last")
        defer { last.cancel() }
        for _ in 0..<200 {
            if await session.uiSubmissions.pendingWaiters == 2 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let pending = await session.uiSubmissions.pendingWaiters
        XCTAssertEqual(pending, 2)
        middle.cancel()
        let failure = await middle.value
        XCTAssertNotNil(failure)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(probe.submitted.isEmpty)
        target.sceneActivationState = .foregroundActive
        let results = await [first.value, last.value]
        XCTAssertEqual(results, [nil, nil])
        XCTAssertEqual(probe.submitted, ["first", "last"])
    }

    func testHostToolWaitDoesNotUseWorkTimeoutAndBatchKeepsOriginalBinding() async throws {
        for rebind in [false, true] {
            let probe = HostUIProbe()
            let tools = ToolCentral()
            try await tools.registerHost(HostToolSet(namespace: "product", displayName: "Product",
                                                     summary: "Actions", tools: [probe]))
            let agent = AIAgent(id: UUID().uuidString,
                                profile: .init(toolTimeout: 0.25, autoPersist: false, registerBuiltInTools: false),
                                toolCentral: tools, providerCentral: ModelProviderCentral(),
                                memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage())
            let session = await agent.sessionManager.createSession(provider: HostUIProvider(), modelId: "test")
            let second = await agent.createSession(title: "B")
            let window = AgentUITestWindow()
            let ui = AgentUI(agent: agent, session: session, window: window, displayState: .collapsed)
            ui.viewController.decisionCardController = AppAgentDecisionCardController()
            ui.show()
            defer { session.cancel(); dispose(ui) }
            window.sceneActivationState = .background
            let released = expectation(description: "Release the assertion while waiting for UI")
            let ends = Locked(wrappedValue: 0)
            BackgroundActivity.installExpiring { _, _ in
                {
                    if ends.mutate({ $0 += 1; return $0 }) == 1 { released.fulfill() }
                }
            }
            defer { BackgroundActivity.install(nil) }
            let events = session.sendMessage("two actions")
            await fulfillment(of: [released], timeout: 8)
            XCTAssertTrue(session.isRunning)
            try await Task.sleep(nanoseconds: 350_000_000)
            XCTAssertEqual(probe.prepared.wrappedValue, ["first"])
            XCTAssertTrue(probe.submitted.isEmpty)
            if rebind {
                try ui.setSession(second)
                try ui.setSession(session)
            }
            window.sceneActivationState = .foregroundActive
            let finished = expectation(description: "Batch must terminate")
            let consumer = Task {
                var count = 0
                for await event in events {
                    if case .completed = event { count += 1 }
                    if case .error(let error) = event { XCTFail("\(error)") }
                }
                finished.fulfill()
                return count
            }
            defer { consumer.cancel() }
            await fulfillment(of: [finished], timeout: 8)
            guard !session.isRunning else { return }
            let terminals = await consumer.value
            XCTAssertEqual(terminals, 1)
            XCTAssertEqual(probe.submitted, rebind ? [] : ["first", "second"])
            XCTAssertEqual(probe.prepared.wrappedValue, rebind ? ["first"] : ["first", "second"])
            XCTAssertTrue(probe.scenes.allSatisfy { $0 == window.sceneIdentifier })
        }
    }

    func testOpenEntryCanNavigateAfterChangingPagesAndCollapsingTheSameSession() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host navigation requires an active application")
        }
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        session.addUserMessage("Open profile")
        let ui = makeUI(agent: agent, session: session)
        ui.show()
        defer { dispose(ui) }

        let provider = SuspendedEntryProvider()
        let tool = AppOpenEntryTool(provider: provider)
        let opening = Task { try await tool.execute(arguments: ["entryKey": .string("profile")], session: session) }
        defer {
            opening.cancel()
            provider.resumePreparation()
        }
        guard await eventually("The host must begin preparing the entry", until: { provider.isPreparing }) else { return }
        provider.visiblePage = "another page"
        ui.setDisplayState(.collapsed, animated: false)
        XCTAssertTrue(ui.session === session)
        XCTAssertEqual(session.uiBinding?.isChatPanelVisible, false)
        XCTAssertTrue(ui.isVisible)

        provider.resumePreparation()
        guard case .json(let receipt) = try await opening.value else {
            return XCTFail("Expected a navigation receipt")
        }
        XCTAssertEqual(receipt["submitted"], .bool(true))
        XCTAssertEqual(provider.visiblePage, "profile")
        XCTAssertEqual(provider.navigationCount, 1)
    }

    func testOpenEntryWaitsForItsSceneEvenWhenAnotherSceneIsActive() async throws {
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession(title: "B")
        for startsInactive in [true, false] {
            let target = AgentUITestWindow()
            let other = AgentUITestWindow()
            if startsInactive { target.sceneActivationState = .foregroundInactive }
            let ui = AgentUI(agent: agent, session: first, window: target, displayState: .collapsed)
            ui.viewController.decisionCardController = AppAgentDecisionCardController()
            ui.show()
            defer { dispose(ui) }

            let provider = SuspendedEntryProvider()
            let tool = AppOpenEntryTool(provider: provider)
            let opening = Task { try await tool.execute(arguments: ["entryKey": .string("profile")], session: first) }
            defer {
                opening.cancel()
                provider.resumePreparation()
            }
            guard await eventually("Preparation must start for the bound session during inactivity", until: {
                provider.isPreparing
            }) else { return }

            target.sceneActivationState = .background
            provider.resumePreparation()
            guard await eventually("Preparation should finish while the scene is in the background", until: {
                provider.preparedCount == 1
            }) else { return }

            XCTAssertTrue(ui.workspace.hasHostUIBinding(sessionId: first.id))
            XCTAssertFalse(ui.workspace.canAffectHostUI(sessionId: first.id))
            XCTAssertFalse(ui.workspace.hasVisibleSessionContent(session: first))
            XCTAssertEqual(first.uiBinding?.isSceneActive, false)
            XCTAssertTrue(second.messages.isEmpty)

            other.sceneActivationState = .foregroundActive
            await drainTasks()
            XCTAssertEqual(other.sceneActivationState, .foregroundActive)
            XCTAssertTrue(provider.submittedScenes.isEmpty)

            target.sceneActivationState = .foregroundActive
            guard await eventually("Only the target scene should release the command", until: {
                provider.navigationCount == 1
            }) else { return }
            guard case .json(let receipt) = try await opening.value else {
                return XCTFail("Expected submission receipt")
            }
            XCTAssertEqual(receipt["submitted"], .bool(true))
            XCTAssertEqual(receipt["completion"], .string("unconfirmed"))
            XCTAssertEqual(provider.preparedCount, 1)
            XCTAssertEqual(provider.submittedScenes, [target.sceneIdentifier])
            XCTAssertTrue(ui.workspace.canAffectHostUI(sessionId: first.id))
        }
    }

    func testAppActionWaitsForSceneAndDiscardsCancelledOrReboundUpdates() async throws {
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession(title: "B")
        let target = AgentUITestWindow()
        let ui = AgentUI(agent: agent, session: first, window: target, displayState: .collapsed)
        ui.viewController.decisionCardController = AppAgentDecisionCardController()
        ui.show()
        defer { dispose(ui) }

        for outcome in ["submit", "cancel", "rebind", "hide"] {
            target.sceneActivationState = .foregroundInactive
            try first.updateH5State(["action": nil])
            let provider = ActionPreparationProbe()
            let tool = AppActionTool(provider: provider)
            let task = Task { try await tool.execute(arguments: ["action": .string("show")], session: first) }
            // Keep failure paths bounded even if a lifecycle notification is missing.
            let finished = Locked<Bool>(wrappedValue: false)
            let completion = Task {
                let result = await task.result
                finished.wrappedValue = true
                return result
            }
            defer { task.cancel() }
            guard await eventually("Data preparation must finish in A while the scene waits", until: {
                first.workspace.h5.state["action"] == "show"
            }) else { return }
            await drainTasks()
            XCTAssertEqual(provider.displayCount, 0)
            XCTAssertNil(second.workspace.h5.state["action"])

            switch outcome {
            case "cancel":
                task.cancel()
            case "rebind":
                try ui.setSession(second)
                try ui.setSession(first)
            case "hide":
                ui.hide()
                XCTAssertFalse(ui.workspace.hasHostUIBinding(sessionId: first.id))
                ui.show()
            default:
                target.sceneActivationState = .foregroundActive
            }
            guard await eventually("The pending action should settle", until: { finished.wrappedValue }) else { return }
            let result = await completion.value
            switch outcome {
            case "submit":
                XCTAssertEqual(try result.get().stringValue, "displayed")
                XCTAssertEqual(provider.submittedScenes, [target.sceneIdentifier])
            case "cancel":
                XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
            default:
                XCTAssertTrue(try result.get().stringValue.contains("not_foreground"))
            }
            target.sceneActivationState = .foregroundActive
            await drainTasks()
            XCTAssertEqual(provider.preparationCount, 1)
            XCTAssertEqual(provider.displayCount, outcome == "submit" ? 1 : 0)
        }
    }

    func testOpenEntryRechecksHostPolicyAfterWaitingForScene() async throws {
        let gate = RuntimeActionGate()
        let agent = makeAgent(gate: gate)
        let session = try await agent.prepareInitialSession()
        let target = AgentUITestWindow()
        target.sceneActivationState = .foregroundInactive
        let ui = AgentUI(agent: agent, session: session, window: target, displayState: .collapsed)
        ui.show()
        defer { dispose(ui) }

        // A host preflight can admit the binding even while its scene is inactive.
        gate.preflight = { ui.workspace.hasHostUIBinding(sessionId: session.id) }
        defer { gate.preflight = nil }
        let provider = SuspendedEntryProvider()
        let tool = AppOpenEntryTool(provider: provider)
        let opening = Task { try await tool.execute(arguments: ["entryKey": .string("profile")], session: session) }
        defer {
            opening.cancel()
            provider.resumePreparation()
        }
        guard await eventually("Allowed preflight should reach preparation", until: { provider.isPreparing }) else { return }
        provider.resumePreparation()
        guard await eventually("Entry should finish preparation before scene activation", until: {
            provider.preparedCount == 1
        }) else { return }
        gate.rejectionReason = "Host policy changed during scene inactivity."
        target.sceneActivationState = .foregroundActive
        do {
            _ = try await opening.value
            XCTFail("The final authorization must reject the prepared action")
        } catch let rejection as ToolExecutionAccess.Rejection {
            XCTAssertEqual(rejection.reason, gate.rejectionReason)
        }
        XCTAssertTrue(provider.submittedScenes.isEmpty)
    }

    func testReopeningEntryChecksRevokedPermissionBeforeSubmitting() async throws {
        let gate = RuntimeActionGate()
        let agent = makeAgent(gate: gate, permissions: EntryPermissionPolicy())
        let provider = SuspendedEntryProvider()
        try await agent.toolCentral.registerHost(.init(
            namespace: "product", displayName: "Product", summary: "Product entries",
            tools: [AppOpenEntryTool(provider: provider)]
        ))
        let session = try await agent.prepareInitialSession()
        session.setPermissionGrant(.session, for: EntryPermissionPolicy.permission)
        defer { session.setPermissionGrant(.ask, for: EntryPermissionPolicy.permission) }

        let target = AgentUITestWindow()
        target.sceneActivationState = .foregroundInactive
        let ui = AgentUI(agent: agent, session: session, window: target, displayState: .collapsed)
        ui.show()
        defer { dispose(ui) }

        gate.preflight = { ui.workspace.hasHostUIBinding(sessionId: session.id) }
        gate.expectedOrigin = .host(namespace: "product")
        defer { gate.preflight = nil }
        let action = ChatAction(toolName: "product_open_entry", arguments: ["entryKey": .string("profile")],
                                content: .init(title: "Open profile"))
        let reopening = Task { await LLMExecutor.performChatAction(action, session: session) }
        defer {
            reopening.cancel()
            provider.resumePreparation()
        }
        guard await eventually("The namespaced action must reach preparation", until: { provider.isPreparing }) else { return }
        provider.resumePreparation()
        session.setPermissionGrant(.ask, for: EntryPermissionPolicy.permission)
        target.sceneActivationState = .foregroundActive
        let result = await reopening.value
        XCTAssertTrue(result?.contains("has been revoked") == true, result ?? "missing error")
        XCTAssertTrue(provider.submittedScenes.isEmpty)
        XCTAssertEqual(provider.preparedCount, 1)
    }

    func testAppActionLeavesBackgroundDataIntactAndDiscardsTheOldUIUpdate() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host UI actions require an active application")
        }
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession(title: "B")
        let ui = makeUI(agent: agent, session: first, displayState: .collapsed)
        ui.show()
        defer { dispose(ui) }

        let provider = ActionPreparationProbe()
        let tool = AppActionTool(provider: provider)
        let arguments: [String: JSONValue] = ["action": .string("show")]
        let firstOutput = try await tool.execute(arguments: arguments, session: first)
        XCTAssertEqual(firstOutput.stringValue, "displayed")
        XCTAssertEqual(provider.displayCount, 1)
        try first.updateH5State(["action": nil])

        provider.shouldWait = true
        let opening = Task { try await tool.execute(arguments: arguments, session: first) }
        defer {
            opening.cancel()
            provider.resumePreparation()
        }
        guard await eventually("The host must suspend before preparing the UI update", until: { provider.isPreparing }) else { return }
        try ui.setSession(second)
        provider.resumePreparation()
        guard case .error(let reason) = try await opening.value else {
            return XCTFail("Expected the former session's UI update to be discarded")
        }
        XCTAssertTrue(reason.hasPrefix("not_foreground"))
        XCTAssertTrue(ui.session === second)
        XCTAssertEqual(provider.displayCount, 1)
        XCTAssertEqual(first.workspace.h5.state["action"], "show")
        XCTAssertNil(second.workspace.h5.state["action"])

        let dataOutput = try await tool.execute(arguments: ["action": .string("save")], session: first)
        XCTAssertEqual(dataOutput.stringValue, "saved")
        XCTAssertEqual(first.workspace.h5.state["action"], "save")
        try ui.setSession(first)
        await drainTasks()
        XCTAssertEqual(provider.displayCount, 1)
    }

    func testAppUIChecksBindingAfterWaitingForPolicyAndAllowsCollapsedOwner() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host UI actions require an active application")
        }
        let gate = RuntimeActionGate()
        let agent = makeAgent(gate: gate)
        let provider = RuntimeActionProbe()
        let tool = RuntimeInspectTool.ui(provider: provider)
        await agent.toolCentral.register(tool)
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession(title: "B")
        let ui = makeUI(agent: agent, session: first, displayState: .collapsed)
        ui.show()
        defer { dispose(ui) }

        let navigation: [String: JSONValue] = ["op": .string("page_navigate"), "target": .string("tab:1")]
        let output = try await tool.execute(arguments: navigation, session: first)
        XCTAssertEqual(output.stringValue, "OK. navigated")
        XCTAssertEqual(provider.effects, ["navigate"])
        let query = try await tool.execute(arguments: ["op": .string("ui_hierarchy")], session: second)
        XCTAssertEqual(query.stringValue, "readable")

        gate.shouldWait = true
        let pending = Task { try await tool.execute(arguments: navigation, session: first) }
        defer {
            pending.cancel()
            gate.resume()
        }
        guard await eventually("The UI action must wait for host policy", until: { gate.isWaiting }) else { return }
        try ui.setSession(second)
        try ui.setSession(first)
        gate.resume()
        let stale = try await pending.value
        guard case .error("not_foreground") = stale else {
            return XCTFail("An old UI action must fail after rebinding")
        }

        try ui.setSession(second)
        for arguments: [String: JSONValue] in [
            navigation, ["op": .string("view_activate"), "path": .string("root")],
            ["op": .string("page_scroll"), "direction": .string("down")]
        ] {
            let denied = try await tool.execute(arguments: arguments, session: first)
            guard case .error("not_foreground") = denied else {
                return XCTFail("A background action must fail: \(arguments)")
            }
        }
        XCTAssertEqual(provider.effects, ["navigate"])
    }

    func testOpenEntryFinishesInOriginatingSessionWithoutJumpingFromAnotherSession() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host navigation requires an active application")
        }
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession(title: "B")
        first.addUserMessage("Open profile")
        second.addUserMessage("B is on screen")
        let ui = makeUI(agent: agent, session: first)
        ui.show()
        defer { dispose(ui) }

        let provider = SuspendedEntryProvider()
        let tool = AppOpenEntryTool(provider: provider)
        let arguments: [String: JSONValue] = ["entryKey": .string("profile")]
        let opening = Task { try await tool.execute(arguments: arguments, session: first) }
        defer {
            opening.cancel()
            provider.resumePreparation()
        }
        guard await eventually("The host must begin preparing the entry", until: { provider.isPreparing }) else { return }
        try ui.setSession(second)
        let secondMessages = ui.viewController.chatMessages.map(\.text)
        XCTAssertTrue(secondMessages.contains("B is on screen"))
        provider.visiblePage = "B's page"
        provider.resumePreparation()
        let output = try await opening.value
        guard case .json(let receipt) = output else {
            return XCTFail("Expected a skipped navigation receipt")
        }
        XCTAssertEqual(receipt["code"], .string("not_foreground"))
        XCTAssertEqual(receipt["submitted"], .bool(false))
        XCTAssertNil(tool.chatActionArguments(for: arguments, result: output))
        XCTAssertTrue(ui.session === second)
        XCTAssertEqual(ui.viewController.chatMessages.map(\.text), secondMessages)
        XCTAssertEqual(provider.visiblePage, "B's page")
        XCTAssertEqual(provider.navigationCount, 0)

        try ui.setSession(first)
        await drainTasks()
        XCTAssertEqual(ui.viewController.chatMessages.last?.text, SuspendedEntryProvider.result)
        XCTAssertEqual(provider.navigationCount, 0)
    }

    func testOpenEntryDoesNotNavigateAfterCancellationOrRebindingTheSameSession() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw XCTSkip("Host navigation requires an active application")
        }
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession(title: "B")
        first.addUserMessage("Open profile")
        let ui = makeUI(agent: agent, session: first)
        ui.show()
        defer { dispose(ui) }

        for cancel in [false, true] {
            let provider = SuspendedEntryProvider()
            let tool = AppOpenEntryTool(provider: provider)
            let opening = Task { try await tool.execute(arguments: ["entryKey": .string("profile")], session: first) }
            defer {
                opening.cancel()
                provider.resumePreparation()
            }
            guard await eventually("The host must begin preparing the entry", until: { provider.isPreparing }) else { return }
            if cancel {
                opening.cancel()
            } else {
                try ui.setSession(second)
                try ui.setSession(first)
            }
            provider.resumePreparation()
            do {
                guard case .json(let receipt) = try await opening.value else {
                    return XCTFail("Expected a skipped navigation receipt")
                }
                XCTAssertFalse(cancel, "Cancellation should have thrown")
                XCTAssertEqual(receipt["code"], .string("not_foreground"))
            } catch is CancellationError {
                XCTAssertTrue(cancel)
            }
            XCTAssertEqual(provider.navigationCount, 0)
        }
    }

    func testExpandingAgentRestoresEachSessionDetentWithoutFocusingInput() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        let ui = makeUI(agent: agent, session: session, displayState: .collapsed)
        defer {
            dispose(ui)
        }
        ui.show()
        let controller = ui.viewController
        for panel in [SessionChatPanel.collapsed, .half, .full] {
            ui.setDisplayState(.collapsed, animated: false)
            session.setChatPanel(panel)
            controller.chatPanelDidSettle(at: .peek)
            ui.setDisplayState(.expanded, animated: false)
            await drainTasks()
            XCTAssertEqual(ui.displayState, .expanded)
            XCTAssertFalse(controller.chatPanelContainer.isHidden)
            XCTAssertFalse(controller.inputBar.textView.isFirstResponder)
            XCTAssertEqual(ui.state.keyboardHeight, 0)
            XCTAssertEqual(session.chatPanel, panel)
        }
    }

    func testPrepareDraftExpandsWithoutSendingAndPreservesEdits() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        let ui = makeUI(agent: agent, session: session, displayState: .collapsed)
        defer {
            dispose(ui)
        }
        XCTAssertThrowsError(try ui.prepareDraft("Hidden", for: session))
        ui.show()
        let bar = ui.viewController.inputBar
        bar.setInputSource(.voice, animated: false)
        XCTAssertThrowsError(try ui.prepareDraft("  ", for: session))
        try ui.prepareDraft("Preview", for: session)
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertEqual(bar.inputSource, .keyboard)
        XCTAssertEqual(bar.text, "Preview")
        XCTAssertEqual(bar.trailingAction, .send)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertFalse(session.isRunning)
        bar.text = "My edit"
        XCTAssertThrowsError(try ui.prepareDraft("Replace", for: session))
        XCTAssertEqual(bar.text, "My edit")
    }

    func testExplicitRequestUsesInputPathAndProtectsDraft() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        let ui = makeUI(agent: agent, session: session, displayState: .collapsed)
        defer {
            dispose(ui)
        }
        ui.show()
        let controller = ui.viewController
        controller.usesFixedDebugReply = true
        controller.inputBar.text = "保留"
        XCTAssertThrowsError(try ui.sendUserRequest("继续", for: session))
        XCTAssertEqual(controller.inputBar.text, "保留")
        controller.inputBar.clearText()
        try ui.sendUserRequest("继续", for: session)
        XCTAssertEqual(controller.chatMessages.first?.text, "继续")
        XCTAssertEqual(controller.chatMessages.count, 2)
        XCTAssertTrue(controller.inputBar.text.isEmpty)
        XCTAssertEqual(ui.displayState, .expanded)
    }

    func testPrepareDraftRejectsStaleSessionAndAttachments() async throws {
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let ui = makeUI(agent: agent, session: first)
        defer {
            dispose(ui)
        }
        ui.show()
        let second = await agent.createSession()
        try ui.setSession(second)
        XCTAssertThrowsError(try ui.prepareDraft("Old", for: first))
        let bar = ui.viewController.inputBar
        second.uiState.setPendingDecision(.clarification(question: "Confirm", choices: [], allowsCustomInput: true))
        XCTAssertThrowsError(try ui.prepareDraft("New", for: second))
        second.uiState.clearPendingDecision()
        ui.viewController.recentPhotoSelections = [("loading", nil)]
        XCTAssertThrowsError(try ui.prepareDraft("New", for: second))
        ui.viewController.recentPhotoSelections.removeAll()
        bar.addAttachments([.init(id: "a", kind: .file, name: "a.txt", mediaType: "text/plain", byteCount: 1)])
        XCTAssertThrowsError(try ui.prepareDraft("New", for: second))
        XCTAssertTrue(bar.text.isEmpty)
        XCTAssertEqual(bar.attachments.first?.id, "a")
        XCTAssertTrue(second.messages.isEmpty)
    }

    func testSendButtonSubmitsDraftWithoutSecondaryMenu() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        let ui = makeUI(agent: agent, session: session)
        defer {
            dispose(ui)
        }
        ui.show()
        let controller = ui.viewController
        let bar = controller.inputBar
        let attachment = AIAgentMessage.Attachment(id: "notes", kind: .file, name: "notes.txt", mediaType: "text/plain", byteCount: 10)
        bar.addAttachments([attachment])
        XCTAssertEqual(bar.trailingAction, .send)
        XCTAssertNil(bar.trailingActionButton.menu)
        bar.text = "整理笔记"
        XCTAssertNil(bar.trailingActionButton.menu)
        XCTAssertNil(bar.trailingActionButton.accessibilityHint)
        try invokeRegisteredAction(bar.trailingActionButton)
        let sent = controller.chatMessages.filter { message in
            message.role == .user
        }
        XCTAssertEqual(sent.map(\.text), ["整理笔记"])
        XCTAssertEqual(sent.first?.attachments.map(\.id), ["notes"])
        XCTAssertTrue(bar.text.isEmpty)
        XCTAssertTrue(bar.attachments.isEmpty)
        await controller.currentStreamTask?.value
    }

    func testHiddenModeAndSessionChangesNeverRevealUI() async throws {
        let agent = makeAgent()
        let first = try await agent.prepareInitialSession()
        let second = await agent.createSession()
        let ui = makeUI(agent: agent, session: first, displayState: .collapsed)
        defer {
            dispose(ui)
        }
        XCTAssertTrue(ui.agent === agent)
        XCTAssertTrue(ui.session === first)
        XCTAssertFalse(ui.isVisible)
        XCTAssertEqual(ui.displayState, .collapsed)
        XCTAssertNil(agent.activateSessionHandler)

        ui.setDisplayState(.expanded, animated: false)
        try ui.setSession(second)
        second.setChatPanel(.full)
        second.uiState.appendStreamingText("hidden update")
        await drainTasks()
        XCTAssertTrue(ui.session === second)
        XCTAssertTrue(agent.lastSelectedSession === second)
        XCTAssertEqual(ui.displayState, .expanded)
        XCTAssertFalse(ui.isVisible)
        XCTAssertFalse(ui.state.isWindowVisible)
        XCTAssertTrue(ui.state.areas.isEmpty, "Hidden UI must not report even the ball as occluding")
        XCTAssertFalse(ui.viewController.allowsUIUpdates)
        XCTAssertNil(second.uiState.onChange)

        ui.show()
        XCTAssertTrue(ui.isVisible)
        XCTAssertFalse(ui.viewController.inputBar.isCollapsed)
        ui.hide()
        ui.setDisplayState(.collapsed, animated: false)
        try ui.setSession(first)
        XCTAssertFalse(ui.isVisible)
        XCTAssertEqual(ui.displayState, .collapsed)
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

    func testCollapseHidesDecisionCardButKeepsWaitingAndBackgroundWrites() async throws {
        let agent = makeAgent()
        let session = try await agent.prepareInitialSession()
        let background = await agent.createSession()
        let cardController = AppAgentDecisionCardController()
        let responders = DecisionResponderCentral()
        responders.register(cardController)
        session.decisionResponders = responders
        let ui = makeUI(agent: agent, session: session, cardController: cardController)
        defer {
            dispose(ui)
            cardController.settlePendingDecisions()
        }
        ui.show()
        var outcome: DecisionOutcome?
        let answer = Task { @MainActor in
            outcome = await session.requestDecision(.clarification(
                question: "Choose", choices: ["One", "Two"], allowsCustomInput: false
            ))
        }
        defer {
            answer.cancel()
        }
        guard await eventually("Expanded UI must accept the decision", until: {
            ui.viewController.pendingDecisions[session.id]?.count == 1
        }) else {
            return
        }

        ui.setDisplayState(.collapsed, animated: false)
        XCTAssertTrue(ui.isVisible, "Collapse is not hide")
        XCTAssertFalse(ui.viewController.canShowDecisionCard)
        XCTAssertFalse(ui.viewController.decisionCardControllerAttached)
        XCTAssertTrue(ui.viewController.pendingDecisions.isEmpty)
        XCTAssertTrue(ui.viewController.chatPanelView.decisionCard.isHidden)
        XCTAssertNotNil(session.uiState.onChange, "Collapse retains data observation, unlike hide")
        XCTAssertFalse(ui.viewController.enqueueDecision(
            .clarification(question: "Not eligible", choices: [], allowsCustomInput: true), sessionId: session.id,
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
            XCTAssertFalse(ui.workspace.hasVisibleSessionContent(session: target))
        }
        await drainTasks()
        XCTAssertNil(outcome, "Collapse must not settle or deny the user's pending decision")
        XCTAssertEqual(cardController.pendingCount, 1)
        XCTAssertEqual(session.uiState.pendingDecisionCount, 1)
        XCTAssertEqual(ui.displayState, .collapsed, "Background mutations cannot expand the UI")
        XCTAssertTrue(ui.session === session)

        ui.setDisplayState(.expanded, animated: false)
        XCTAssertEqual(ui.viewController.pendingDecisions[session.id]?.count, 1)
        XCTAssertNil(outcome)
        answer.cancel()
        guard await eventually("Cancellation must release the decision wait", until: {
            outcome != nil && cardController.pendingCount == 0 && session.uiState.pendingDecisionCount == 0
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

private final class HostUIProbe: SessionUIBoundTool {
    let name = "show"
    let description = "Show a value"
    let parameters = Tool.Schema(properties: [:], required: [])
    let prepared = Locked(wrappedValue: [String]())
    @MainActor private(set) var submitted: [String] = []
    @MainActor private(set) var scenes: [String?] = []

    func usesSessionUI(arguments: [String: JSONValue]) -> Bool { true }
    func chatAction(for arguments: [String: JSONValue]) -> ChatActionContent? {
        .init(title: name)
    }

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        let value = arguments["value"]?.stringValue ?? ""
        prepared.mutate { $0.append(value) }
        let success = try await commitUI(for: session) { scene in
            self.scenes.append(scene)
            self.submitted.append(value)
            return true
        }
        return success == true ? .text(value) : .error("binding invalidated")
    }
}

private struct HostUIProvider: ModelProvider {
    let name = "test"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "test")]
    let requestTimeout: TimeInterval = 5

    func streamCompletion(messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
                          tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String)
        -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { stream in
            if messages.last?.isGenuineUserInput == true {
                for value in ["first", "second"] {
                    stream.yield(.toolCall(.init(id: value, name: "product_show", arguments: ["value": .string(value)])))
                }
                stream.yield(.done(stopReason: .toolUse))
            } else {
                stream.yield(.textDelta("done"))
                stream.yield(.done(stopReason: .endTurn))
            }
            stream.finish()
        }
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

@MainActor
private final class SuspendedEntryProvider: AppEntryOpeningProvider {
    static let result = "A's latest result"
    var visiblePage = "initial"
    var navigationCount: Int { submittedScenes.count }
    private(set) var preparedCount = 0
    private(set) var submittedScenes: [String?] = []
    private var preparation: CheckedContinuation<Void, Never>?
    var isPreparing: Bool { preparation != nil }

    func availableEntries() async -> [AppEntry] { [] }

    nonisolated func chatAction(for entryKey: String, parameters: [String: JSONValue]) -> ChatActionContent? {
        .init(title: entryKey)
    }

    func prepareEntry(
        entryKey: String, parameters: [String: JSONValue], session: AISession
    ) async throws -> AppEntryNavigation {
        try await prepareEntry(entryKey: entryKey, parameters: parameters, session: session, sceneIdentifier: nil)
    }

    func prepareEntry(
        entryKey: String, parameters: [String: JSONValue], session: AISession, sceneIdentifier: String?
    ) async throws -> AppEntryNavigation {
        await withCheckedContinuation { preparation = $0 }
        session.updateMessages(session.messages + [.assistant(Self.result, turnID: session.currentTurnID)])
        preparedCount += 1
        return {
            self.visiblePage = entryKey
            self.submittedScenes.append(sceneIdentifier)
        }
    }

    func resumePreparation() {
        let continuation = preparation
        preparation = nil
        continuation?.resume()
    }
}

@MainActor
private final class ActionPreparationProbe: AppActionProvider {
    var shouldWait = false
    private var preparation: CheckedContinuation<Void, Never>?
    var isPreparing: Bool { preparation != nil }
    var displayCount: Int { submittedScenes.count }
    private(set) var preparationCount = 0
    private(set) var submittedScenes: [String?] = []

    func availableActions() async -> [AppAction] { [] }

    func prepareAction(
        action: String, parameters: [String: JSONValue], session: AISession
    ) async throws -> AppActionExecution {
        try await prepareAction(action: action, parameters: parameters, session: session, sceneIdentifier: nil)
    }

    func prepareAction(
        action: String, parameters: [String: JSONValue], session: AISession, sceneIdentifier: String?
    ) async throws -> AppActionExecution {
        preparationCount += 1
        if action == "show", shouldWait {
            await withCheckedContinuation { preparation = $0 }
        }
        try session.updateH5State(["action": action])
        if action == "save" {
            return .completed(.text("saved"))
        }
        return .updateUI {
            self.submittedScenes.append(sceneIdentifier)
            return .text("displayed")
        }
    }

    func resumePreparation() {
        let continuation = preparation
        preparation = nil
        continuation?.resume()
    }
}

private struct EntryPermissionPolicy: ToolPermissionPolicy {
    static let permission = AppAgentPermission(id: UUID().uuidString, title: "Open entry", summary: "Entry tests")
    var permissions: [AppAgentPermission] { [Self.permission] }

    func requiredPermission(
        for tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession
    ) -> AppAgentPermission? {
        tool.localName == "open_entry" ? Self.permission : nil
    }
}

@MainActor
private final class RuntimeActionGate: ToolExecutionGate {
    var expectedOrigin: ToolOrigin?
    var shouldWait = false
    var rejectionReason: String?
    var preflight: (() -> Bool)?
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }

    func rejection(for tool: any ToolProtocol, arguments: [String: JSONValue], session: AISession) async -> String? {
        if shouldWait {
            await withCheckedContinuation { continuation = $0 }
        }
        if let expectedOrigin, tool.origin != expectedOrigin { return "Wrong tool origin." }
        if preflight?() == false { return "The host preflight rejected this binding." }
        return rejectionReason
    }

    func resume() {
        shouldWait = false
        let waiting = continuation
        continuation = nil
        waiting?.resume()
    }
}

@MainActor
private final class RuntimeActionProbe: RuntimeInspectProvider {
    private(set) var effects: [String] = []

    func uiHierarchy(context: HostInspectionContext) async -> String { "readable" }
    func classList(matching filter: String?, context: HostInspectionContext) async -> [String] { [] }
    func methodList(ofClass className: String, context: HostInspectionContext) async -> [String] { [] }
    func propertyList(ofClass className: String, context: HostInspectionContext) async -> [String] { [] }
    func propertyValue(keyPath: String, ofClass className: String?, context: HostInspectionContext) async -> String? { nil }
    func invoke(className: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String { "" }

    func navigatePage(target: String, context: HostInspectionContext) -> String {
        effects.append("navigate")
        return "OK. navigated"
    }

    func activateView(path: String, event: String?, context: HostInspectionContext) -> String {
        effects.append("activate")
        return "OK. activated"
    }

    func scrollPage(path: String?, direction: String, amount: Double?, context: HostInspectionContext) -> String {
        effects.append("scroll")
        return "OK. scrolled"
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
