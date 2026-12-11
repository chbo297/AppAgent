import XCTest
@testable import AppAgent

final class FileExportTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let session = AISession(id: UUID().uuidString)

    override func tearDownWithError() throws {
        try ChatFile.removeFiles(for: session.id)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func run(_ uris: [String], name: String? = nil, in owner: AISession? = nil) async throws -> Tool.Output {
        let tool = FileTool(registry: FileResourceRegistry(agentWorkspaceURL: directory))
        var arguments: [String: JSONValue] = ["op": .string("export"), "uris": .array(uris.map(JSONValue.string))]
        arguments["name"] = name.map(JSONValue.string)
        return try await tool.execute(arguments: arguments, session: owner ?? session)
    }

    func testExportRoundTripsListedURIAndRejectsAmbiguousSelections() async throws {
        let name = "selected #1?%2F.json"
        let bytes = Data(name.utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: directory.appendingPathComponent(name))
        let tool = FileTool(registry: FileResourceRegistry(agentWorkspaceURL: directory))
        let page = try await tool.execute(arguments: ["op": .string("list"), "uri": .string("agent://workspace")], session: session)
        guard case .json(let payload) = page else {
            return XCTFail(page.stringValue)
        }
        let uri = try XCTUnwrap(payload["entries"]?.arrayValue?.first?["uri"]?.stringValue)
        for (single, items) in [(JSONValue.string(uri), [JSONValue.string(uri)]), (.string(""), [.string(uri)]), (.null, [.string(uri)])] {
            let output = try await tool.execute(arguments: [
                "op": .string("export"), "uri": single, "uris": .array(items), "archive": .null, "name": .string("")
            ], session: session)
            let file = try XCTUnwrap(output.chatFile, output.stringValue)
            XCTAssertEqual(file.name, name)
            XCTAssertEqual(try Data(contentsOf: file.localURL()), bytes)
        }
        for invalid in [JSONValue.array([.string("agent://workspace/other")]), .string("wrong type"), .array([.null])] {
            let output = try await tool.execute(arguments: [
                "op": .string("export"), "uri": .string(uri), "uris": invalid
            ], session: session)
            guard case .error = output else {
                return XCTFail("Invalid selection produced an attachment")
            }
        }
    }

    func testOriginalBytesSurviveSourceRemovalRestoreAndMerge() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = directory.appendingPathComponent("sample.bin")
        let bytes = Data([0, 255, 13, 10])
        try bytes.write(to: original)
        let repository = directory.appendingPathComponent("history")
        let storage = FileSessionStorage(directory: repository)
        let agent = AIAgent(id: "export", profile: .init(autoPersist: false, registerBuiltInTools: false),
                            toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
                            memoryStorage: InMemoryMemoryStorage(), sessionStorage: storage)
        let owner = await agent.createSession(title: "Export")
        let second = await agent.createSession(title: "Other")
        let output = try await run(["agent://workspace/sample.bin"], in: owner)
        let file = try XCTUnwrap(output.chatFile, output.stringValue)
        try fm.removeItem(at: original)
        let result = AIAgentMessage.ToolCallResult(toolCallId: "call", content: output.stringValue, file: file)
        owner.updateMessages([AIAgentMessage(role: .user, content: [.toolResult(result)], turnID: 1)])
        try await agent.sessionManager.archiveSession(owner.id)
        let restored = try await agent.sessionManager.restoreArchivedSession(owner.id)
        XCTAssertEqual(try Data(contentsOf: file.localURL()), bytes)
        let merged = try await agent.sessionManager.mergeSessions([restored.id, second.id])
        defer {
            try? ChatFile.removeFiles(for: merged.id)
        }
        guard case .toolResult(let copy) = merged.messages.first?.content.first else {
            return XCTFail("Missing merged file")
        }
        try await agent.sessionManager.archiveSession(restored.id)
        try await agent.sessionManager.purgeArchivedSession(restored.id)
        XCTAssertThrowsError(try file.localURL())
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(copy.file).localURL()), bytes)
        XCTAssertTrue(output.images.isEmpty)
        XCTAssertFalse(output.stringValue.contains(bytes.base64EncodedString()))
    }

    #if os(iOS)
    func testDefaultSandboxExportsTemporaryFileWithoutHostRegistration() async throws {
        guard let root = FileResourceRegistry.appDataContainer else {
            throw XCTSkip("This test requires an app data container.")
        }
        let relative = "tmp/" + UUID().uuidString + ".text"
        let url = root.appendingPathComponent(relative)
        try Data("in app container".utf8).write(to: url)
        defer {
            try? FileManager.default.removeItem(at: url)
        }
        let result = try await FileTool().execute(
            arguments: ["op": .string("export"), "uri": .string("host://sandbox/" + relative)], session: session
        )
        let file = try XCTUnwrap(result.chatFile, result.stringValue)
        XCTAssertEqual(try Data(contentsOf: file.localURL()), try Data(contentsOf: url))
    }
    #endif

    #if os(macOS)
    func testExportArchiveContainsOnlySelectedFiles() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tool = FileTool(registry: FileResourceRegistry(agentWorkspaceURL: directory))
        let names = ["22.json", "25.json", "26.json", "27.json", "28.json", "29.json"]
        for name in names {
            try Data(name.utf8).write(to: directory.appendingPathComponent(name))
        }
        let selected = "agent://workspace/27.json"
        let single = try await tool.execute(arguments: [
            "op": .string("export"), "uri": .string(selected)
        ], session: session)
        let original = try XCTUnwrap(single.chatFile)
        XCTAssertEqual(original.name, "27.json")
        XCTAssertEqual(try Data(contentsOf: original.localURL()), Data("27.json".utf8))

        let zipped = try await tool.execute(arguments: [
            "op": .string("export"), "uri": .string(selected), "uris": .array([]),
            "name": .string(""), "archive": .bool(true)
        ], session: session)
        XCTAssertEqual(try zippedFileNames(in: zipped), ["27.json"])

        let batch = try await tool.execute(arguments: [
            "op": .string("export"), "uri": .string(""), "name": .string(""), "archive": .bool(false),
            "uris": .array([.string(selected), .string("agent://workspace/29.json")])
        ], session: session)
        XCTAssertEqual(try zippedFileNames(in: batch), ["27.json", "29.json"])
    }

    private func zippedFileNames(in output: Tool.Output) throws -> [String] {
        let file = try XCTUnwrap(output.chatFile, output.stringValue)
        let listing = Pipe()
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-Z1", try file.localURL().path]
        unzip.standardOutput = listing
        try unzip.run()
        let data = listing.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        let entries = String(decoding: data, as: UTF8.self).split(separator: "\n")
        return entries.compactMap { entry in
            entry.hasSuffix("/") ? nil : (String(entry) as NSString).lastPathComponent
        }.sorted()
    }
    #endif

    func testZipKeepsNestedFilesAndFailsOnEscapingLink() async throws {
        let fm = FileManager.default
        let sub = directory.appendingPathComponent("folder/sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let bytes = Data([3, 0, 1, 2, 255])
        try bytes.write(to: sub.appendingPathComponent("same.bin"))
        try Data([9]).write(to: directory.appendingPathComponent("same.bin"))
        let uris = ["agent://workspace/folder", "agent://workspace/same.bin"]
        let result = try await run(uris, name: "selected")
        let file = try XCTUnwrap(result.chatFile, result.stringValue)
        XCTAssertEqual(file.name, "selected.zip")
        let url = try file.localURL()
        XCTAssertEqual(try Data(contentsOf: url).prefix(4), Data([80, 75, 3, 4]))
        #if os(macOS)
        let unpacked = directory.appendingPathComponent("unpacked")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", url.path, "-d", unpacked.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        let entries = try fm.subpathsOfDirectory(atPath: unpacked.path)
        let path = try XCTUnwrap(entries.first {
            $0.hasSuffix("agent/workspace/folder/sub/same.bin")
        })
        XCTAssertEqual(try Data(contentsOf: unpacked.appendingPathComponent(path)), bytes)
        #endif
        try fm.createSymbolicLink(at: sub.appendingPathComponent("escape"), withDestinationURL: directory.deletingLastPathComponent())
        let rejected = try await run(uris)
        guard case .error = rejected else {
            return XCTFail("Export followed an escaping link")
        }
    }
}
