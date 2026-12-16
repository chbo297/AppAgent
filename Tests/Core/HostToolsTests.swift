import XCTest
@testable import AppAgent

/// Unit tests for the session-naming logic, host-introspection storage tools,
/// and group-based tool policy added for the codex-style multi-session goal.
final class HostToolsTests: XCTestCase {

    // MARK: - Helpers

    private func makeSession() -> AISession {
        AISession(id: "host-tools-test", title: "New Chat")
    }

    private func json(_ output: Tool.Output) -> JSONValue? {
        if case .json(let v) = output { return v }
        return nil
    }

    private func errorText(_ output: Tool.Output) -> String? {
        if case .error(let s) = output { return s }
        return nil
    }

    // MARK: - Entry opening submission

    @MainActor
    private final class QueuedEntryProvider: AppEntryOpeningProvider {
        struct Request: Sendable, Equatable {
            let entryKey: String
            let parameters: [String: JSONValue]
        }

        enum Rejection: Error {
            case unknownEntry
        }

        private(set) var pendingRequests: [Request] = []
        private(set) var presentedEntryKey: String?

        func availableEntries() async -> [AppEntry] {
            [
                AppEntry(
                    key: "profile",
                    name: "Profile",
                    description: "Open the profile flow.",
                    parameterSchema: Tool.Schema(
                        properties: [
                            "user_id": .string(),
                            "options": .object()
                        ],
                        required: ["user_id"]
                    )
                ),
                AppEntry(key: "home", name: "Home", description: "Open home.")
            ]
        }

        func prepareEntry(
            entryKey: String,
            parameters: [String: JSONValue],
            session: AISession
        ) async throws -> AppEntryNavigation {
            guard entryKey == "profile" || entryKey == "home" else {
                throw Rejection.unknownEntry
            }
            return { self.pendingRequests.append(Request(entryKey: entryKey, parameters: parameters)) }
        }

        func finishPresentation() {
            guard !pendingRequests.isEmpty else {
                return
            }
            presentedEntryKey = pendingRequests.removeFirst().entryKey
        }
    }

    private func makeEntryTool(provider: QueuedEntryProvider) -> AppOpenEntryTool {
        AppOpenEntryTool(provider: provider, captureBinding: { session in
            SessionUIOperationBinding(session: session) { .ready }
        })
    }

    @MainActor
    func testEntryRequestIsSubmittedBeforePresentation() async throws {
        let provider = QueuedEntryProvider()
        let tool = makeEntryTool(provider: provider)
        let parameters: [String: JSONValue] = [
            "user_id": .string("123"),
            "options": .object(["values": .array([.number(7), .bool(false), .null])])
        ]
        let output = try await tool.execute(arguments: [
            "entryKey": .string("profile"),
            "parameters": .object(parameters)
        ], session: makeSession())

        let result = try XCTUnwrap(json(output))
        XCTAssertEqual(result["success"]?.boolValue, true)
        XCTAssertEqual(result["submitted"]?.boolValue, true)
        XCTAssertEqual(result["completion"]?.stringValue, "unconfirmed")
        XCTAssertEqual(result["entry_key"]?.stringValue, "profile")
        XCTAssertEqual(
            result["message"]?.stringValue,
            "Product entry request submitted for 'profile'; presentation and flow completion are unconfirmed."
        )

        let pending = provider.pendingRequests
        let presentedBeforeCompletion = provider.presentedEntryKey
        XCTAssertEqual(pending, [.init(entryKey: "profile", parameters: parameters)])
        XCTAssertNil(presentedBeforeCompletion)

        provider.finishPresentation()
        let presentedAfterCompletion = provider.presentedEntryKey
        XCTAssertEqual(presentedAfterCompletion, "profile")
    }

    @MainActor
    func testEntryRejectionDoesNotReportSubmission() async throws {
        let provider = QueuedEntryProvider()
        let tool = makeEntryTool(provider: provider)
        do {
            _ = try await tool.execute(arguments: ["entryKey": .string("unknown")], session: makeSession())
            XCTFail("A rejected request must propagate the provider error")
        } catch QueuedEntryProvider.Rejection.unknownEntry {
            // A real rejection before submission remains an error.
        }

        let pending = provider.pendingRequests
        let presented = provider.presentedEntryKey
        XCTAssertTrue(pending.isEmpty)
        XCTAssertNil(presented)
    }

    @MainActor
    func testEntryListingDoesNotSubmitRequest() async throws {
        let provider = QueuedEntryProvider()
        let tool = AppOpenEntryTool(provider: provider)
        XCTAssertTrue(tool.parameters.required.isEmpty)
        let output = try await tool.execute(arguments: [:], session: makeSession())
        let result = try XCTUnwrap(json(output))
        XCTAssertEqual(result["count"]?.numberValue, 2)
        let entries = try XCTUnwrap(result["available_entries"]?.arrayValue)
        XCTAssertEqual(entries.first?["key"], .string("profile"))
        XCTAssertEqual(entries.first?["parameters"], .array([.string("options"), .string("user_id")]))
        XCTAssertEqual(entries.first?["required"], .array([.string("user_id")]))
        XCTAssertEqual(entries.last?["key"], .string("home"))
        XCTAssertNil(entries.last?["parameters"])
        XCTAssertNil(entries.last?["required"])
        XCTAssertNil(result["submitted"])
        let pending = provider.pendingRequests
        XCTAssertTrue(pending.isEmpty)
    }

    @MainActor
    func testEntryOpensWithParametersOmitted() async throws {
        let provider = QueuedEntryProvider()
        let tool = makeEntryTool(provider: provider)
        _ = try await tool.execute(arguments: ["entryKey": .string("home")], session: makeSession())
        let pending = provider.pendingRequests
        XCTAssertEqual(pending, [.init(entryKey: "home", parameters: [:])])
    }

    // MARK: - Session naming

    func testDeriveTitleTrimsAndTruncates() {
        XCTAssertEqual(AISession.deriveTitle(from: "  Hello world  "), "Hello world")
        XCTAssertNil(AISession.deriveTitle(from: "   \n  "))
        let long = String(repeating: "字", count: 40)
        let derived = AISession.deriveTitle(from: long, maxLength: 24)
        XCTAssertEqual(derived?.count, 25) // 24 chars + ellipsis
        XCTAssertEqual(derived?.hasSuffix("…"), true)
    }

    func testIsDefaultTitle() {
        XCTAssertTrue(AISession.isDefaultTitle("New Chat"))
        XCTAssertTrue(AISession.isDefaultTitle("对话"))
        XCTAssertTrue(AISession.isDefaultTitle("  "))
        XCTAssertFalse(AISession.isDefaultTitle("我的行程规划"))
    }

    func testFirstUserMessageAutoTitles() {
        let session = makeSession()
        session.addUserMessage("帮我规划北京到上海的行程")
        XCTAssertEqual(session.title, "帮我规划北京到上海的行程")
        // A second user message must not overwrite the derived title.
        session.addUserMessage("再加一个杭州")
        XCTAssertEqual(session.title, "帮我规划北京到上海的行程")
    }

    func testAutoTitleSkippedWhenTitleAlreadyCustom() {
        let session = AISession(id: "custom", title: "我的会话")
        session.addUserMessage("hello")
        XCTAssertEqual(session.title, "我的会话")
    }

    func testRenameIgnoresEmptyAndTrims() {
        let session = makeSession()
        session.rename("   ")
        XCTAssertEqual(session.title, "New Chat")
        session.rename("  行程助手  ")
        XCTAssertEqual(session.title, "行程助手")
    }

    // MARK: - AppUserDefaultsTool

    func testUserDefaultsReadWriteRemoveList() async throws {
        let suite = "host-tools-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tool = AppUserDefaultsTool(defaults: defaults)
        let session = makeSession()

        // write string
        _ = try await tool.execute(arguments: ["op": .string("write"), "key": .string("aa.name"), "value": .string("Ducc")], session: session)
        // write JSON number
        _ = try await tool.execute(arguments: ["op": .string("write"), "key": .string("aa.count"), "value": .string("42")], session: session)
        // write JSON bool
        _ = try await tool.execute(arguments: ["op": .string("write"), "key": .string("aa.flag"), "value": .string("true")], session: session)

        let readName = try await tool.execute(arguments: ["op": .string("read"), "key": .string("aa.name")], session: session)
        XCTAssertEqual(json(readName)?["value"]?.stringValue, "Ducc")
        XCTAssertEqual(json(readName)?["exists"]?.boolValue, true)

        let readCount = try await tool.execute(arguments: ["op": .string("read"), "key": .string("aa.count")], session: session)
        XCTAssertEqual(json(readCount)?["value"]?.numberValue, 42)

        let readFlag = try await tool.execute(arguments: ["op": .string("read"), "key": .string("aa.flag")], session: session)
        XCTAssertEqual(json(readFlag)?["value"]?.boolValue, true)

        let list = try await tool.execute(arguments: ["op": .string("list"), "prefix": .string("aa.")], session: session)
        let keys = json(list)?["keys"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        XCTAssertEqual(Set(keys), ["aa.count", "aa.flag", "aa.name"])

        _ = try await tool.execute(arguments: ["op": .string("remove"), "key": .string("aa.name")], session: session)
        let readAfterRemove = try await tool.execute(arguments: ["op": .string("read"), "key": .string("aa.name")], session: session)
        XCTAssertEqual(json(readAfterRemove)?["exists"]?.boolValue, false)
    }

    func testUserDefaultsRequiresKey() async throws {
        let tool = AppUserDefaultsTool(defaults: UserDefaults(suiteName: "x-\(UUID().uuidString)")!)
        let out = try await tool.execute(arguments: ["op": .string("read")], session: makeSession())
        XCTAssertNotNil(errorText(out))
    }

    // MARK: - Unified file tool

    func testSandboxFileLifecycle() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("aa-sandbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let tool = FileTool(registry: FileResourceRegistry(hostResources: [
            .host(
                name: "sandbox",
                summary: "Test host sandbox",
                rootURL: root,
                hostSandboxRootURL: root,
                operations: Set(FileResourceOperation.allCases)
            )
        ]))
        let session = makeSession()

        let write = try await tool.execute(arguments: [
            "op": .string("write"),
            "uri": .string("host://sandbox/notes/todo.txt"),
            "content": .string("buy milk")
        ], session: session)
        XCTAssertEqual(json(write)?["success"]?.boolValue, true)

        let read = try await tool.execute(
            arguments: [
                "op": .string("read"),
                "uri": .string("host://sandbox/notes/todo.txt")
            ],
            session: session
        )
        XCTAssertEqual(json(read)?["content"]?.stringValue, "1|buy milk")

        let list = try await tool.execute(
            arguments: [
                "op": .string("list"),
                "uri": .string("host://sandbox/notes")
            ],
            session: session
        )
        let names = json(list)?["entries"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        XCTAssertEqual(names, ["todo.txt"])

        let del = try await tool.execute(
            arguments: [
                "op": .string("delete"),
                "uri": .string("host://sandbox/notes/todo.txt")
            ],
            session: session
        )
        XCTAssertEqual(json(del)?["success"]?.boolValue, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes/todo.txt").path))
    }

    func testFileListRespectsPagingAndSingleFileSearchReadsContent() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: root)
        }
        for name in ["202601", "202602", "202603"] {
            try "first\nneedle".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let tool = FileTool(registry: FileResourceRegistry(agentWorkspaceURL: root))
        let session = makeSession()
        var args: [String: JSONValue] = ["op": .string("list"), "uri": .string("agent://workspace"),
                                         "order": .string("name_desc"), "limit": .number(1)]
        let first = try await tool.execute(arguments: args, session: session)
        XCTAssertEqual(json(first)?["entries"]?.arrayValue?.first?["name"]?.stringValue, "202603")
        XCTAssertEqual(json(first)?["next_offset"]?.numberValue, 2)
        args["offset"] = .number(3)
        let last = try await tool.execute(arguments: args, session: session)
        XCTAssertEqual(json(last)?["entries"]?.arrayValue?.first?["name"]?.stringValue, "202601")
        XCTAssertNil(json(last)?["next_offset"])
        let result = try await tool.execute(arguments: [
            "op": .string("search"), "uri": .string("agent://workspace/202602"), "pattern": .string("needle")
        ], session: session)
        XCTAssertEqual(json(result)?["count"]?.numberValue, 1)
        XCTAssertEqual(json(result)?["matches"]?.arrayValue?.first?["line"]?.numberValue, 2)
    }

    func testSandboxRejectsEscapeAndAbsolute() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("aa-sandbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = FileTool(registry: FileResourceRegistry(hostResources: [
            .host(
                name: "sandbox",
                summary: "Test host sandbox",
                rootURL: root,
                hostSandboxRootURL: root,
                operations: Set(FileResourceOperation.allCases)
            )
        ]))
        let session = makeSession()

        let escape = try await tool.execute(
            arguments: [
                "op": .string("read"),
                "uri": .string("host://sandbox/../../etc/passwd")
            ],
            session: session
        )
        XCTAssertNotNil(errorText(escape))

        let absolute = try await tool.execute(
            arguments: [
                "op": .string("read"),
                "uri": .string("host://sandbox//etc/passwd")
            ],
            session: session
        )
        XCTAssertNotNil(errorText(absolute))
    }

    // MARK: - Group-based ToolPolicy

    func testGroupPolicyFiltersByGroup() async {
        let central = ToolCentral()
        await central.register(AppUserDefaultsTool())      // host-storage
        await central.register(FileTool())                 // file
        await central.register(TodoTool())                 // core

        // allowedGroups keeps only host-storage
        let allowStorage = ToolCentral.ToolPolicy(
            allowedGroups: [ToolGroups.hostStorage, ToolGroups.file]
        )
        let onlyStorage = await central.resolveTools(policies: [allowStorage])
        XCTAssertEqual(Set(onlyStorage.keys), ["app_user_defaults", "file"])

        // excludedGroups drops host-storage
        let excludeStorage = ToolCentral.ToolPolicy(excludedGroups: [ToolGroups.hostStorage])
        let noStorage = await central.resolveTools(policies: [excludeStorage])
        XCTAssertEqual(Set(noStorage.keys), ["file", "todo"])
    }

    func testGroupPolicyApplyIgnoresGroupsWithoutResolver() {
        let policy = ToolCentral.ToolPolicy(allowedGroups: ["host-storage"])
        // Name-only apply cannot see groups, so it leaves names untouched.
        let survivors = ToolCentral.ToolPolicy.apply([policy], to: ["a", "b"])
        XCTAssertEqual(survivors, ["a", "b"])
    }

    func testAgentGroupConvenienceMutatesPolicy() {
        let agent = makeIsolatedAgent(profile: .init(identity: "t", registerBuiltInTools: false))
        agent.restrictToolGroups([ToolGroups.hostStorage, ToolGroups.session])
        XCTAssertEqual(agent.toolPolicy?.allowedGroups, [ToolGroups.hostStorage, ToolGroups.session])

        agent.disableToolGroups([ToolGroups.hostRuntime])
        XCTAssertEqual(agent.toolPolicy?.excludedGroups, [ToolGroups.hostRuntime])

        agent.enableToolGroups([ToolGroups.hostRuntime])
        XCTAssertNil(agent.toolPolicy?.excludedGroups)
    }

    // MARK: - device_info

    func testDeviceInfoAllSectionsPresent() async throws {
        let tool = DeviceInfoTool()
        let output = try await tool.execute(arguments: [:], session: makeSession())
        guard let object = json(output)?.objectValue else {
            return XCTFail("expected json object, got \(output)")
        }
        XCTAssertEqual(
            Set(object.keys),
            ["device", "os", "app", "storage", "memory", "locale", "power"]
        )
    }

    func testDeviceInfoSingleSectionOnly() async throws {
        let tool = DeviceInfoTool()
        let output = try await tool.execute(arguments: ["section": .string("storage")], session: makeSession())
        guard let object = json(output)?.objectValue else {
            return XCTFail("expected json object, got \(output)")
        }
        XCTAssertEqual(Set(object.keys), ["storage"])
        let storage = object["storage"]?.objectValue
        // Free/total must be real numbers, and free can never exceed total.
        let free = storage?["free_bytes"]?.numberValue ?? -1
        let total = storage?["total_bytes"]?.numberValue ?? -1
        XCTAssertGreaterThan(free, 0)
        XCTAssertGreaterThanOrEqual(total, free)
        XCTAssertNotNil(storage?["free_readable"]?.stringValue)
    }

    func testDeviceInfoRejectsUnknownSection() async throws {
        let tool = DeviceInfoTool()
        let output = try await tool.execute(arguments: ["section": .string("cpu")], session: makeSession())
        XCTAssertTrue(errorText(output)?.contains("Unknown section") ?? false, "\(output)")
    }

    func testDeviceInfoReadsMachineAndFootprint() {
        // sysctl + mach lookups are the two non-Foundation reads; make sure they work here.
        XCTAssertNotNil(DeviceInfoTool.sysctlString("hw.machine") ?? DeviceInfoTool.sysctlString("hw.model"))
        XCTAssertNil(DeviceInfoTool.sysctlString("no.such.sysctl.key"))
        let footprint = DeviceInfoTool.appFootprintBytes()
        XCTAssertNotNil(footprint)
        XCTAssertGreaterThan(footprint ?? 0, 0)
    }

    func testDeviceInfoIsRegisteredAsSafeHostRuntimeTool() async {
        let tool = DeviceInfoTool()
        XCTAssertEqual(tool.name, "device_info")
        XCTAssertEqual(tool.group, ToolGroups.hostRuntime)
        XCTAssertEqual(tool.safetyLevel, .safe)

        let central = ToolCentral()
        await central.register(tool)
        let resolved = await central.resolveTools(
            policies: [ToolCentral.ToolPolicy(allowedGroups: [ToolGroups.hostRuntime])]
        )
        XCTAssertEqual(Set(resolved.keys), ["device_info"])
    }
}
