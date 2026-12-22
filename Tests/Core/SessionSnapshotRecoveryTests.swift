import XCTest
@testable import AppAgent

final class SessionSnapshotRecoveryTests: XCTestCase {
    func testDamagedEntriesKeepReadableHistoryAndCannotOverwriteOriginal() async throws {
        let date = "2024-01-01T00:00:00Z"
        let messages = """
          {"id":"u","role":"user","messageType":"user","source":"user","displayPolicy":"normal",
           "createdAt":"\(date)","turnID":1,"content":[{"type":"text","text":"Question"}]},
          {"id":"a","role":"assistant","messageType":"assistant","source":"agent","displayPolicy":"normal",
           "createdAt":"\(date)","turnID":1,"content":[
            {
                "type":"text","text":"Readable answer"
            },{
                "type":"future_block","extra":"opaque"
            }]},
          {"id":"private","role":"assistant","createdAt":"\(date)","displayPolicy":"future_policy",
            "content":[{
                "type":"text","text":"Unknown visibility"
            }]}
        """
        let extra = """
          ,"turnRecords":[{"turnID":1,"startedAt":"\(date)","stage":"finished","outcome":{"answered":{}}},
          {"turnID":2,"startedAt":"\(date)","stage":"future_stage"}]
        """
        try await withHistoryFile(messages: messages, extra: extra) { owner, session, storage, originalFile in
            XCTAssertTrue(session.isHistoryReadOnly)
            XCTAssertEqual(session.messages.map(\.id), ["u", "a"])
            XCTAssertTrue(session.messages.last?.text.contains("Readable answer") == true)
            XCTAssertTrue(session.messages.last?.text.contains("部分历史内容无法读取") == true)
            XCTAssertEqual(session.turnRecord(turnID: 1)?.outcome, .answered)
            XCTAssertNil(session.turnRecord(turnID: 2))

            var terminals = 0
            for await event in session.sendMessage("Do not submit the partial history") {
                if case .error(let error) = event {
                    XCTAssertTrue(error is SessionLifecycleError)
                    terminals += 1
                }
            }
            XCTAssertEqual(terminals, 1)
            XCTAssertEqual(session.messages.map(\.id), ["u", "a"])
            try await owner.sessionManager.saveAll()
            try await Self.assertOriginalProtected(storage, session: session, at: originalFile)
        }
    }

    func testUnknownMessageTypeAndHostPayloadAreNotInferred() throws {
        let message = try JSONEncoder().encode(AIAgentMessage.user("hello"))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: message) as? [String: Any])
        fields["messageType"] = "unknown"
        let data = try JSONSerialization.data(withJSONObject: fields)
        XCTAssertThrowsError(try JSONDecoder().decode(AIAgentMessage.self, from: data))
        let payload = Data(#"{"kind":"unknown"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HostContextPayload.self, from: payload))
    }

    private static let savedPage = """
    ,"workspace":{"isShown":true,"title":"Saved page","h5":{
        "isShown":true,"files":{
            "index.html":"Keep page"
        },"state":{
        }
    },"slots":{
    }}
    """

    func testCompatibleSnapshotWithoutTogglePositionRemainsWritable() async throws {
        try await withHistoryFile(messages: "", extra: Self.savedPage) { owner, session, storage, _ in
            XCTAssertEqual(session.recoveryState, .complete)
            XCTAssertNil(session.workspace.togglePosition)
            let position = SessionWorkspace.TogglePosition(edge: .right, fraction: 0.3)
            try session.updateWorkspace {
                $0.togglePosition = position
            }
            try await owner.sessionManager.saveSession(session)
            let saved = try await storage.load(id: session.id)
            XCTAssertEqual(saved?.formatVersion, SessionSnapshot.currentFormatVersion)
            XCTAssertEqual(saved?.recoveryState, .complete)
            XCTAssertEqual(saved?.workspace?.togglePosition, position)
            XCTAssertEqual(saved?.workspace?.h5.files["index.html"], "Keep page")
        }
    }

    func testUnsupportedVersionsBlockOverwritingEvenFromFreshSnapshot() async throws {
        for version in [nil, 0, 1, SessionSnapshot.currentFormatVersion + 1] {
            try await withHistoryFile(messages: "", extra: Self.savedPage, version: version) { owner, session, storage, file in
                XCTAssertTrue(session.isHistoryReadOnly)
                let loaded = try await storage.load(id: session.id)
                let snapshot = try XCTUnwrap(loaded)
                XCTAssertEqual(snapshot.formatVersion, version)
                XCTAssertEqual(session.recoveryState, .chatOnly)
                XCTAssertFalse(session.workspace.hasContent)
                try await owner.sessionManager.saveAll()
                try await Self.assertOriginalProtected(storage, session: session, at: file)
            }
        }
    }

    func testMalformedVersionIsReadOnly() async throws {
        for field in [#","formatVersion":"1""#, #","formatVersion":-1"#] {
            try await withHistoryFile(messages: "", extra: field, version: nil) { _, session, storage, file in
                let loaded = try await storage.load(id: session.id)
                XCTAssertNil(try XCTUnwrap(loaded).formatVersion)
                XCTAssertTrue(session.isHistoryReadOnly)
                try await Self.assertOriginalProtected(storage, session: session, at: file)
            }
        }
    }

    func testDamagedSlotLeavesWorkspaceAndHealthySlotReadable() async throws {
        let workspace = """
        {"isShown":true,"title":"Keep page",
         "h5":{"isShown":true,"files":{
             "index.html":"<p>Keep H5</p>"
         },"state":{
             "tab":"details"
         }},
         "slots":{"bad":{"isShown":true,"content":null,"state":{
             }},
                  "missing_content":{"isShown":false,"state":{
                  }},
                  "nil_slot":null,"array_slot":[],
                  "good":{"isShown":true,"content":{
                      "label":"Keep slot"
                  },"state":{
                      "zoom":"2"
                  }}}}
        """
        try await withHistoryFile(messages: "", extra: ",\"workspace\":\(workspace)") { owner, session, storage, file in
            XCTAssertTrue(session.isHistoryReadOnly)
            XCTAssertEqual(session.recoveryState, .partialWorkspace)
            XCTAssertEqual(session.toSnapshot().recoveryState, .partialWorkspace)
            XCTAssertEqual(session.workspace.h5.files["index.html"], "<p>Keep H5</p>")
            XCTAssertEqual(session.workspace.h5.state["tab"], "details")
            XCTAssertEqual(session.workspace.shownSlot, "good")
            XCTAssertEqual(session.workspace.slots["good"]?.state["zoom"], "2")
            XCTAssertEqual(session.workspace.slots["good"]?.content["label"], "Keep slot")
            XCTAssertEqual(Set(session.workspace.slots.keys), ["good"])
            try session.updateWorkspace {
                $0.isShown = false
            }
            XCTAssertFalse(session.workspace.isShown)
            try await owner.sessionManager.saveAll()
            try await Self.assertOriginalProtected(storage, session: session, at: file)
        }
    }

    func testSavedTurnRoundTripsWorkspaceAndAction() throws {
        var turn = AIAgentTurnRecord(turnID: 1, startedAt: Date(timeIntervalSinceReferenceDate: 1))
        turn.workspaceReference = WorkspaceReference(workspaceID: UUID(), revision: 1)
        turn.chatAction = ChatAction(toolName: "open", arguments: [:], content: ChatActionContent(title: "Open again"))
        let decoder = JSONDecoder()
        let saved = try JSONEncoder().encode(turn)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertNotNil(object["workspaceReference"])
        let action = try XCTUnwrap(object["chatAction"] as? [String: Any])
        XCTAssertNotNil(action["content"])
        XCTAssertEqual(try decoder.decode(AIAgentTurnRecord.self, from: saved), turn)
    }

    func testDamagedSlotInSavedAnswerKeepsItsPageAndProtectsSnapshot() async throws {
        let runID = UUID()
        let extra = """
        ,"turnRecords":[{"turnID":1,"startedAt":"2024-01-01T00:00:00Z","stage":"finished",
          "outcome":{"answered":{}},"runID":"\(runID.uuidString)",
          "workspaceReference":{"workspaceID":"\(runID.uuidString)","revision":0}}],
          "workspaceStore":{"strings":[],"items":["\(runID.uuidString)",{
            "versions":[{"layout":[],"stateSchema":{},"slots":{
              "aa_h5":{"type":"aa_h5","files":{"index.html":"<p>Saved answer</p>"}},
              "broken":{"type":42}
            }}],
            "state":{"shared":{},"local":{},"references":{},"visibility":{},"title":"Saved answer","isShown":true},
            "data":{"entries":[]}
          }]}
        """
        try await withHistoryFile(messages: "", extra: extra) { _, session, storage, file in
            XCTAssertTrue(session.isHistoryReadOnly)
            XCTAssertTrue(session.selectWorkspaceVersion(turnID: 1, runID: runID))
            XCTAssertEqual(session.workspace.h5.files["index.html"], "<p>Saved answer</p>")
            XCTAssertTrue(session.workspace.slots.isEmpty)
            try await Self.assertOriginalProtected(storage, session: session, at: file)
        }
    }

    func testFutureArchiveRestoreMovesOriginalBytesAndRejectsWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let trash = root.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let original = Data("""
        {"id":"future","title":"Future chat","createdAt":"2024-01-01T00:00:00Z",
         "updatedAt":"2024-01-01T00:00:00Z","archivedAt":"2024-01-02T00:00:00Z",
         "ownerAgentID":"recovery-tests","messages":[],"futureField":{
             "keep":[1,2,3]
         },
         "formatVersion":\(SessionSnapshot.currentFormatVersion + 1)}
        """.utf8)
        let archivedFile = trash.appendingPathComponent("future.json")
        try original.write(to: archivedFile)
        let storage = FileSessionStorage(directory: root)
        let agent = makeIsolatedAgent(id: "recovery-tests", sessionStorage: storage)
        let session = try await agent.sessionManager.restoreArchivedSession("future")
        XCTAssertTrue(session.isHistoryReadOnly)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archivedFile.path))
        let activeFile = root.appendingPathComponent("future.json")
        XCTAssertEqual(try Data(contentsOf: activeFile), original)
        try await Self.assertOriginalProtected(storage, session: session, at: activeFile)
    }

    private func withHistoryFile(
        messages: String, extra: String, version: Int? = SessionSnapshot.currentFormatVersion,
        verify: (AIAgent, AISession, FileSessionStorage, URL) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let path = root.appendingPathComponent("history.json")
        let date = "2024-01-01T00:00:00Z"
        let versionField = version.map {
            ",\"formatVersion\":\($0)"
        } ?? ""
        let data = Data("""
        {"id":"history","title":"Saved chat","createdAt":"\(date)","updatedAt":"\(date)",
         "ownerAgentID":"recovery-tests","messages":[\(messages)]\(extra)\(versionField)}
        """.utf8)
        try data.write(to: path)
        let storage = FileSessionStorage(directory: root)
        let agent = AIAgent(id: "recovery-tests", profile: .init(autoPersist: false, registerBuiltInTools: false),
                            toolCentral: ToolCentral(), providerCentral: ModelProviderCentral(),
                            memoryStorage: InMemoryMemoryStorage(), sessionStorage: storage)
        try await agent.restoreAll()
        let session = try XCTUnwrap(agent.session(id: "history"))
        try await verify(agent, session, storage, path)
        if session.isHistoryReadOnly {
            XCTAssertEqual(try Data(contentsOf: path), data)
        }
    }

    private static func assertOriginalProtected(
        _ storage: FileSessionStorage, session: AISession, at path: URL
    ) async throws {
        let original = try Data(contentsOf: path)
        let replacement = SessionSnapshot(id: session.id, title: "Replacement", createdAt: Date(),
                                          updatedAt: Date(), messages: [])
        do {
            try await storage.save(session: replacement)
            XCTFail("An ordinary snapshot must not overwrite a read-only file")
        } catch SessionLifecycleError.historyReadOnly {
        }
        do {
            try await storage.archive(session: replacement)
            XCTFail("Archiving must not overwrite a read-only file")
        } catch SessionLifecycleError.historyReadOnly {
        }
        XCTAssertEqual(try Data(contentsOf: path), original)
    }
}
