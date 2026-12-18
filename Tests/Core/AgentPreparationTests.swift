import Foundation
import XCTest
@testable import AppAgent

final class AgentPreparationTests: XCTestCase {
    private func makeAgent(
        storage: any SessionStorage = InMemorySessionStorage(),
        selection: any SessionSelectionStore = PreparationSelectionStore(),
        id: String = "preparation",
        workspaceRoot: URL? = nil
    ) -> AIAgent {
        AIAgent(
            id: id,
            profile: .init(
                autoPersist: false, registerBuiltInTools: false,
                fileResources: FileResourceRegistry(agentWorkspaceURL: workspaceRoot ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("AgentPreparationTests-\(UUID().uuidString)", isDirectory: true))
            ),
            toolCentral: ToolCentral(),
            providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: storage,
            sessionSelectionStore: selection
        )
    }

    private func completedStorageCounts(
        _ owner: AIAgent, _ storage: PreparationStorage
    ) async -> (loads: Int, saves: Int) {
        _ = await owner.sessionManager.initialAttachmentSweepTask?.value
        return await storage.counts()
    }

    private func snapshot(
        _ id: String, updated: TimeInterval, owner: String = "preparation", archived: Bool = false
    ) -> SessionSnapshot {
        SessionSnapshot(
            id: id, title: id, createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: updated), messages: [.user(id)],
            archivedAt: archived ? Date() : nil, ownerAgentID: owner
        )
    }

    func testDefaultAgentIsMainAndDefaultRegistryUsesTheSameInstance() async throws {
        XCTAssertEqual(AIAgent.default.id, AIAgent.mainName)
        XCTAssertEqual(AIAgentCentral.mainName, "main")

        let central = AIAgentCentral.default
        let main = await central.main
        let resolved = await central.resolveAgent()
        let names = await central.registeredNames

        XCTAssertTrue(main === AIAgent.default)
        XCTAssertTrue(resolved === AIAgent.default)
        XCTAssertEqual(names, [AIAgent.mainName])

        let constructed = AIAgentCentral()
        let constructedMain = await constructed.main
        XCTAssertTrue(constructedMain === AIAgent.default)

        do {
            _ = try await central.create(name: "secondary")
            XCTFail("The default registry must not expose managed Agent creation.")
        } catch AgentManagementError.managedCreationDisabled {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDefaultMainIsInitializedOnceAndReuseDoesNotReapplySettings() async throws {
        let loads = Locked(wrappedValue: 0)
        let settings = AppAgentEndpointSettings(
            baseURL: "https://preparation.invalid/v1", apiKey: "synthetic-test-key",
            enabledModels: [.init(modelId: "first", apiProtocol: .openaiCompletions)]
        )
        let providers = ModelProviderCentral()
        let central = AIAgentCentral(managedCreationEnabled: true, mainProviderCentral: providers, loadEndpointSettings: {
            loads.mutate {
                $0 += 1
            }
            return settings
        })
        let agents = await withTaskGroup(of: AIAgent.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    await central.resolveAgent()
                }
            }
            var agents: [AIAgent] = []
            for await agent in group {
                agents.append(agent)
            }
            return agents
        }
        let main = try XCTUnwrap(agents.first)
        XCTAssertTrue(main.providerCentral === providers)
        XCTAssertTrue(agents.allSatisfy {
            $0 === main
        })
        XCTAssertEqual(loads.wrappedValue, 1)
        XCTAssertEqual(main.modelPolicy?.primary, settings.primaryModelRef)
        let session = await main.createSession()
        XCTAssertEqual(session.modelId, "first")
        XCTAssertEqual(session.provider?.baseURL, settings.baseURL)

        var replacement = settings
        replacement.enabledModels = [.init(modelId: "second", apiProtocol: .openaiResponses)]
        await main.applyEndpointSettings(replacement)
        let again = await central.main
        XCTAssertTrue(again === main)
        XCTAssertTrue(main.session(id: session.id) === session)
        XCTAssertEqual(session.modelId, "second")
        XCTAssertEqual(main.modelPolicy?.primary, replacement.primaryModelRef)
        XCTAssertEqual(loads.wrappedValue, 1)
    }

    func testCreateIsIdempotentAndExplicitAgentsAreNeverConfigured() async throws {
        let loads = Locked(wrappedValue: 0)
        let central = AIAgentCentral(managedCreationEnabled: true, mainProviderCentral: ModelProviderCentral(), loadEndpointSettings: {
            loads.mutate {
                $0 += 1
            }
            return AppAgentEndpointSettings()
        })
        let first = try await central.create(
            name: AIAgentCentral.mainName,
            profile: .init(identity: "original", autoPersist: false, registerBuiltInTools: false),
            providerCentral: ModelProviderCentral(),
            modelPolicy: .init(primary: "explicit/model"),
            sessionStorage: InMemorySessionStorage()
        )
        let liveSession = await first.createSession()
        let duplicate = try await central.create(
            name: AIAgentCentral.mainName,
            profile: .init(identity: "replacement"),
            modelPolicy: .init(primary: "replacement/model")
        )
        let main = await central.main
        XCTAssertTrue(duplicate === first)
        XCTAssertTrue(main === first)
        XCTAssertTrue(first.session(id: liveSession.id) === liveSession)
        XCTAssertEqual(first.profile.identity, "original")
        XCTAssertEqual(first.modelPolicy?.primary, "explicit/model")
        let passed = makeAgent(id: "passed")
        passed.modelPolicy = .init(primary: "passed/model")
        let resolved = await central.resolveAgent(passed)
        XCTAssertTrue(resolved === passed)
        XCTAssertEqual(passed.modelPolicy?.primary, "passed/model")
        XCTAssertEqual(loads.wrappedValue, 0)
    }

    func testPendingMainIsHiddenAndAllRetrievalPathsWaitForConfiguration() async throws {
        let entered = ReadySignal()
        let release = ReadySignal()
        let settings = AppAgentEndpointSettings(
            baseURL: "https://pending-main.invalid/v1", apiKey: "synthetic-test-key",
            enabledModels: [.init(modelId: "ready", apiProtocol: .openaiCompletions)]
        )
        let central = AIAgentCentral(managedCreationEnabled: true, mainProviderCentral: ModelProviderCentral(), loadEndpointSettings: {
            await entered.signal()
            await release.wait()
            return settings
        })
        let first = Task {
            await central.main
        }
        await entered.wait()
        let names = await central.registeredNames
        let published = await central.allAgents
        XCTAssertTrue(names.isEmpty)
        XCTAssertTrue(published.isEmpty)
        let waiting = expectation(description: "lookup and create joined pending main")
        waiting.expectedFulfillmentCount = 2
        await central.setMainInitializationWaitObserver {
            waiting.fulfill()
        }
        let completed = Locked(wrappedValue: 0)
        let lookup = Task {
            let agent = await central.agent(named: AIAgentCentral.mainName)
            completed.mutate {
                $0 += 1
            }
            return agent
        }
        let duplicate = Task {
            let agent = try await central.create(
                name: AIAgentCentral.mainName, modelPolicy: .init(primary: "ignored/model")
            )
            completed.mutate {
                $0 += 1
            }
            return agent
        }
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertEqual(completed.wrappedValue, 0)
        await central.setMainInitializationWaitObserver(nil)
        await release.signal()
        let main = await first.value
        let found = await lookup.value
        let reused = try await duplicate.value
        XCTAssertTrue(found === main)
        XCTAssertTrue(reused === main)
        XCTAssertEqual(main.modelPolicy?.primary, settings.primaryModelRef)
        let session = await reused.createSession()
        XCTAssertEqual(session.modelId, "ready")
        XCTAssertEqual(session.provider?.baseURL, settings.baseURL)
    }

    func testRemovingPendingMainCannotRepublishOverExplicitReplacement() async throws {
        let entered = ReadySignal()
        let release = ReadySignal()
        let loads = Locked(wrappedValue: 0)
        let central = AIAgentCentral(managedCreationEnabled: true, mainProviderCentral: ModelProviderCentral(), loadEndpointSettings: {
            loads.mutate {
                $0 += 1
            }
            await entered.signal()
            await release.wait()
            return AppAgentEndpointSettings()
        })
        let pending = Task {
            await central.main
        }
        await entered.wait()
        let removed = await central.remove(name: AIAgentCentral.mainName)
        let replacement = try await central.create(
            name: AIAgentCentral.mainName,
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            providerCentral: ModelProviderCentral(), modelPolicy: .init(primary: "explicit/model"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
        )
        await release.signal()
        let old = await pending.value
        let current = await central.main
        XCTAssertTrue(removed === old)
        XCTAssertFalse(current === old)
        XCTAssertTrue(current === replacement)
        XCTAssertEqual(replacement.modelPolicy?.primary, "explicit/model")
        XCTAssertEqual(loads.wrappedValue, 1)
        _ = await central.remove(name: AIAgentCentral.mainName)
        let recreated = await central.main
        XCTAssertFalse(recreated === replacement)
        XCTAssertEqual(loads.wrappedValue, 2)
    }

    func testRemovedMainLateLoaderCannotReplaceOrClearRecreatedMainProviders() async throws {
        let latest = AppAgentEndpointSettings(
            baseURL: "https://new-main.invalid/v1", apiKey: "synthetic-test-key",
            enabledModels: [.init(modelId: "new", apiProtocol: .openaiCompletions)]
        )
        let stale = AppAgentEndpointSettings(
            baseURL: "https://old-main.invalid/v1", apiKey: "synthetic-test-key",
            enabledModels: [.init(modelId: "old", apiProtocol: .openaiCompletions)]
        )
        for oldSettings in [stale, AppAgentEndpointSettings()] {
            let entered = ReadySignal()
            let release = ReadySignal()
            let loads = Locked(wrappedValue: 0)
            let providers = ModelProviderCentral()
        let central = AIAgentCentral(managedCreationEnabled: true, mainProviderCentral: providers, loadEndpointSettings: {
                let index = loads.mutate {
                    $0 += 1
                    return $0
                }
                if index == 1 {
                    await entered.signal()
                    await release.wait()
                    return oldSettings
                }
                return latest
            })
            let pending = Task {
                await central.main
            }
            await entered.wait()
            let removed = await central.remove(name: AIAgentCentral.mainName)
            let current = await central.main
            XCTAssertTrue(current.providerCentral === providers)
            let beforeRelease = await current.resolveProvider()
            XCTAssertEqual(beforeRelease?.modelId, "new")
            XCTAssertEqual(beforeRelease?.provider.baseURL, latest.baseURL)
            await release.signal()
            let old = await pending.value
            let registered = await central.agent(named: AIAgentCentral.mainName)
            XCTAssertTrue(removed === old)
            XCTAssertFalse(current === old)
            XCTAssertTrue(registered === current)
            XCTAssertEqual(current.modelPolicy?.primary, latest.primaryModelRef)
            let resolved = await current.resolveProvider()
            XCTAssertEqual(resolved?.modelId, "new", "A removed loader must not replace or clear shared providers")
            XCTAssertEqual(resolved?.provider.baseURL, latest.baseURL)
            let freshSession = await current.createSession()
            XCTAssertEqual(freshSession.modelId, "new")
            XCTAssertEqual(freshSession.provider?.baseURL, latest.baseURL)
        }
    }

    func testPersistedSelectionWinsOverRequestUpdatedAtAcrossRestart() async throws {
        let suite = "AgentPreparationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        let storage = PreparationStorage(snapshots: [snapshot("selected", updated: 10), snapshot("recent", updated: 20)])
        let selection = UserDefaultsSessionSelectionStore(defaults: defaults)
        selection.record(sessionID: "selected", agentID: "preparation")
        selection.record(sessionID: "recent", agentID: "other")
        let owner = makeAgent(storage: storage, selection: selection)
        let selected = try await owner.prepareInitialSession()
        XCTAssertEqual(selected.id, "selected")
        let recent = try XCTUnwrap(owner.session(id: "recent"))
        recent.addUserMessage("background request updates updatedAt, not user selection")
        XCTAssertGreaterThan(recent.updatedAt, selected.updatedAt)
        let preparedAgain = try await owner.prepareInitialSession()
        XCTAssertTrue(preparedAgain === selected)
        XCTAssertTrue(owner.lastSelectedSession === selected)
        try await owner.sessionManager.saveAll()

        let restarted = makeAgent(
            storage: storage, selection: UserDefaultsSessionSelectionStore(defaults: defaults)
        )
        let restored = try await restarted.prepareInitialSession()
        XCTAssertEqual(restored.id, selected.id)
        XCTAssertEqual(selection.selectedSessionID(agentID: "other"), "recent")
        XCTAssertEqual(restarted.allSessions.count, 2)
    }

    func testInvalidSelectionFallsBackToRecentOwnedNonArchivedSessionWithoutCreating() async throws {
        let storage = PreparationStorage(snapshots: [
            snapshot("old", updated: 10), snapshot("recent", updated: 20),
            snapshot("foreign", updated: 100, owner: "other"),
            snapshot("archived", updated: 200, archived: true)
        ])
        let selection = PreparationSelectionStore()
        selection.record(sessionID: "archived", agentID: "preparation")
        let owner = makeAgent(storage: storage, selection: selection)
        let session = try await owner.prepareInitialSession()
        XCTAssertEqual(session.id, "recent")
        XCTAssertEqual(Set(owner.allSessions.map(\.id)), Set(["old", "recent"]))
        XCTAssertEqual(selection.selectedSessionID(agentID: owner.id), session.id)
        let counts = await completedStorageCounts(owner, storage)
        XCTAssertEqual(counts.loads, 2, "Restore plus the startup sweep reference read")
        XCTAssertEqual(counts.saves, 0)
    }

    func testConcurrentInitializationAndDirectRestoreLoadOnceAndCreateOneFirstSession() async throws {
        let storage = PreparationStorage(holdLoad: true)
        let owner = makeAgent(storage: storage)
        let first = Task {
            try await owner.prepareInitialSession()
        }
        await storage.entered.wait()
        let queued = expectation(description: "all concurrent starts and direct restore are enqueued")
        queued.expectedFulfillmentCount = 17
        await owner.sessionManager.setLifecycleEnqueueObserver {
            queued.fulfill()
        }
        let others = Task {
            try await withThrowingTaskGroup(of: AISession.self) { group in
                for _ in 0..<16 {
                    group.addTask {
                        try await owner.prepareInitialSession()
                    }
                }
                var sessions: [AISession] = []
                for try await session in group {
                    sessions.append(session)
                }
                return sessions
            }
        }
        let directRestore = Task {
            try await owner.sessionManager.restoreAll()
        }
        await fulfillment(of: [queued], timeout: 2)
        await owner.sessionManager.setLifecycleEnqueueObserver(nil)
        let heldCounts = await storage.counts()
        XCTAssertEqual(heldCounts.loads, 1)
        XCTAssertTrue(owner.allSessions.isEmpty)
        await storage.release.signal()
        let initial = try await first.value
        let sessions = try await others.value
        try await directRestore.value
        try await owner.restoreAll()
        XCTAssertTrue(sessions.allSatisfy {
            $0 === initial
        })
        XCTAssertEqual(owner.allSessions.count, 1)
        XCTAssertTrue(owner.lastSelectedSession === initial)
        let counts = await completedStorageCounts(owner, storage)
        XCTAssertEqual(counts.loads, 2)
    }

    func testRestoreFailurePropagatesWithoutNewSessionAndCanRetry() async throws {
        let storage = PreparationStorage(snapshots: [snapshot("existing", updated: 10)], failLoad: true)
        let selection = PreparationSelectionStore()
        selection.record(sessionID: "existing", agentID: "preparation")
        let owner = makeAgent(storage: storage, selection: selection)
        let lifecycleChanges = Locked(wrappedValue: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: AISessionManager.sessionsDidChangeNotification, object: nil, queue: nil
        ) { notification in
            guard notification.object as? AISessionManager === owner.sessionManager else {
                return
            }
            lifecycleChanges.mutate {
                $0 += 1
            }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
        }
        do {
            _ = try await owner.prepareInitialSession()
            XCTFail("Storage failure must not become a new empty session")
        } catch SessionLifecycleError.invalid {
        }
        XCTAssertTrue(owner.allSessions.isEmpty)
        XCTAssertEqual(lifecycleChanges.wrappedValue, 0)
        XCTAssertEqual(selection.selectedSessionID(agentID: owner.id), "existing")
        await storage.setFailLoad(false)
        let restored = try await owner.prepareInitialSession()
        XCTAssertEqual(restored.id, "existing")
        let counts = await completedStorageCounts(owner, storage)
        XCTAssertEqual(counts.loads, 3)
        XCTAssertEqual(counts.saves, 0)
    }

    func testBackgroundCreationRemainsIndependentWhileRestoreIsPending() async throws {
        let storage = PreparationStorage(holdLoad: true)
        let owner = makeAgent(storage: storage)
        let preparation = Task {
            try await owner.prepareInitialSession()
        }
        await storage.entered.wait()
        let background = await owner.createSession(title: "background")
        XCTAssertNil(owner.lastSelectedSession)
        await storage.release.signal()
        let initial = try await preparation.value
        XCTAssertTrue(initial === background)
        let nextBackground = await owner.createSession(title: "another background")
        XCTAssertFalse(nextBackground === initial)
        XCTAssertTrue(owner.lastSelectedSession === initial)
        let again = try await owner.prepareInitialSession()
        XCTAssertTrue(again === initial)
        XCTAssertEqual(owner.allSessions.count, 2)
    }

    func testExplicitSelectionDuringRestorationWinsOverMoreRecentBackgroundSession() async throws {
        let storage = PreparationStorage(holdLoad: true)
        let owner = makeAgent(storage: storage)
        let preparation = Task {
            try await owner.prepareInitialSession()
        }
        await storage.entered.wait()
        let selected = await owner.createSession(title: "selected")
        let background = await owner.createSession(title: "background")
        background.addAppRequest("later request", trigger: nil)
        XCTAssertTrue(owner.recordSelectedSession(selected))
        await storage.release.signal()
        let result = try await preparation.value
        XCTAssertTrue(result === selected)
        XCTAssertTrue(owner.lastSelectedSession === selected)
        XCTAssertEqual(owner.allSessions.count, 2)
    }

    func testCancelledPreparationDoesNotRestoreOrCreate() async throws {
        let storage = PreparationStorage()
        let owner = makeAgent(storage: storage)
        let begin = ReadySignal()
        let preparation = Task {
            await begin.wait()
            return try await owner.prepareInitialSession()
        }
        preparation.cancel()
        await begin.signal()
        do {
            _ = try await preparation.value
            XCTFail("A cancelled start must not create a session")
        } catch is CancellationError {
        }
        XCTAssertTrue(owner.allSessions.isEmpty)
        let counts = await storage.counts()
        XCTAssertEqual(counts.loads, 0)
        XCTAssertNil(owner.lastSelectedSession)
    }

    func testCancellationDuringLoadDoesNotCreateOrSelectAndLeavesQueueRetryable() async throws {
        // Cover both the first-session path and selection of existing history.
        for snapshots in [[], [snapshot("existing", updated: 10)]] {
            let storage = PreparationStorage(snapshots: snapshots, holdLoad: true)
            let selection = PreparationSelectionStore()
            selection.record(sessionID: "missing", agentID: "preparation")
            let owner = makeAgent(storage: storage, selection: selection)
            let preparation = Task {
                try await owner.prepareInitialSession()
            }
            await storage.entered.wait()
            let queued = expectation(description: "unrelated restore joined lifecycle chain")
            await owner.sessionManager.setLifecycleEnqueueObserver {
                queued.fulfill()
            }
            let restore = Task {
                try await owner.sessionManager.restoreAll()
            }
            await fulfillment(of: [queued], timeout: 2)
            await owner.sessionManager.setLifecycleEnqueueObserver(nil)
            preparation.cancel()
            await storage.release.signal()
            do {
                _ = try await preparation.value
                XCTFail("Cancellation while loadAll waits must not prepare a session")
            } catch is CancellationError {
            }
            try await restore.value
            XCTAssertEqual(owner.allSessions.count, snapshots.count)
            XCTAssertEqual(selection.selectedSessionID(agentID: owner.id), "missing")
            XCTAssertNil(owner.lastSelectedSession)
            let counts = await completedStorageCounts(owner, storage)
            XCTAssertEqual(counts.loads, 3)
            XCTAssertEqual(counts.saves, 0)
            let retry = try await owner.prepareInitialSession()
            XCTAssertTrue(owner.lastSelectedSession === retry)
            XCTAssertEqual(owner.allSessions.count, 1)
        }
    }

    func testCancellationWhileQueuedCannotSkipPredecessorOrAffectFollowingPreparation() async throws {
        let storage = PreparationStorage(holdLoad: true)
        let owner = makeAgent(storage: storage)
        let restore = Task {
            try await owner.sessionManager.restoreAll()
        }
        await storage.entered.wait()
        let queued = expectation(description: "cancelled preparation joined chain")
        await owner.sessionManager.setLifecycleEnqueueObserver {
            queued.fulfill()
        }
        let cancelled = Task {
            try await owner.prepareInitialSession()
        }
        await fulfillment(of: [queued], timeout: 2)
        cancelled.cancel()
        let followingQueued = expectation(description: "following preparation joined chain")
        await owner.sessionManager.setLifecycleEnqueueObserver {
            followingQueued.fulfill()
        }
        let following = Task {
            try await owner.prepareInitialSession()
        }
        await fulfillment(of: [followingQueued], timeout: 2)
        await owner.sessionManager.setLifecycleEnqueueObserver(nil)
        XCTAssertTrue(owner.allSessions.isEmpty)
        XCTAssertNil(owner.lastSelectedSession)
        await storage.release.signal()
        try await restore.value
        do {
            _ = try await cancelled.value
            XCTFail("A preparation cancelled in the queue must not complete successfully")
        } catch is CancellationError {
        }
        let initial = try await following.value
        XCTAssertEqual(owner.allSessions.count, 1)
        XCTAssertTrue(owner.lastSelectedSession === initial)
        let counts = await completedStorageCounts(owner, storage)
        XCTAssertEqual(counts.loads, 2)
        XCTAssertEqual(counts.saves, 0)
    }

    func testCancellationBeforeReturningCommittedPreparationThrowsWithoutRollback() async throws {
        let storage = PreparationStorage()
        let owner = makeAgent(storage: storage)
        let delegate = PreparationCancellingDelegate()
        owner.delegate = delegate
        do {
            _ = try await Task {
                try await owner.prepareInitialSession()
            }.value
            XCTFail("Cancellation in the callback must be checked before returning to the caller")
        } catch is CancellationError {
        }
        XCTAssertTrue(owner.delegate === delegate)
        XCTAssertEqual(owner.allSessions.count, 1, "A committed publication is not rolled back")
        let committed = try XCTUnwrap(owner.lastSelectedSession)
        owner.delegate = nil
        let retry = try await owner.prepareInitialSession()
        XCTAssertTrue(retry === committed)
        let counts = await completedStorageCounts(owner, storage)
        XCTAssertEqual(counts.loads, 2)
        XCTAssertEqual(counts.saves, 0)
    }

    func testCancellationDuringSecondMaterializationNotifiesCommittedIDsExactlyOnce() async throws {
        let storage = PreparationStorage(snapshots: [
            snapshot("first", updated: 10), snapshot("second", updated: 20)
        ])
        let owner = makeAgent(storage: storage)
        let entered = ReadySignal()
        let release = ReadySignal()
        let materialized = Locked<[String]>(wrappedValue: [])
        owner.sessionManager.materializationObserver = { id in
            materialized.mutate {
                $0.append(id)
            }
            if id == "second" {
                await entered.signal()
                await release.wait()
            }
        }
        let notifications = Locked<[[String]]>(wrappedValue: [])
        let observer = NotificationCenter.default.addObserver(
            forName: AISessionManager.sessionsDidChangeNotification, object: nil, queue: nil
        ) { notification in
            guard notification.object as? AISessionManager === owner.sessionManager else {
                return
            }
            XCTAssertEqual(notification.userInfo?["change"] as? AISessionManager.LifecycleChange, .restoredAll)
            let ids = notification.userInfo?["sessionIDs"] as? [String] ?? []
            XCTAssertTrue(ids.allSatisfy {
                owner.session(id: $0) != nil
            }, "Notification must follow committed publication")
            notifications.mutate {
                $0.append(ids)
            }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            owner.sessionManager.materializationObserver = nil
        }
        let preparation = Task {
            try await owner.prepareInitialSession()
        }
        await entered.wait()
        let committed = try XCTUnwrap(owner.session(id: "first"))
        XCTAssertNil(owner.session(id: "second"))
        XCTAssertNil(owner.lastSelectedSession)
        XCTAssertNil(owner.sessionManager.initialAttachmentSweepTask, "Incomplete restore must not sweep")
        preparation.cancel()
        await release.signal()
        do {
            _ = try await preparation.value
            XCTFail("Cancellation after materialization must propagate")
        } catch is CancellationError {
        }
        XCTAssertTrue(owner.session(id: "first") === committed)
        XCTAssertNil(owner.session(id: "second"))
        XCTAssertNil(owner.lastSelectedSession)
        XCTAssertEqual(notifications.wrappedValue, [["first"]])
        let cancelledCounts = await storage.counts()
        XCTAssertEqual(cancelledCounts.loads, 1)
        XCTAssertEqual(cancelledCounts.saves, 0)

        // An observer may schedule async preparation, but must not re-enter this operation.
        let reprepare = Locked<Task<AISession, Error>?>(wrappedValue: nil)
        let retryObserver = NotificationCenter.default.addObserver(
            forName: AISessionManager.sessionsDidChangeNotification, object: nil, queue: nil
        ) { notification in
            guard notification.object as? AISessionManager === owner.sessionManager else {
                return
            }
            reprepare.wrappedValue = Task {
                try await owner.prepareInitialSession()
            }
        }
        defer {
            NotificationCenter.default.removeObserver(retryObserver)
        }
        let retry = try await owner.prepareInitialSession()
        let observerTask = try XCTUnwrap(reprepare.wrappedValue)
        let observed = try await observerTask.value
        XCTAssertTrue(observed === retry)
        XCTAssertEqual(retry.id, "second")
        XCTAssertTrue(owner.session(id: "first") === committed)
        XCTAssertEqual(materialized.wrappedValue, ["first", "second", "second"])
        XCTAssertEqual(notifications.wrappedValue, [["first"], ["second"]])
        let counts = await completedStorageCounts(owner, storage)
        XCTAssertEqual(counts.loads, 3, "Cancelled restore, successful retry, and one sweep")
        XCTAssertEqual(counts.saves, 0)
    }

    func testStandardPreparationSweepsOnceWithCompleteReferencesAndAgeProtection() async throws {
        // An unreadable archive must conservatively prevent all deletion.
        for failArchiveLoad in [false, true] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AgentPreparationSweep-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: root)
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let source = root.appendingPathComponent("source.txt")
            try Data("attachment".utf8).write(to: source)
            let workspace = root.appendingPathComponent("workspace", isDirectory: true)
            let old = Date().addingTimeInterval(-AttachmentFileStaging.sweepMinimumAge - 60)
            func stage(oldEnough: Bool = true) throws -> AIAgentMessage.Attachment {
                let attachment = try AttachmentFileStaging.stage(fileAt: source, workspaceRoot: workspace)
                if oldEnough {
                    try FileManager.default.setAttributes(
                        [.modificationDate: old],
                        ofItemAtPath: workspace.appendingPathComponent("attachments/\(attachment.id)").path
                    )
                }
                return attachment
            }
            func exists(_ attachment: AIAgentMessage.Attachment) -> Bool {
                FileManager.default.fileExists(
                    atPath: workspace.appendingPathComponent("attachments/\(attachment.id)/\(attachment.name)").path
                )
            }
            func history(
                _ id: String, _ attachment: AIAgentMessage.Attachment, owner: String
            ) -> SessionSnapshot {
                SessionSnapshot(
                    id: id, title: id, createdAt: Date(), updatedAt: Date(),
                    messages: [.user("retained", attachments: [attachment])], ownerAgentID: owner
                )
            }
            let memoryOnly = try stage()
            let owned = try stage()
            let foreign = try stage()
            let archived = try stage()
            let orphan = try stage()
            let fresh = try stage(oldEnough: false)
            let nonStaged = workspace.appendingPathComponent("attachments/project-files", isDirectory: true)
            try FileManager.default.createDirectory(at: nonStaged, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: nonStaged.path)
            let storage = PreparationStorage(
                snapshots: [history("owned", owned, owner: "preparation"), history("foreign", foreign, owner: "other")],
                archivedSnapshots: [history("archived", archived, owner: "other")],
                failArchiveLoad: failArchiveLoad
            )
            let owner = makeAgent(storage: storage, workspaceRoot: workspace)
            let inMemory = await owner.createSession(title: "unsaved attachment")
            inMemory.addUserMessage("retained", attachments: [memoryOnly])
            _ = try await owner.prepareInitialSession()
            let sweep = try XCTUnwrap(owner.sessionManager.initialAttachmentSweepTask)
            let removed = await sweep.value
            XCTAssertEqual(removed, failArchiveLoad ? 0 : 1)
            XCTAssertEqual(exists(orphan), failArchiveLoad)
            for attachment in [memoryOnly, owned, foreign, archived, fresh] {
                XCTAssertTrue(exists(attachment), "Referenced or fresh attachment must survive")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: nonStaged.path))
            XCTAssertNotNil(owner.session(id: "owned"))
            XCTAssertNil(owner.session(id: "foreign"))
            let lateOrphan = try stage()
            _ = try await owner.prepareInitialSession()
            try await owner.restoreAll()
            try await owner.sessionManager.restoreAll()
            let counts = await completedStorageCounts(owner, storage)
            XCTAssertEqual(counts.loads, 2, "All restore entry points share one startup sweep")
            XCTAssertEqual(counts.saves, 0)
            XCTAssertTrue(exists(lateOrphan), "Repeated preparation must not schedule another sweep")
        }
    }

    func testDisabledToolsFollowSessionMaskAcrossCreationReinstallAndOffer() async throws {
        let storage = InMemorySessionStorage()
        let owner = makeAgent(storage: storage)
        let registry = owner.toolCentral
        await registry.register(PreparationTool())
        owner.profile.disabledBuiltInTools = ["workspace"]
        let disabled = await owner.createSession()
        XCTAssertNil(disabled.tool(named: "workspace"))

        owner.profile.disabledBuiltInTools = []
        let enabled = await owner.createSession()
        XCTAssertNotNil(enabled.tool(named: "workspace"))
        await disabled.reinstallTools()
        let disabledOffer = await disabled.executor.availableTools(session: disabled)
        XCTAssertNil(disabled.tool(named: "workspace"))
        XCTAssertTrue(disabledOffer.isEmpty)

        owner.profile.disabledBuiltInTools = ["workspace"]
        await enabled.reinstallTools()
        let enabledOffer = await enabled.executor.availableTools(session: enabled)
        XCTAssertEqual(enabledOffer.map(\.name), ["workspace"])
        try await owner.sessionManager.archiveSession(enabled.id)
        let restored = try await owner.sessionManager.restoreArchivedSession(enabled.id)
        XCTAssertNil(restored.tool(named: "workspace"))
        let baseline = await registry.resolveTools()
        XCTAssertNotNil(baseline["workspace"])
    }

    #if canImport(UIKit)
    func testWorkspaceMetadataFlowsThroughCoreWithoutMutatingSharedBaseline() async throws {
        let owner = makeAgent()
        let registry = owner.toolCentral
        await registry.register(AppAgentWorkspaceTool())
        let existing = await owner.createSession()
        owner.workspaceToolOverride = AppAgentWorkspaceTool(slots: [
            .init(name: "canvas", summary: "Session canvas")
        ])
        let future = await owner.createSession()
        XCTAssertTrue(future.tool(named: "workspace")?.description.contains("Session canvas") == true)
        let offered = await existing.executor.availableTools(session: existing)
        existing.syncInstalledTools(offered)
        XCTAssertTrue(existing.tool(named: "workspace")?.description.contains("Session canvas") == true)
        await existing.reinstallTools()
        XCTAssertTrue(existing.tool(named: "workspace")?.description.contains("Session canvas") == true)
        try await owner.sessionManager.archiveSession(future.id)
        let restored = try await owner.sessionManager.restoreArchivedSession(future.id)
        XCTAssertTrue(restored.tool(named: "workspace")?.description.contains("Session canvas") == true)
        let merged = try await owner.sessionManager.mergeSessions([existing.id, restored.id])
        XCTAssertTrue(merged.tool(named: "workspace")?.description.contains("Session canvas") == true)
        let baseline = await registry.resolveTools()
        XCTAssertFalse(baseline["workspace"]?.description.contains("Session canvas") == true)
        owner.workspaceToolOverride = nil
        await existing.reinstallTools()
        XCTAssertFalse(existing.tool(named: "workspace")?.description.contains("Session canvas") == true)

        // Live profile mutations must not retroactively change an existing session's mask.
        owner.profile.disabledBuiltInTools = ["workspace"]
        await existing.reinstallTools()
        XCTAssertNotNil(existing.tool(named: "workspace"))
        let maskedOffer = await existing.executor.availableTools(session: existing)
        XCTAssertTrue(maskedOffer.contains {
            $0.name == "workspace"
        })
        let disabled = await owner.createSession()
        XCTAssertNil(disabled.tool(named: "workspace"))
    }
    #endif

    func testSelectionRejectsForeignAndStaleInstancesAfterArchiveRestore() async throws {
        let owner = makeAgent()
        let first = try await owner.prepareInitialSession()
        let next = await owner.createSession()
        XCTAssertFalse(owner.recordSelectedSession(AISession(id: first.id)))
        let foreign = await makeAgent(id: "foreign").createSession()
        XCTAssertFalse(owner.recordSelectedSession(foreign))
        try await owner.sessionManager.archiveSession(first.id)
        XCTAssertFalse(owner.sessionManager.isActive(first))
        XCTAssertFalse(owner.recordSelectedSession(first))
        let fallback = try await owner.prepareInitialSession()
        XCTAssertTrue(fallback === next)
        let restored = try await owner.sessionManager.restoreArchivedSession(first.id)
        XCTAssertFalse(owner.recordSelectedSession(first))
        XCTAssertTrue(owner.sessionManager.isActive(restored))
        XCTAssertTrue(owner.recordSelectedSession(restored))
        XCTAssertTrue(owner.lastSelectedSession === restored)
        let again = try await owner.prepareInitialSession()
        XCTAssertTrue(again === restored)
    }

    func testLifecycleNotificationsAreCommittedAndAllowAsyncRepreparation() async throws {
        let owner = makeAgent()
        let changes = Locked<[AISessionManager.LifecycleChange]>(wrappedValue: [])
        let rebound = Locked<Task<AISession, Error>?>(wrappedValue: nil)
        let observer = NotificationCenter.default.addObserver(
            forName: AISessionManager.sessionsDidChangeNotification, object: nil, queue: nil
        ) { notification in
            guard notification.object as? AISessionManager === owner.sessionManager,
                  let change = notification.userInfo?["change"] as? AISessionManager.LifecycleChange else {
                return
            }
            changes.mutate {
                $0.append(change)
            }
            if change == .archived {
                let ids = notification.userInfo?["sessionIDs"] as? [String] ?? []
                XCTAssertTrue(ids.allSatisfy {
                    owner.session(id: $0) == nil
                })
                rebound.wrappedValue = Task {
                    try await owner.prepareInitialSession()
                }
            }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
        }
        let first = try await owner.prepareInitialSession()
        let next = await owner.createSession()
        try await owner.sessionManager.archiveSession(first.id)
        let reboundTask = try XCTUnwrap(rebound.wrappedValue)
        let selected = try await reboundTask.value
        XCTAssertTrue(selected === next)
        let restored = try await owner.sessionManager.restoreArchivedSession(first.id)
        let merged = try await owner.sessionManager.mergeSessions([restored.id, next.id])
        XCTAssertTrue(owner.sessionManager.isActive(merged))
        try await owner.sessionManager.archiveSession(restored.id)
        let secondRebound = try XCTUnwrap(rebound.wrappedValue)
        _ = try await secondRebound.value
        try await owner.sessionManager.purgeArchivedSession(restored.id)
        XCTAssertEqual(changes.wrappedValue, [
            .restoredAll, .created, .created, .archived, .restored, .merged, .archived, .purged
        ])
    }
}

private final class PreparationCancellingDelegate: AIAgentDelegate {
    func aiAgent(_ aiAgent: AIAgent, didCreateSession session: AISession) {
        withUnsafeCurrentTask {
            $0?.cancel()
        }
    }
}

private final class PreparationSelectionStore: SessionSelectionStore, @unchecked Sendable {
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

private struct PreparationTool: ToolProtocol {
    let name = "workspace"
    let description = "Selection test tool"
    let parameters = Tool.Schema(properties: [:])
    let safetyLevel: Tool.SafetyLevel = .safe

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        .text("test")
    }
}

private actor PreparationStorage: SessionStorage {
    let entered = ReadySignal()
    let release = ReadySignal()
    private var snapshots: [String: SessionSnapshot]
    private var holdLoad: Bool
    private var failLoad: Bool
    private let archivedSnapshots: [SessionSnapshot]
    private let failArchiveLoad: Bool
    private var loads = 0
    private var saves = 0

    init(
        snapshots: [SessionSnapshot] = [], holdLoad: Bool = false, failLoad: Bool = false,
        archivedSnapshots: [SessionSnapshot] = [], failArchiveLoad: Bool = false
    ) {
        self.snapshots = Dictionary(uniqueKeysWithValues: snapshots.map {
            ($0.id, $0)
        })
        self.holdLoad = holdLoad
        self.failLoad = failLoad
        self.archivedSnapshots = archivedSnapshots
        self.failArchiveLoad = failArchiveLoad
    }

    func counts() -> (loads: Int, saves: Int) {
        (loads, saves)
    }

    func setFailLoad(_ value: Bool) {
        failLoad = value
    }

    func save(session: SessionSnapshot) {
        saves += 1
        snapshots[session.id] = session
    }

    func load(id: String) -> SessionSnapshot? {
        snapshots[id]
    }

    func loadAll() async throws -> [SessionSnapshot] {
        loads += 1
        if holdLoad {
            holdLoad = false
            await entered.signal()
            await release.wait()
        }
        if failLoad {
            throw SessionLifecycleError.invalid("Injected restore failure")
        }
        return snapshots.values.sorted {
            $0.id < $1.id
        }
    }

    func loadArchived() throws -> [SessionSnapshot] {
        if failArchiveLoad {
            throw SessionLifecycleError.invalid("Injected archive reference failure")
        }
        return archivedSnapshots
    }

    func delete(id: String) throws {
        throw SessionLifecycleError.unsupported
    }
}
