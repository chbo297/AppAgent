import XCTest
@testable import AppAgent

/// 宿主工具集（namespace 前缀、重名拒绝）与按需加载组（load_tools）。
final class HostToolSetTests: XCTestCase {

    private struct EchoTool: ToolProtocol {
        let name: String
        var deferredGroup: String? = nil
        var enabled = true
        let description = "Echo."
        let operationGuides = ["read": "Read result fields"]
        let parameters = Tool.Schema(properties: [:], required: [])

        func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
            .text("echo \(name)")
        }
    }

    func testSpecializedBuiltInsHaveRegisteredGroups() async {
        let registry = ToolCentral()
        let tools: [any ToolProtocol] = [
            DeviceInfoTool(deferredGroup: ToolGroups.environment),
            HostInfoTool(deferredGroup: ToolGroups.environment),
            WebFetchTool(deferredGroup: ToolGroups.research),
            DelegateTaskTool(deferredGroup: ToolGroups.research),
            HapticTool(deferredGroup: ToolGroups.feedback),
            TextToSpeechTool(deferredGroup: ToolGroups.feedback)
        ]
        for tool in tools {
            await registry.register(tool)
        }
        let summaries = await registry.deferredGroupSummaries()
        XCTAssertEqual(Set(summaries.keys), ["environment", "research", "feedback"])
        XCTAssertNil(ClipboardTool().deferredGroup)
        XCTAssertNil(ClarifyTool().deferredGroup)
    }

    func testHostToolsArePrefixedAndKeepTheirLocalName() async throws {
        let central = ToolCentral()
        try await central.registerHost(HostToolSet(
            namespace: "bdmap", displayName: "百度地图", summary: "作用于百度地图的业务与页面",
            tools: [EchoTool(name: "route")]
        ))
        let tools = await central.resolveTools()
        let tool = try XCTUnwrap(tools["bdmap_route"])
        XCTAssertNil(tools["route"])
        XCTAssertEqual(tool.origin, .host(namespace: "bdmap"))
        XCTAssertEqual(tool.localName, "route")
        XCTAssertEqual(tool.operationGuides, ["read": "Read result fields"])
        let output = try await tool.execute(arguments: [:], session: AISession(id: "s"))
        guard case .text(let text) = output else {
            return XCTFail("expected text")
        }
        XCTAssertEqual(text, "echo route")
        let sources = await central.toolSourcesPrompt()
        let prompt = try XCTUnwrap(sources)
        XCTAssertTrue(prompt.contains("`bdmap_*` are provided by 百度地图"))
    }

    func testRegistrationRejectsReservedNamespacesAndCollisionsWithoutPartialChanges() async throws {
        let central = ToolCentral()
        await central.register(EchoTool(name: "file"))
        let reserved = HostToolSet(namespace: "file", displayName: "X", summary: "x", tools: [EchoTool(name: "a")])
        await XCTAssertThrowsErrorAsync(try await central.registerHost(reserved))
        let app = HostToolSet(namespace: "app", displayName: "X", summary: "x", tools: [EchoTool(name: "a")])
        await XCTAssertThrowsErrorAsync(try await central.registerHost(app))
        let invalid = HostToolSet(namespace: "Bd-Map", displayName: "X", summary: "x", tools: [EchoTool(name: "a")])
        await XCTAssertThrowsErrorAsync(try await central.registerHost(invalid))
        let duplicate = HostToolSet(
            namespace: "bdmap", displayName: "X", summary: "x",
            tools: [EchoTool(name: "a"), EchoTool(name: "b"), EchoTool(name: "a")]
        )
        await XCTAssertThrowsErrorAsync(try await central.registerHost(duplicate))
        let names = await Set(central.resolveTools().keys)
        XCTAssertEqual(names, ["file"], "失败的注册不能留下部分工具")

        try await central.registerHost(HostToolSet(
            namespace: "bdmap", displayName: "X", summary: "x", tools: [EchoTool(name: "a")]
        ))
        try await central.registerHost(HostToolSet(
            namespace: "bdmap", displayName: "X", summary: "x", tools: [EchoTool(name: "b")]
        ))
        let replaced = await Set(central.resolveTools().keys)
        XCTAssertEqual(replaced, ["file", "bdmap_b"], "同一 namespace 再注册整组替换")
    }

    func testDeferredOfferHidesSpentLoaderAndRestoresItWhenAnotherGroupAppears() async throws {
        let central = ToolCentral()
        await central.registerDeferredGroup(ToolGroups.debug, summary: "debugging")
        await central.register(LoadToolsTool())
        await central.register(EchoTool(name: "app_debug_probe", deferredGroup: ToolGroups.debug))
        try await central.registerHost(HostToolSet(
            namespace: "bdmap", displayName: "百度地图", summary: "map",
            tools: [EchoTool(name: "route"), EchoTool(name: "fe_capture", deferredGroup: ToolGroups.debug)]
        ))
        let agent = makeIsolatedAgent(
            profile: .init(identity: "Test", autoPersist: false, registerBuiltInTools: false),
            toolCentral: central
        )
        let session = await agent.createSession(title: "deferred")

        let before = await session.executor.availableTools(session: session).map(\.name)
        XCTAssertEqual(Set(before), ["load_tools", "bdmap_route"])
        let coldPrompt = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertTrue(promptText(coldPrompt).contains("- debug: debugging"))

        let unknown = try await LoadToolsTool().execute(arguments: ["group": .string("nope")], session: session)
        guard case .error = unknown else {
            return XCTFail("unknown group must fail")
        }
        _ = try await LoadToolsTool().execute(arguments: ["group": .string("debug")], session: session)
        let warmTools = await session.executor.availableTools(session: session)
        let after = warmTools.map(\.name)
        XCTAssertEqual(Set(after), ["bdmap_route", "app_debug_probe", "bdmap_fe_capture"])
        session.syncInstalledTools(warmTools)
        XCTAssertNil(session.tool(named: LoadToolsTool.toolName))
        let warmPrompt = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertFalse(hasDeferredSection(warmPrompt))
        XCTAssertTrue(promptText(warmPrompt).contains("Tools named `bdmap_*`"))

        await central.register(EchoTool(name: "unregistered_probe", deferredGroup: "device_tools"))
        let withoutGroupSummary = await session.executor.availableTools(session: session).map(\.name)
        XCTAssertEqual(withoutGroupSummary, after, "a group without a registered summary is not loadable")

        await central.registerDeferredGroup("device_tools", summary: "device info")
        let reopened = await session.executor.availableTools(session: session).map(\.name)
        XCTAssertEqual(Set(reopened), Set(after).union(["load_tools"]))
        let updatedPrompt = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertTrue(promptText(updatedPrompt).contains("- device_tools: device info"))
        XCTAssertFalse(promptText(updatedPrompt).contains("- debug: debugging"))
    }

    func testDeferredDiscoveryFollowsSessionPolicyAndEnabledTools() async throws {
        let central = ToolCentral()
        await central.register(LoadToolsTool())
        await central.register(EchoTool(name: "included", deferredGroup: "debug"))
        await central.register(EchoTool(name: "excluded", deferredGroup: "debug"))
        await central.register(EchoTool(name: "disabled", deferredGroup: "debug", enabled: false))
        let agent = makeIsolatedAgent(
            profile: .init(identity: "Test", autoPersist: false, registerBuiltInTools: false),
            toolCentral: central
        )
        let session = await agent.createSession(
            title: "deferred", toolPolicy: .init(excludedNames: ["included", "excluded"])
        )

        let noGroup = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertFalse(hasDeferredSection(noGroup))
        let noTools = await session.executor.availableTools(session: session)
        XCTAssertTrue(noTools.isEmpty)
        let rejected = try await LoadToolsTool().execute(arguments: ["group": .string("debug")], session: session)
        guard case .error = rejected else {
            return XCTFail("a group with no usable tools must fail to load")
        }

        session.toolPolicy = .init(excludedNames: ["excluded", "load_tools"])
        let noLoader = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertFalse(hasDeferredSection(noLoader))

        session.toolPolicy = .init(excludedNames: ["excluded"])
        let before = await session.executor.availableTools(session: session).map(\.name)
        XCTAssertEqual(before, ["load_tools"], "the rejected call must not load the group")
        let prompt = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertTrue(hasDeferredSection(prompt))

        let loaded = try await LoadToolsTool().execute(arguments: ["group": .string("debug")], session: session)
        guard case .text(let result) = loaded else {
            return XCTFail("expected a loaded group")
        }
        XCTAssertEqual(result, "Loaded tool group 'debug':\n- included")
        let offered = await session.executor.availableTools(session: session).map(\.name)
        XCTAssertEqual(offered, ["included"])
    }

    func testDeferredHistoryRequiresMatchingSuccessfulResult() {
        let calls: [AIAgentMessage.Content] = [
            .toolUse(.init(id: "failed", name: "load_tools", arguments: ["group": .string("failed")])),
            .toolUse(.init(id: "pending", name: "load_tools", arguments: ["group": .string("pending")])),
            .toolUse(.init(id: "loaded", name: "load_tools", arguments: ["group": .string(" debug\n")])),
            .toolUse(.init(id: "used", name: "deferred_tool", arguments: [:])),
            .toolUse(.init(id: "unoffered", name: "unoffered_tool", arguments: [:]))
        ]
        let results: [AIAgentMessage.Content] = [
            .toolResult(.init(toolCallId: "loaded", content: "Loaded tool group 'debug'")),
            .toolResult(.init(toolCallId: "failed", content: "Denied", isError: true)),
            .toolResult(.init(toolCallId: "used", content: "OK")),
            .toolResult(.init(toolCallId: "unoffered", content: "Tool not found", isError: true))
        ]
        let restored = AISession(id: "deferred-history", messages: [
            .init(role: .assistant, content: calls),
            .init(role: .user, content: results)
        ])
        let toolGroups = ["deferred_tool": "life", "unoffered_tool": "other"]
        XCTAssertEqual(restored.loadedToolGroups {
            toolGroups[$0]
        }, ["debug", "life"])
    }

    private func hasDeferredSection(_ parts: [ContentOrCacheControl<SystemPrompt>]) -> Bool {
        promptText(parts).contains("# Tools loaded on demand")
    }

    private func promptText(_ parts: [ContentOrCacheControl<SystemPrompt>]) -> String {
        parts.compactMap { part in
            guard case .content(let prompt) = part else {
                return nil
            }
            return prompt.text
        }.joined(separator: "\n")
    }

    func testPageExplanationsFollowTheEverydayUITool() async throws {
        let tools = ToolCentral()
        await tools.register(RuntimeInspectTool.ui(provider: StubRuntimeProvider()))
        let agent = makeIsolatedAgent(
            profile: AIAgentProfile(identity: "Host assistant", registerBuiltInTools: false),
            toolCentral: tools
        )
        let session = await agent.createSession()
        let rules = try XCTUnwrap(AIAgentProfile.defaultBuiltInToolPrompts["app_ui"])
        XCTAssertTrue(rules.contains("user-visible behavior"))
        XCTAssertTrue(rules.contains("relevant follow-ups"))
        XCTAssertTrue(rules.contains("requested fields or protocols"))
        let enabled = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertTrue(promptText(enabled).contains(rules))
        session.toolPolicy = .init(excludedNames: ["app_ui"])
        let disabled = await session.executor.assembleSystemPrompt(session: session)
        XCTAssertFalse(promptText(disabled).contains(rules))
    }

    func testClassParameterFollowsRuntimeInEachRequest() async throws {
        let central = ToolCentral()
        let provider = StubRuntimeProvider()
        await central.registerDeferredGroup(ToolGroups.debug, summary: "debugging")
        await central.register(LoadToolsTool())
        await central.register(RuntimeInspectTool.ui(provider: provider))
        await central.register(RuntimeInspectTool(provider: provider))
        let agent = makeIsolatedAgent(
            profile: .init(identity: "Test", autoPersist: false, registerBuiltInTools: false),
            toolCentral: central
        )
        let session = await agent.createSession()

        func nextRequest() async throws -> any ToolProtocol {
            let tools = await session.executor.availableTools(session: session)
            session.syncInstalledTools(tools)
            let offered = try XCTUnwrap(tools.first {
                $0.name == RuntimeInspectTool.uiToolName
            })
            let installed = try XCTUnwrap(session.tool(named: offered.name))
            XCTAssertEqual(Set(offered.modelParameters.properties.keys), Set(installed.modelParameters.properties.keys))
            return installed
        }

        let initial = try await nextRequest()
        XCTAssertNil(initial.modelParameters.properties["includeClasses"])
        let loader = try XCTUnwrap(session.tool(named: LoadToolsTool.toolName))
        let result = try await loader.execute(arguments: ["group": .string("debug")], session: session)
        XCTAssertTrue(result.stringValue.contains(RuntimeInspectTool.objectsToolName))

        // 即使加载先完成，本批仍使用请求发出时的执行表。
        let args: [String: JSONValue] = [
            "op": .string("view_info"), "path": .string("W0:0"), "includeClasses": .bool(true)
        ]
        guard case .error = try await initial.execute(arguments: args, session: session) else {
            return XCTFail("Loading a group must not expand a pending request")
        }
        let loaded = try await nextRequest()
        XCTAssertNotNil(loaded.modelParameters.properties["includeClasses"])
        let details = try await loaded.execute(arguments: args, session: session)
        XCTAssertEqual(details.stringValue, "implementation")

        session.toolPolicy = .init(excludedNames: [RuntimeInspectTool.objectsToolName])
        let restricted = try await nextRequest()
        XCTAssertNil(restricted.modelParameters.properties["includeClasses"])
        guard case .error = try await restricted.execute(arguments: args, session: session) else {
            return XCTFail("A loaded group must not override session policy")
        }
    }

    func testReadbackRequiresMatchingEvidence() throws {
        let tool = RuntimeInspectTool(provider: StubRuntimeProvider())
        let confirm = try XCTUnwrap(tool.directCompletion)
        let args: [String: JSONValue] = [
            "op": .string("set_view_property"), "key": .string("title"),
            "value": .string("Updated"), "path": .string("W0:0")
        ]
        let receipt = StubRuntimeProvider.receipt(path: "W0:0", key: "text", value: "Updated")
        XCTAssertNotNil(confirm(args, .json(.object(receipt))).reply())
        XCTAssertNil(confirm(args, .text("OK. text = Updated")).reply())
        for key in receipt.keys {
            var incomplete = receipt
            incomplete.removeValue(forKey: key)
            XCTAssertNil(confirm(args, .json(.object(incomplete))).reply(), key)
        }
        let changed: [String: JSONValue] = [
            "key": .string("hidden"), "path": .string("W1:1"), "readback": .string("Old"),
            "verified": .bool(false), "needsReview": .bool(true), "navigationChanged": .bool(true)
        ]
        for (key, value) in changed {
            var mismatch = receipt
            mismatch[key] = value
            XCTAssertNil(confirm(args, .json(.object(mismatch))).reply(), key)
        }
        for key in ["alpha", "backgroundColor", "frame", "selected"] {
            var edit = args
            edit["key"] = .string(key)
            let visual = StubRuntimeProvider.receipt(path: "W0:0", key: key, value: "Updated")
            XCTAssertNil(confirm(edit, .json(.object(visual))).reply())
        }
    }

    func testEditAfterInspectionRequiresSuccessfulReadOnlyBatches() async throws {
        for scenario in EditScenario.allCases {
            let central = ToolCentral()
            await central.registerDeferredGroup("debug", summary: "Runtime")
            await central.register(LoadToolsTool())
            await central.register(RuntimeInspectTool.ui(provider: StubRuntimeProvider()))
            await central.register(RuntimeInspectTool(provider: StubRuntimeProvider()))
            let provider = EditModel(scenario: scenario)
            let models = ModelProviderCentral()
            await models.register(name: "edit", provider: provider)
            let agent = makeIsolatedAgent(
                profile: .init(identity: "Test", autoPersist: false, registerBuiltInTools: false),
                toolCentral: central, providerCentral: models, modelPolicy: .init(primary: "edit/m")
            )
            let session = await agent.createSession()
            for await _ in session.executor.run("Make one temporary change") {
            }
            let confirmed = scenario == .verified
            XCTAssertEqual(provider.calls, confirmed ? 3 : 4, "\(scenario)")
            XCTAssertEqual(session.messages.last?.text.hasPrefix("已隐藏"), confirmed, "\(scenario)")
            XCTAssertEqual(session.turnRecords.count, 1)
            let writes = session.messages.flatMap(\.content).filter { part in
                guard case .toolResult(let result) = part else {
                    return false
                }
                return result.toolCallId == "write"
            }
            XCTAssertEqual(writes.count, 1)
        }
    }

    func testUIClassesRequireAnAvailableRuntimeTool() async throws {
        let provider = StubRuntimeProvider()
        let ui = RuntimeInspectTool.ui(provider: provider)
        let runtime = RuntimeInspectTool(provider: provider)
        let session = AISession(id: "classes")
        let args: [String: JSONValue] = ["op": .string("ui_hierarchy"), "includeClasses": .bool(true)]
        guard case .error = try await ui.execute(arguments: args, session: session) else {
            return XCTFail("Unexpected implementation details")
        }
        session.syncInstalledTools([ui, runtime])
        let details = try await ui.execute(arguments: args, session: session)
        XCTAssertEqual(details.stringValue, "implementation")
        let plain = try await ui.execute(arguments: ["op": .string("ui_hierarchy")], session: session)
        XCTAssertEqual(plain.stringValue, "product")
    }

    func testRuntimeToolsAreSplitIntoEverydayUIAndDebugObjects() {
        let provider = StubRuntimeProvider()
        let ui = RuntimeInspectTool.ui(provider: provider)
        let objects = RuntimeInspectTool(provider: provider)
        XCTAssertEqual(ui.name, "app_ui")
        XCTAssertNil(ui.deferredGroup)
        XCTAssertEqual(objects.name, "app_runtime_inspect")
        XCTAssertEqual(objects.deferredGroup, ToolGroups.debug)
        // 界面查询归 app_ui，内存与反射归 app_runtime_inspect。
        let shared: Set<String> = ["ui_hierarchy", "view_tree", "view_find", "view_info"]
        let uiOps = Set(RuntimeInspectTool.uiOperations)
        let debugOps = Set(RuntimeInspectTool.objectOperations)
        XCTAssertTrue(shared.isSubset(of: uiOps))
        XCTAssertTrue(uiOps.isDisjoint(with: debugOps))
    }
}

private struct StubRuntimeProvider: ViewPropertyReceiptProvider {
    static func receipt(path: String, key: String, value: String) -> [String: JSONValue] {
        [
            "path": .string(path), "key": .string(key), "previous": .string("false"),
            "verified": .bool(true), "readback": .string(value), "lifetime": .string("current_view"),
            "needsReview": .bool(false), "navigationChanged": .bool(false)
        ]
    }

    func writeViewProperty(path: String, key: String, value: String, context: HostInspectionContext) async -> Tool.Output {
        .json(.object(Self.receipt(path: path, key: key, value: value)))
    }

    func uiHierarchy(context: HostInspectionContext) async -> String {
        context.perspective == .implementation ? "implementation" : "product"
    }

    func viewInfo(path: String, context: HostInspectionContext) async -> String {
        context.perspective == .implementation ? "implementation" : "product"
    }

    func classList(matching filter: String?, context: HostInspectionContext) async -> [String] {
        []
    }

    func methodList(ofClass className: String, context: HostInspectionContext) async -> [String] {
        []
    }

    func propertyList(ofClass className: String, context: HostInspectionContext) async -> [String] {
        []
    }

    func propertyValue(keyPath: String, ofClass className: String?, context: HostInspectionContext) async -> String? {
        nil
    }

    func invoke(className: String, selector: String, argumentsJSON: String, context: HostInspectionContext) async -> String {
        ""
    }
}

private enum EditScenario: CaseIterable {
    case verified, missingFlag, failedRead, partial, earlierWrite, mixedFinal
}

private final class EditModel: ModelProvider, @unchecked Sendable {
    let name = "edit"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "m")]
    let requestTimeout: TimeInterval = 5
    let scenario: EditScenario
    @Locked private(set) var calls = 0

    init(scenario: EditScenario) {
        self.scenario = scenario
    }

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let step = $calls.mutate { count in
            count += 1
            return count
        }
        return AsyncThrowingStream { continuation in
            let read: [String: JSONValue] = ["op": .string("view_info"), "path": .string("W0:0")]
            var edit: [String: JSONValue] = [
                "op": .string("set_view_property"), "path": .string("W0:0"),
                "key": .string("hidden"), "value": .string("true")
            ]
            switch step {
            case 1:
                continuation.yield(.toolCall(.init(id: "load", name: "load_tools", arguments: ["group": .string("debug")])))
                continuation.yield(.toolCall(.init(id: "view", name: "app_ui", arguments: read)))
            case 2:
                if scenario == .partial {
                    continuation.yield(.textDelta("Checking"))
                }
                if scenario == .earlierWrite {
                    continuation.yield(.toolCall(.init(id: "first", name: "app_runtime_inspect", arguments: edit)))
                } else {
                    var detail = read
                    if scenario == .failedRead {
                        detail.removeValue(forKey: "path")
                    }
                    continuation.yield(.toolCall(.init(id: "detail", name: "app_ui", arguments: detail)))
                }
            case 3:
                if scenario != .missingFlag {
                    edit[Tool.completionKey] = .bool(true)
                }
                continuation.yield(.toolCall(.init(id: "write", name: "app_runtime_inspect", arguments: edit)))
                if scenario == .mixedFinal {
                    continuation.yield(.toolCall(.init(id: "check", name: "app_ui", arguments: read)))
                }
            default:
                continuation.yield(.textDelta("Summary"))
                continuation.yield(.done(stopReason: .endTurn))
                continuation.finish()
                return
            }
            continuation.yield(.done(stopReason: .toolUse))
            continuation.finish()
        }
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: @autoclosure () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {
    }
}
