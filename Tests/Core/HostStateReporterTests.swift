import XCTest
@testable import AppAgent

final class HostStateReporterTests: XCTestCase {
    /// 第一帧发完整状态；之后没变就不发，变了只发变的字段和删掉的字段。
    func testFirstFrameIsFullStateThenOnlyChangedFields() async throws {
        let store = HostStateStore()
        store.setFields(["page": "home", "map.viewport": "a"])
        store.setDescription("当前最上层页面", forKey: "page")
        let reporter = HostStateReporter()
        try await reporter.installProvider(store)
        let runID = UUID()
        await reporter.startRun(runID)

        let first = try await requireFrame(reporter, runID)
        XCTAssertEqual(first.mode, .state)
        XCTAssertEqual(first.payloads, [.state(HostState(
            fields: ["page": "home", "map.viewport": "a"],
            descriptions: ["page": "当前最上层页面"]
        ))])
        try await reporter.commit(first)

        let unchanged = try await reporter.prepare(runID: runID)
        XCTAssertNil(unchanged, "状态没变就不该再发")

        store.setField("b", forKey: "map.viewport")
        store.setField(nil, forKey: "page")
        let second = try await requireFrame(reporter, runID)
        XCTAssertEqual(second.payloads, [.change(HostStateChange(changed: ["map.viewport": "b"], removed: ["page"]))])
    }

    /// 只有模型请求成功才算看到：丢弃的帧下次重发；上下文压缩后、新一轮都重发全量。
    func testFullStateIsResentUntilCommittedAndAfterReset() async throws {
        let store = HostStateStore()
        store.setFields(["page": "home"])
        let reporter = HostStateReporter()
        try await reporter.installProvider(store)
        let runID = UUID()
        await reporter.startRun(runID)

        let dropped = try await requireFrame(reporter, runID)
        await reporter.discard(dropped)
        let retried = try await requireFrame(reporter, runID)
        XCTAssertEqual(retried.mode, .state)

        // 请求途中上下文被压缩：这帧照样提交，下一帧仍是全量。
        await reporter.invalidateModelBaseline()
        try await reporter.commit(retried)
        let afterCompaction = try await requireFrame(reporter, runID)
        XCTAssertEqual(afterCompaction.mode, .state)

        let nextRun = UUID()
        await reporter.startRun(nextRun)
        do {
            try await reporter.commit(afterCompaction)
            XCTFail("上一轮准备的帧不能在新一轮提交")
        } catch {
        }
        let fresh = try await reporter.prepare(runID: nextRun)
        XCTAssertEqual(fresh?.mode, .state)
    }

    /// 事件随下一帧发出、只发一次；状态没变时这一帧只有事件。
    func testStoreEventReachesNextFrameOnce() async throws {
        let store = HostStateStore()
        store.setFields(["page": "home"])
        let reporter = HostStateReporter()
        try await reporter.installProvider(store)
        let runID = UUID()
        await reporter.startRun(runID)
        try await reporter.commit(try await requireFrame(reporter, runID))

        store.postEvent(trigger: "tap", action: "open-detail", detail: "poi=1")
        for _ in 0..<100 {
            if await !reporter.pendingEvents().isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let frame = try await requireFrame(reporter, runID)
        XCTAssertEqual(frame.mode, .event)
        guard case .event(let event) = frame.payloads.first else {
            return XCTFail("应只带事件")
        }
        XCTAssertEqual(event.action, "open-detail")
        XCTAssertTrue(frame.payloads[0].modelText.contains("\"detail\":\"poi=1\""))
        try await reporter.commit(frame)
        let after = try await reporter.prepare(runID: runID)
        XCTAssertNil(after)
    }

    /// 宿主读取卡住（还不响应取消）：请求不能跟着挂，超时后沿用上一份状态。
    func testUnresponsiveProviderDoesNotHangRequest() async throws {
        let reporter = HostStateReporter()
        await reporter.setStateReadTimeout(0.2)
        let provider = StallingProvider()
        try await reporter.installProvider(provider)
        await provider.setStalls(true)
        let runID = UUID()
        await reporter.startRun(runID)

        let started = Date()
        let frame = try await reporter.prepare(runID: runID)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "超时后必须继续，不能等宿主慢慢返回")
        XCTAssertEqual(frame?.payloads, [.state(HostState(fields: ["page": "installed"]))], "超时沿用上一份状态")
    }

    /// 超长字段截断并注明，不让大段内容每帧都发给模型。
    func testOversizedFieldIsTruncated() async throws {
        let store = HostStateStore()
        store.setFields(["content": String(repeating: "x", count: 30)])
        let reporter = HostStateReporter()
        await reporter.setFieldCharacterLimit(10)
        try await reporter.installProvider(store)
        let content = await reporter.currentFields()?["content"]
        XCTAssertEqual(content, String(repeating: "x", count: 10) + "…（已截断，原文 30 字）")
    }

    /// 换了来源之后，旧来源迟到的读取结果作废，不能覆盖新状态。
    func testLateReadFromReplacedProviderIsDropped() async throws {
        let reporter = HostStateReporter()
        let slow = StallingProvider()
        await slow.setDelay(0.3)
        let replacement = HostStateStore()
        replacement.setFields(["page": "replacement"])

        async let oldInstall = reporter.installProvider(slow)
        try await Task.sleep(nanoseconds: 50_000_000)
        try await reporter.installProvider(replacement)
        let oldResult = try await oldInstall

        XCTAssertFalse(oldResult)
        let page = await reporter.currentFields()?["page"]
        XCTAssertEqual(page, "replacement")
    }

    /// store 不持有reporter：会话没了，reporter跟着释放，之后再发事件也不出事。
    func testReporterIsNotRetainedByStore() async throws {
        let store = HostStateStore()
        var reporter: HostStateReporter? = HostStateReporter()
        weak var weakReporter = reporter
        _ = try await reporter?.installProvider(store)
        reporter = nil
        for _ in 0..<50 where weakReporter != nil {
            await Task.yield()
        }
        XCTAssertNil(weakReporter)
        store.postEvent(trigger: "tap", action: "after-release", detail: nil)
    }

    /// app_state 工具现读会话装上的那个来源；没装来源时报错而不是返回空。
    func testAppStateToolReadsInstalledProvider() async throws {
        let session = AISession(id: "app-state-tool")
        let tool = AppStateTool()
        let missing = try await tool.execute(arguments: [:], session: session)
        guard case .error = missing else {
            return XCTFail("没装来源应报错")
        }

        let store = HostStateStore()
        store.setFields(["page": "home"])
        try await session.installHostStateProvider(store)
        store.setField("detail", forKey: "page")
        let output = try await tool.execute(arguments: [:], session: session)
        guard case .json(let value) = output else {
            return XCTFail("应返回 JSON")
        }
        XCTAssertEqual(value, .object(["page": .string("detail")]))
    }

    /// 端到端：第一次请求带完整状态；工具改了一个字段后，下一次请求只带这个字段的变化。
    func testRequestsCarryFullStateThenOnlyChangedField() async throws {
        let store = HostStateStore()
        store.setFields(["page": "home", "map.viewport": "a"])
        let tools = ToolCentral()
        await tools.register(MovingMapTool(store: store))
        let providers = ModelProviderCentral()
        let provider = HostContextRecordingProvider()
        await providers.register(name: "p", provider: provider)
        let agent = AIAgent(
            id: "host-state-\(UUID().uuidString)",
            profile: AIAgentProfile(autoPersist: false, registerBuiltInTools: false),
            context: AIAgentContext(hostStateProvider: store),
            toolCentral: tools, providerCentral: providers,
            modelPolicy: ModelPolicy(primary: "p/m"),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession(title: "Host state")

        for await _ in session.sendMessage("go") {
        }

        let frames = provider.recordedFrames()
        XCTAssertEqual(frames.count, 2)
        XCTAssertTrue(frames[0].contains("\"kind\":\"host_state\""))
        XCTAssertTrue(frames[0].contains("\"page\":\"home\""))
        XCTAssertTrue(frames[1].contains("\"kind\":\"host_state_change\""))
        XCTAssertTrue(frames[1].contains("\"map.viewport\":\"b\""))
        XCTAssertFalse(frames[1].contains("\"page\""), "没变的字段不该重发")
    }

    func testContextDefaultsAcrossCreationRestoreMergeAndDelegatedMask() async throws {
        XCTAssertNil(AIAgentContext().hostStateProvider)
        let storage = InMemorySessionStorage()
        let store = HostStateStore()
        store.setField("home", forKey: "page")
        let agent = stateAgent(store, storage: storage)
        let first = await agent.createSession(title: "First")
        let second = await agent.createSession(title: "Second")
        first.context.promptParts = [.content(SystemPrompt("first-only"))]
        try await first.installHostStateProvider(ValueStateProvider(fields: ["page": "first-only"]))
        first.addUserMessage("one")
        second.addUserMessage("two")
        let merged = try await agent.sessionManager.mergeSessions([first.id, second.id])
        let delegated = AISession(id: "child", agentMask: first.agentMask, delegationDepth: 1)
        await first.removeHostStateProvider()
        XCTAssertTrue(merged.context.promptParts.isEmpty)
        XCTAssertTrue(delegated.context.promptParts.isEmpty)
        XCTAssertFalse(first.context === second.context)
        XCTAssertFalse(first.hostStateReporter === second.hostStateReporter)
        try await agent.sessionManager.saveAll()
        let currentStore = HostStateStore()
        currentStore.setField("restored-current", forKey: "page")
        let restarted = stateAgent(currentStore, storage: storage)
        try await restarted.restoreAll()
        let restored = try XCTUnwrap(restarted.session(id: first.id))
        for session in [first, second, merged, delegated] {
            let fields = await session.hostStateReporter.readCurrentState()
            XCTAssertEqual(fields, ["page": "home"])
        }
        let restoredFields = await restored.hostStateReporter.readCurrentState()
        XCTAssertEqual(restoredFields, ["page": "restored-current"])
        XCTAssertTrue(restored.context.promptParts.isEmpty)
        let run = UUID()
        await first.hostStateReporter.startRun(run)
        try await first.hostStateReporter.commit(try await requireFrame(first.hostStateReporter, run))
        let otherRun = UUID()
        await second.hostStateReporter.startRun(otherRun)
        let frame = try await requireFrame(second.hostStateReporter, otherRun)
        XCTAssertEqual(frame.mode, .state, "Baselines must not be shared")
    }

    func testDefaultOverrideRemovalSwitchAndAppState() async throws {
        let first = HostStateStore()
        first.setFields(["page": "first", "old": "value"])
        let agent = stateAgent(first)
        let session = await agent.createSession()
        let reporter = session.hostStateReporter
        let run = UUID()
        await reporter.startRun(run)
        try await reporter.commit(try await requireFrame(reporter, run))
        let token = agent.context.hostStateProviderBinding?.id
        agent.profile.toolPrompts["x"] = "unrelated"
        agent.profile = AIAgentProfile(identity: "Changed fixed profile", registerBuiltInTools: false)
        agent.hostProfile = HostAppProfile(name: "Changed host definition")
        XCTAssertEqual(agent.context.hostStateProviderBinding?.id, token)
        let unchanged = try await reporter.prepare(runID: run)
        XCTAssertNil(unchanged)

        let override = HostStateStore()
        override.setField("override", forKey: "page")
        try await session.installHostStateProvider(override)
        let overridden = try await requireFrame(reporter, run)
        XCTAssertEqual(overridden.mode, .state)
        XCTAssertEqual(overridden.modelFields, ["page": "override"])
        try await reporter.commit(overridden)
        agent.context.hostStateProvider = ValueStateProvider(fields: ["page": "new-default"])
        let stillOverride = await reporter.readCurrentState()
        XCTAssertEqual(stillOverride, ["page": "override"])
        await session.removeHostStateProvider()
        let reset = try await requireFrame(reporter, run)
        XCTAssertEqual(reset.mode, .state)
        XCTAssertEqual(reset.modelFields, ["page": "new-default"])
        try await reporter.commit(reset)
        let output = try await AppStateTool().execute(arguments: [:], session: session)
        guard case .json(let value) = output else {
            return XCTFail("app_state must use the default")
        }
        XCTAssertEqual(value, .object(["page": .string("new-default")]))
        let stableValueProvider = try await reporter.prepare(runID: run)
        XCTAssertNil(stableValueProvider, "Value providers must retain the baseline across requests")

        let prepared = try await requireFrame(reporter, run, forceFull: true)
        agent.context.hostStateProvider = ValueStateProvider(fields: [:])
        do {
            try await reporter.commit(prepared)
            XCTFail("Changed default must reject an in-flight preparation")
        } catch {
        }
        let empty = try await requireFrame(reporter, run)
        XCTAssertEqual(empty.payloads, [.state(HostState(fields: [:]))])
        agent.context.hostStateProvider = nil
        let missing = await reporter.readCurrentState()
        XCTAssertNil(missing, "A live nil default must not fall back to the old mask")
    }

    func testFailedDifferentDefaultClearsOldStateAndEvents() async throws {
        let store = HostStateStore()
        store.setField("old", forKey: "page")
        let agent = stateAgent(store)
        let session = await agent.createSession()
        let reporter = session.hostStateReporter
        _ = await reporter.readCurrentState()
        await reporter.post(HostEvent(trigger: "tap", action: "old-event"))
        agent.context.hostStateProvider = ValueStateProvider(fields: [:], fails: true)
        let fields = await reporter.readCurrentState()
        let events = await reporter.pendingEvents()
        let seen = await reporter.currentModelSeenFields()
        XCTAssertNil(fields)
        XCTAssertNil(seen)
        XCTAssertTrue(events.isEmpty)
        let run = UUID()
        await reporter.startRun(run)
        do {
            _ = try await reporter.prepare(runID: run)
            XCTFail("A failed new source must not silently continue with old LLM context")
        } catch {
            XCTAssertEqual(error as? HostStateReporterError, .stateReadTimedOut(seconds: 0.01))
        }
    }

    func testDefaultEventsBufferedBeforeFirstReadAndIndependentDelivery() async throws {
        let store = HostStateStore()
        store.setField("home", forKey: "page")
        let agent = stateAgent(store)
        let first = await agent.createSession()
        let second = await agent.createSession()
        store.postEvent(trigger: "tap", action: "before-read", detail: nil)
        for session in [first, second] {
            await waitForEvents(session.hostStateReporter)
            let run = UUID()
            await session.hostStateReporter.startRun(run)
            let frame = try await requireFrame(session.hostStateReporter, run)
            XCTAssertEqual(frame.eventIds.count, 1)
            try await session.hostStateReporter.commit(frame)
            let after = try await session.hostStateReporter.prepare(runID: run)
            XCTAssertNil(after)
        }
        let replacement = HostStateStore()
        agent.context.hostStateProvider = replacement
        _ = await first.hostStateReporter.readCurrentState()
        store.postEvent(trigger: "tap", action: "stale", detail: nil)
        replacement.postEvent(trigger: "tap", action: "replacement", detail: nil)
        await waitForEvents(first.hostStateReporter)
        let events = await first.hostStateReporter.pendingEvents()
        XCTAssertEqual(events.map(\.action), ["replacement"])
    }

    func testUnreadDefaultEventIngressIsBounded() async throws {
        let store = HostStateStore()
        let context = AIAgentContext(hostStateProvider: store)
        let session = AISession(id: "unread-events", context: AISessionContext(defaultContext: context))
        for index in 0..<(HostStateReporter.maxPendingEventCount + 32) {
            store.postEvent(trigger: "tap", action: "event-\(index)", detail: nil)
        }
        for _ in 0..<100 {
            if await session.hostStateReporter.pendingEvents().count == HostStateReporter.maxPendingEventCount {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let events = await session.hostStateReporter.pendingEvents()
        XCTAssertEqual(events.count, HostStateReporter.maxPendingEventCount)
        XCTAssertEqual(events.first?.action, "event-32")
    }

    func testRemovedSourceClearsFactsOnlyAfterSuccessfulCommit() async throws {
        let store = HostStateStore()
        store.setField("home", forKey: "page")
        let context = AIAgentContext(hostStateProvider: store)
        let reporter = AISessionContext(defaultContext: context).hostStateReporter
        let run = UUID()
        await reporter.startRun(run)
        try await reporter.commit(try await requireFrame(reporter, run))
        context.hostStateProvider = nil
        let current = await reporter.readCurrentState()
        XCTAssertNil(current)
        let cleared = try await requireFrame(reporter, run)
        XCTAssertEqual(cleared.payloads, [.state(HostState(fields: [:]))])
        await reporter.discard(cleared)
        let retry = try await requireFrame(reporter, run)
        XCTAssertEqual(retry.payloads, cleared.payloads)
        try await reporter.commit(retry)
        let unchanged = try await reporter.prepare(runID: run)
        XCTAssertNil(unchanged)
        await reporter.invalidateModelBaseline()
        let afterCompaction = try await requireFrame(reporter, run)
        XCTAssertEqual(afterCompaction.payloads, cleared.payloads)
        try await reporter.commit(afterCompaction)
        let forced = try await requireFrame(reporter, run, forceFull: true)
        XCTAssertEqual(forced.payloads, cleared.payloads)
        let restored = HostStateReporter()
        let next = UUID()
        await restored.startRun(next, hasHostContextHistory: true)
        let full = try await requireFrame(restored, next)
        XCTAssertEqual(full.payloads, [.state(HostState(fields: [:]))])
    }

    func testExplicitDetachedContextAndLateChangedDefaultRead() async throws {
        let fallback = ValueStateProvider(fields: ["page": "detached"])
        let detached = AISession(id: "detached", agentMask: AIAgentMask(
            profile: .init(promptBuilders: []), toolCentral: ToolCentral()
        ), context: AISessionContext(defaultContext: AIAgentContext(hostStateProvider: fallback)))
        let fields = await detached.hostStateReporter.readCurrentState()
        XCTAssertEqual(fields, fallback.fields)

        let entered = expectation(description: "old host read entered")
        let slow = GatedStateProvider(entered: entered)
        let agent = stateAgent(slow)
        let session = await agent.createSession()
        let run = UUID()
        await session.hostStateReporter.startRun(run)
        let preparation = Task {
            try await session.hostStateReporter.prepare(runID: run)
        }
        await fulfillment(of: [entered], timeout: 1)
        agent.context.hostStateProvider = fallback
        await slow.release.signal()
        do {
            _ = try await preparation.value
            XCTFail("Late default read must not prepare old state")
        } catch {
            XCTAssertEqual(error as? HostStateReporterError, .stalePreparation)
        }
        let fresh = try await requireFrame(session.hostStateReporter, run)
        XCTAssertEqual(fresh.modelFields, fallback.fields)
    }

    private func stateAgent(_ provider: any HostStateProvider, storage: any SessionStorage = InMemorySessionStorage()) -> AIAgent {
        AIAgent(
            id: "defaults", profile: .init(autoPersist: false, registerBuiltInTools: false),
            context: AIAgentContext(hostStateProvider: provider),
            toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(), sessionStorage: storage
        )
    }

    func testCentralReplacementWithSameIDKeepsContextAndHostSnapshotsIndependent() async throws {
        let central = AIAgentCentral()
        let firstContext = AIAgentContext(hostStateProvider: ValueStateProvider(fields: ["page": "first"]))
        let originalHost = HostAppProfile(name: "Example", summary: "Static summary", definition: "Static definition")
        let firstAgent = await central.create(
            name: "same-id",
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            hostProfile: originalHost,
            context: firstContext,
            toolCentral: ToolCentral(),
            providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: InMemorySessionStorage()
        )
        let first = AISession(id: "same-session-id", agentMask: firstAgent.buildMask())
        firstAgent.hostProfile.definition = "Updated definition"
        XCTAssertEqual(first.agentMask?.hostProfile, originalHost)
        XCTAssertEqual(firstAgent.buildMask().hostProfile.definition, "Updated definition")
        XCTAssertEqual(originalHost.systemPrompt?.text, "# Host App\nName: Example\n\nStatic summary\n\nStatic definition")
        XCTAssertNil(HostAppProfile().systemPrompt)
        XCTAssertEqual(firstAgent.profile.promptBuilders.count, 1, "Host definition must not be copied into builders")
        XCTAssertTrue(firstAgent.context === firstContext)
        XCTAssertNil(firstAgent.activateSessionHandler, "Host context must work without mounted UI")

        let reused = await central.create(name: "same-id", context: AIAgentContext())
        XCTAssertTrue(reused === firstAgent)
        XCTAssertTrue(reused.context === firstContext)
        let removed = await central.remove(name: "same-id")
        XCTAssertTrue(removed === firstAgent)
        let secondAgent = await central.create(
            name: "same-id",
            profile: .init(autoPersist: false, registerBuiltInTools: false),
            context: AIAgentContext(hostStateProvider: ValueStateProvider(fields: ["page": "second"])),
            toolCentral: ToolCentral(),
            providerCentral: ModelProviderCentral(),
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: InMemorySessionStorage()
        )
        let second = AISession(id: "same-session-id", agentMask: secondAgent.buildMask())
        XCTAssertEqual(firstAgent.id, secondAgent.id)
        XCTAssertFalse(firstAgent.context === secondAgent.context)
        XCTAssertFalse(first.hostStateReporter === second.hostStateReporter)
        let firstFields = await first.hostStateReporter.readCurrentState()
        let secondFields = await second.hostStateReporter.readCurrentState()
        XCTAssertEqual(firstFields, ["page": "first"])
        XCTAssertEqual(secondFields, ["page": "second"])
        secondAgent.context.hostStateProvider = nil
        let stillFirst = await first.hostStateReporter.readCurrentState()
        XCTAssertEqual(stillFirst, firstFields)
    }

    func testSessionExplicitContextReplacesDefaultWithoutCopyingRuntimeInputs() async throws {
        let agent = stateAgent(ValueStateProvider(fields: ["page": "agent"]))
        agent.context.promptBuilders = [PromptBuilder("runtime rule")]
        agent.context.messageContextProviders = [BuiltInMessageContext()]
        let local = AISessionContext(
            promptParts: [.content(SystemPrompt("session rule"))],
            messageContextProviders: [BuiltInMessageContext()],
            defaultContext: AIAgentContext(hostStateProvider: ValueStateProvider(fields: ["page": "local"]))
        )
        let session = AISession(id: "explicit", agentMask: agent.buildMask(), context: local)
        XCTAssertTrue(session.context === local)
        XCTAssertTrue(session.hostStateReporter === local.hostStateReporter)
        let fields = await session.hostStateReporter.readCurrentState()
        XCTAssertEqual(fields, ["page": "local"])
        let ordinary = await agent.createSession()
        XCTAssertTrue(ordinary.context.defaultContext === agent.context)
        XCTAssertTrue(ordinary.context.promptParts.isEmpty)
        XCTAssertTrue(ordinary.context.messageContextProviders.isEmpty, "Agent providers are not copied into session inputs")
        try await local.installHostStateProvider(ValueStateProvider(fields: ["page": "override"]))
        let override = await session.hostStateReporter.readCurrentState()
        XCTAssertEqual(override, ["page": "override"])
        await local.removeHostStateProvider()
        let removed = await session.hostStateReporter.readCurrentState()
        XCTAssertEqual(removed, fields)
    }

    func testAgentReleaseRetainsActualContextSourceWithoutProfileFallback() async throws {
        var agent: AIAgent? = stateAgent(ValueStateProvider(fields: ["page": "initial"]))
        await agent?.ensureReady()
        weak var weakAgent = agent
        weak var weakContext = agent?.context
        let mask = try XCTUnwrap(agent?.buildMask())
        let session = AISession(id: "without-ui", agentMask: mask)
        agent?.context.hostStateProvider = ValueStateProvider(fields: ["page": "latest"])
        agent = nil
        for _ in 0..<100 where weakAgent != nil {
            await Task.yield()
        }
        XCTAssertNil(weakAgent)
        XCTAssertNil(mask.agent)
        XCTAssertNotNil(weakContext, "The default closure must retain context, not the agent")
        let fields = await session.hostStateReporter.readCurrentState()
        XCTAssertEqual(fields, ["page": "latest"])
        weakContext?.hostStateProvider = nil
        let removed = await session.hostStateReporter.readCurrentState()
        XCTAssertNil(removed, "Releasing the agent must not restore an old source")
        weakContext?.hostStateProvider = ValueStateProvider(fields: ["page": "after-release"])
        let replaced = await session.hostStateReporter.readCurrentState()
        XCTAssertEqual(replaced, ["page": "after-release"])
        let detached = AISession(id: "mask-after-release", agentMask: mask)
        let detachedFields = await detached.hostStateReporter.readCurrentState()
        XCTAssertNil(detachedFields, "A mask carries no dynamic context fallback")
    }

    func testSameProviderReassignmentCreatesNewBindingAndInvalidatesPreparation() async throws {
        let provider = ValueStateProvider(fields: ["page": "same"])
        let context = AIAgentContext(hostStateProvider: provider)
        let session = AISession(id: "same-source", context: AISessionContext(defaultContext: context))
        let run = UUID()
        await session.hostStateReporter.startRun(run)
        let prepared = try await requireFrame(session.hostStateReporter, run)
        let originalToken = try XCTUnwrap(context.hostStateProviderBinding?.id)
        context.hostStateProvider = provider
        XCTAssertNotEqual(context.hostStateProviderBinding?.id, originalToken)
        do {
            try await session.hostStateReporter.commit(prepared)
            XCTFail("A reassignment must invalidate the in-flight preparation")
        } catch {
            XCTAssertEqual(error as? HostStateReporterError, .preparationNotFound)
        }
        let fresh = try await requireFrame(session.hostStateReporter, run)
        XCTAssertEqual(fresh.mode, .state)
        XCTAssertEqual(fresh.modelFields, provider.fields)
    }

    private func waitForEvents(_ reporter: HostStateReporter) async {
        for _ in 0..<100 {
            if await !reporter.pendingEvents().isEmpty {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func requireFrame(_ reporter: HostStateReporter, _ runID: UUID, forceFull: Bool = false) async throws -> PreparedHostContext {
        let frame = try await reporter.prepare(runID: runID, forceFullState: forceFull)
        return try XCTUnwrap(frame)
    }

    func testStableTextSortsKeys() {
        XCTAssertEqual(HostStateStore.stableText(from: ["b": 1, "a": ["x", "y"]]), "{\"a\":[\"x\",\"y\"],\"b\":1}")
        XCTAssertEqual(HostStateStore.stableText(from: "plain"), "plain")
    }
}

/// 模拟「用户挪了地图」：工具执行时改一个字段。
private struct MovingMapTool: ToolProtocol {
    let store: HostStateStore
    let name = "move_map"
    let description = "Move the map."
    let parameters = Tool.Schema(properties: [:], required: [])
    let safetyLevel: Tool.SafetyLevel = .safe

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        store.setField("b", forKey: "map.viewport")
        return .text("moved")
    }
}

/// 第一次请求调工具，第二次结束；记下每次请求带的宿主上下文文本。
private final class HostContextRecordingProvider: ModelProvider, @unchecked Sendable {
    let name = "host-context-recorder"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "m")]
    let requestTimeout: TimeInterval = 5
    private let lock = NSLock()
    private var frames: [String] = []

    func recordedFrames() -> [String] {
        lock.lock()
        defer {
            lock.unlock()
        }
        return frames
    }

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let frame = messages.last { message in
            message.isHostContext
        }?.hostContextPayloads.map(\.modelText).joined(separator: "\n") ?? ""
        lock.lock()
        frames.append(frame)
        let isFirst = frames.count == 1
        lock.unlock()
        return AsyncThrowingStream { continuation in
            if isFirst {
                continuation.yield(.toolCall(.init(id: "call-1", name: "move_map", arguments: [:])))
                continuation.yield(.done(stopReason: .toolUse))
            } else {
                continuation.yield(.textDelta("done"))
                continuation.yield(.done(stopReason: .endTurn))
            }
            continuation.finish()
        }
    }
}

/// 可控的宿主：可以让读取卡住且不响应取消，或延迟返回。
private actor StallingProvider: HostStateProvider {
    private var stalls = false
    private var delay: TimeInterval = 0

    func setStalls(_ value: Bool) {
        stalls = value
    }

    func setDelay(_ seconds: TimeInterval) {
        delay = seconds
    }

    func currentState() async throws -> [String: String] {
        if stalls {
            // 模拟卡在等主线程回调：忽略取消，2 秒后才回来。
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return ["page": "late"]
        }
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            return ["page": "slow"]
        }
        return ["page": "installed"]
    }
}

private struct GatedStateProvider: HostStateProvider, @unchecked Sendable {
    let entered: XCTestExpectation
    let release = ReadySignal()

    func currentState() async throws -> [String: String] {
        entered.fulfill()
        await release.wait()
        return ["page": "slow"]
    }
}

private struct ValueStateProvider: HostStateProvider {
    let fields: [String: String]
    var fails = false

    func currentState() async throws -> [String: String] {
        if fails {
            throw HostStateReporterError.stateReadTimedOut(seconds: 0.01)
        }
        return fields
    }
}
