import XCTest
@testable import AppAgent

final class UnifiedCapabilityTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("unified-capability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    private func json(_ output: Tool.Output) -> JSONValue? {
        if case .json(let value) = output {
            return value
        }
        return nil
    }

    func testFileSearchHonorsCancellationAndNestedGlobs() async throws {
        let root = try temporaryDirectory()
        let tool = FileTool(registry: FileResourceRegistry(agentWorkspaceURL: root))
        let session = AISession(id: UUID().uuidString)
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["keep.swift", "other.txt"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        let args: [String: JSONValue] = [
            "op": .string("search"), "uri": .string("agent://workspace"),
            "pattern": .string("*.swift"), "target": .string("files")
        ]
        let result = try await tool.execute(arguments: args, session: session)
        XCTAssertEqual(json(result)?["matches"]?.arrayValue?.first?.stringValue, "agent://workspace/nested/keep.swift")
        XCTAssertEqual(json(result)?["count"]?.numberValue, 1)
        let cancelled = Task {
            withUnsafeCurrentTask {
                $0?.cancel()
            }
            return try await tool.execute(arguments: args, session: session)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled search must stop")
        } catch is CancellationError {
            return
        }
    }

    func testFileToolUsesLogicalUrisForWorkspaceLifecycle() async throws {
        let root = try temporaryDirectory()
        let registry = FileResourceRegistry(agentWorkspaceURL: root)
        let tool = FileTool(registry: registry)
        let session = AISession(id: UUID().uuidString)

        let catalog = try await tool.execute(arguments: ["op": .string("catalog")], session: session)
        var expectedResources: Set<String> = ["agent://workspace", "agent://sessions", "agent://memory", "agent://skills"]
        #if os(iOS)
        if FileResourceRegistry.appDataContainer != nil {
            expectedResources.insert("host://sandbox")
        }
        #endif
        let reportedURIs = json(catalog)?["resources"]?.arrayValue?.compactMap { entry in
            entry["uri"]?.stringValue
        }
        XCTAssertEqual(Set(try XCTUnwrap(reportedURIs)), expectedResources)
        XCTAssertEqual(json(catalog)?["count"]?.numberValue, Double(expectedResources.count))
        let resources = json(catalog)?["resources"]?.arrayValue ?? []
        XCTAssertTrue(
            resources.contains {
                resource in
                resource["uri"]?.stringValue == "agent://workspace"
            }
        )

        let write = try await tool.execute(arguments: [
            "op": .string("write"),
            "uri": .string("agent://workspace/notes/todo.txt"),
            "content": .string("buy milk\ncall home")
        ], session: session)
        XCTAssertEqual(json(write)?["success"]?.boolValue, true)

        let read = try await tool.execute(arguments: [
            "op": .string("read"),
            "uri": .string("agent://workspace/notes/todo.txt"),
            "offset": .number(2),
            "limit": .number(1)
        ], session: session)
        XCTAssertEqual(json(read)?["content"]?.stringValue, "2|call home")

        let search = try await tool.execute(arguments: [
            "op": .string("search"),
            "uri": .string("agent://workspace"),
            "pattern": .string("milk")
        ], session: session)
        XCTAssertEqual(json(search)?["count"]?.numberValue, 1)

        let physical = try await tool.execute(arguments: [
            "op": .string("reveal_path"),
            "uri": .string("agent://workspace/notes/todo.txt")
        ], session: session)
        XCTAssertEqual(json(physical)?["path"]?.stringValue, root.appendingPathComponent("notes/todo.txt").path)
    }

    func testFileToolRejectsTraversalAndProtectedResourceMutation() async throws {
        let root = try temporaryDirectory()
        let registry = FileResourceRegistry(
            agentWorkspaceURL: root,
            agentSessionsURL: root.appendingPathComponent("sessions", isDirectory: true)
        )
        let tool = FileTool(registry: registry)
        let session = AISession(id: UUID().uuidString)

        let traversal = try await tool.execute(arguments: [
            "op": .string("read"),
            "uri": .string("agent://workspace/../outside.txt")
        ], session: session)
        if case .error = traversal {
        } else {
            XCTFail("Traversal must be rejected")
        }

        let write = try await tool.execute(arguments: [
            "op": .string("write"),
            "uri": .string("agent://sessions/session.json"),
            "content": .string("{}")
        ], session: session)
        XCTAssertTrue(write.stringValue.contains("read-only") || write.stringValue.contains("Session"))
    }

    func testExplicitSkillFileUsesBodyAccessRules() async throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("manual", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
        ---
        name: manual
        description: User-selected skill
        disable-model-invocation: true
        ---
        Private body
        """.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let tool = SkillTool(manager: SkillsManager(userSkillsURL: root))
        let session = AISession(id: UUID().uuidString)
        let selection = TurnSkillSelection(session: ObjectIdentifier(session), turnID: session.currentTurnID, name: "manual")
        try await TurnSkillSelection.$current.withValue(selection) {
            XCTAssertTrue(session.hasExplicitlySelectedSkill("manual"))
            let result = try await tool.execute(arguments: [
                "op": .string("load"), "name": .string("manual"), "file_path": .string("SKILL.md")
            ], session: session)
            guard case .error = result else {
                return XCTFail("A linked-file grant must not allow a body load.")
            }
        }
    }

    func testMissingReferenceSuggestsOnlyInvocableOwners() async throws {
        let root = try temporaryDirectory()
        for name in ["current", "other", "private-skill"] {
            let folder = root.appendingPathComponent(name)
            let references = folder.appendingPathComponent("references")
            try FileManager.default.createDirectory(at: references, withIntermediateDirectories: true)
            try """
            ---
            name: \(name)
            description: Sample
            disable-model-invocation: \(name == "private-skill")
            ---
            Body
            """.write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            if name != "current" {
                try "Reference body".write(to: references.appendingPathComponent("api.md"), atomically: true, encoding: .utf8)
            }
        }
        let tool = SkillTool(manager: SkillsManager(userSkillsURL: root))
        let result = try await tool.execute(arguments: [
            "op": .string("load"), "name": .string("current"), "file_path": .string("references/api.md")
        ], session: AISession(id: UUID().uuidString))
        guard case .error(let hint) = result else {
            return XCTFail("A different skill's resource must require an explicit load.")
        }
        XCTAssertTrue(hint.contains("other"))
        XCTAssertFalse(hint.contains("private-skill"))
        XCTAssertFalse(hint.contains("Reference body"))
    }

    func testMissingFileReportsLogicalRootOnly() async throws {
        let root = try temporaryDirectory()
        let tool = FileTool(registry: FileResourceRegistry(agentWorkspaceURL: root))
        for op in ["read", "list"] {
            let result = try await tool.execute(arguments: [
                "op": .string(op), "uri": .string("agent://workspace/unknown")
            ], session: AISession(id: UUID().uuidString))
            guard case .error(let hint) = result else {
                return XCTFail("Missing resource must report a failure.")
            }
            XCTAssertTrue(hint.contains("agent://workspace"))
            XCTAssertFalse(hint.contains(root.path))
        }
    }

    func testSkillCatalogDoesNotLoadLinkedResourceContents() async throws {
        let root = try temporaryDirectory()
        let skillRoot = root.appendingPathComponent("skills/sample", isDirectory: true)
        let referenceRoot = skillRoot.appendingPathComponent("references", isDirectory: true)
        try FileManager.default.createDirectory(at: referenceRoot, withIntermediateDirectories: true)
        try """
        ---
        name: sample
        description: Sample skill
        category: development
        ---
        # Body
        Use the reference when needed.
        """.write(
            to: skillRoot.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try "reference body".write(
            to: referenceRoot.appendingPathComponent("api.md"),
            atomically: true,
            encoding: .utf8
        )

        let manager = SkillsManager(userSkillsURL: root.appendingPathComponent("skills"))
        let metadata = await manager.listSkills()
        XCTAssertEqual(metadata.map(\.name), ["design-to-page", "sample"])
        XCTAssertEqual(metadata.last?.linkedFiles, ["references/api.md"])
        let design = await manager.skill(named: "design-to-page")
        XCTAssertTrue(design?.content.contains("viewport proportions") == true)
        XCTAssertTrue(design?.content.contains("session read_image") == true)
        XCTAssertTrue(design?.content.contains("specified frame") == true)

        let tool = SkillTool(manager: manager)
        let session = AISession(id: UUID().uuidString)
        var args: [String: JSONValue] = ["op": .string("load"), "name": .string("sample")]
        let normal = try await tool.execute(arguments: args, session: session)
        args["file_path"] = .string("SKILL.md")
        let explicit = try await tool.execute(arguments: args, session: session)
        XCTAssertEqual(json(explicit), json(normal))
        XCTAssertEqual(json(explicit)?["content"]?.stringValue, "# Body\nUse the reference when needed.")
        args["file_path"] = .string("references/api.md")
        let reference = try await tool.execute(arguments: args, session: session)
        XCTAssertEqual(json(reference)?["content"]?.stringValue, "reference body")
        args["file_path"] = .string("../SKILL.md")
        let invalid = try await tool.execute(arguments: args, session: session)
        guard case .error = invalid else {
            return XCTFail("An invalid linked path must not resolve to the skill body.")
        }

        let loaded = await manager.skill(named: "sample")
        XCTAssertEqual(loaded?.content, "# Body\nUse the reference when needed.")
        XCTAssertEqual(loaded?.linkedFiles["references/api.md"], "reference body")
    }
}
