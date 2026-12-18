import XCTest
@testable import AppAgent

final class HotfixScopeTests: XCTestCase {
    func testSetEnabledNeverInfersTheRequestedState() async throws {
        let provider = RecordingHotfixScopeProvider()
        let tool = HotfixTool(provider: provider)
        let session = AISession(id: "invalid-state")
        for state: JSONValue? in [nil, .string("false"), .null] {
            var args: [String: JSONValue] = ["op": .string("set_enabled"), "name": .string("patch")]
            args["enabled"] = state
            guard case .error = try await tool.execute(arguments: args, session: session) else {
                return XCTFail("Missing or invalid state must not enable a patch")
            }
        }
        let calls = await provider.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testHostCanDeferHotfixWithoutInvokingProvider() async throws {
        let provider = RecordingHotfixScopeProvider()
        XCTAssertNil(HotfixTool(provider: provider).deferredGroup)
        let central = ToolCentral()
        await central.register(LoadToolsTool())
        await central.register(HotfixTool(provider: provider, deferredGroup: "maintenance"))
        await central.registerDeferredGroup("maintenance", summary: "Manage patches")
        let agent = makeIsolatedAgent(
            profile: .init(identity: "Test", autoPersist: false, registerBuiltInTools: false),
            toolCentral: central
        )
        let session = await agent.createSession(title: "deferred")
        let initial = await session.executor.availableTools(session: session)
        XCTAssertEqual(initial.map(\.name), ["load_tools"])
        _ = try await LoadToolsTool().execute(arguments: ["group": .string("maintenance")], session: session)
        let loaded = await session.executor.availableTools(session: session)
        XCTAssertTrue(loaded.map(\.name).contains("app_hotfix"))
        let other = await agent.createSession(title: "independent")
        let fresh = await other.executor.availableTools(session: other)
        XCTAssertEqual(fresh.map(\.name), ["load_tools"])
        let calls = await provider.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testEveryHotfixOperationReceivesHostContextByDefault() async throws {
        let provider = RecordingHotfixScopeProvider()
        let tool = HotfixTool(provider: provider)
        let session = AISession(id: "hotfix-scope")
        session.inspectionSceneIdentifier = "scene"
        for op in ["list", "apply", "set_enabled", "remove"] {
            let output = try await tool.execute(arguments: [
                "op": .string(op), "name": .string("patch"), "javascript": .string("1"), "enabled": .bool(true)
            ], session: session)
            if op == "apply" {
                guard case .json(let result) = output else {
                    return XCTFail(output.stringValue)
                }
                XCTAssertEqual(result["applyMode"], .string("restart"))
                XCTAssertNil(result["saved"])
                XCTAssertNil(result["lifetime"])
            }
        }
        let calls = await provider.calls
        XCTAssertEqual(calls, Array(repeating: HostInspectionContext(sceneIdentifier: "scene"), count: 4))
    }

    func testExplicitScopeIsDeniedBeforeProviderIncludingToggle() async throws {
        let provider = RecordingHotfixScopeProvider()
        let tool = HotfixTool(provider: provider)
        let session = AISession(id: "hotfix-denied")
        session.decisionResponders = DecisionResponderCentral()
        for op in ["list", "apply", "set_enabled", "remove"] {
            let output = try await tool.execute(arguments: [
                "op": .string(op), "scope": .string("all"),
                "name": .string("patch"), "javascript": .string("1")
            ], session: session)
            guard case .error = output else { return XCTFail("must deny \(op)") }
        }
        let calls = await provider.calls
        XCTAssertTrue(calls.isEmpty)
    }

    /// 进程内补丁装上后给出宿主的保存方式；关闭补丁和能自行重放的 provider 不带。
    func testRuntimePatchReceiptCarriesHostPersistenceHint() async throws {
        let hint = "Save with host_store to keep it after restart."
        let tool = HotfixTool(provider: RecordingHotfixScopeProvider(isRuntimeOnly: true), persistenceHint: hint)
        XCTAssertTrue(tool.description.contains(hint))
        let session = AISession(id: "hotfix-persistence")
        session.inspectionSceneIdentifier = "scene"
        let cases: [(arguments: [String: JSONValue], expected: String?)] = [
            (["op": .string("apply"), "name": .string("patch"), "javascript": .string("1")], hint),
            (["op": .string("set_enabled"), "name": .string("patch"), "enabled": .bool(true)], hint),
            (["op": .string("set_enabled"), "name": .string("patch"), "enabled": .bool(false)], nil)
        ]
        for item in cases {
            let output = try await tool.execute(arguments: item.arguments, session: session)
            guard case .json(let receipt) = output else {
                return XCTFail(output.stringValue)
            }
            XCTAssertEqual(receipt["saved"], .bool(false))
            XCTAssertEqual(receipt["persistence"], item.expected.map(JSONValue.string))
        }
        let replaying = HotfixTool(provider: RecordingHotfixScopeProvider(), persistenceHint: hint)
        let applied = try await replaying.execute(arguments: cases[0].arguments, session: session)
        guard case .json(let receipt) = applied else {
            return XCTFail(applied.stringValue)
        }
        XCTAssertNil(receipt["persistence"])
    }
}

private actor RecordingHotfixScopeProvider: HotfixProvider {
    nonisolated let isRuntimeOnly: Bool
    var calls: [HostInspectionContext] = []

    init(isRuntimeOnly: Bool = false) {
        self.isRuntimeOnly = isRuntimeOnly
    }

    func apply(name: String, javascript: String, applyMode: String, summary: String,
               context: HostInspectionContext) async -> HotfixApplyResult {
        calls.append(context)
        return .init(success: true, applyMode: applyMode, message: "OK.", needsRestart: false)
    }
    func setEnabled(name: String, enabled: Bool, context: HostInspectionContext) async -> Bool {
        calls.append(context)
        return true
    }
    func list(context: HostInspectionContext) async -> [HotfixPatchInfo] {
        calls.append(context)
        return []
    }
    func remove(name: String, context: HostInspectionContext) async -> Bool {
        calls.append(context)
        return true
    }
}
