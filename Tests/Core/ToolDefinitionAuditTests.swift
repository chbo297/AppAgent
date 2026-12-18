import Foundation
import XCTest
@testable import AppAgent

final class ToolDefinitionAuditTests: XCTestCase {
    func testCompactReadParameters() {
        let fields = SessionTool().modelParameters.properties
        XCTAssertNil(fields["max_messages"])
        XCTAssertNotNil(fields["limit"])
        XCTAssertNotNil(fields["message_byte_offset"])
        XCTAssertNotNil(FileTool().modelParameters.properties["scope"])
        XCTAssertNotNil(ScreenshotTool().modelParameters.properties["target"])
    }

    @MainActor
    func testCurrentOfferAndPolicyChanges() async throws {
        let agent = makeIsolatedAgent()
        let session = await agent.createSession()

        func snapshot() async throws -> (audit: ToolDefinitionAudit, encoded: Data) {
            let offered = await session.executor.availableTools(session: session)
            let system = await session.executor.assembleSystemPrompt(session: session)
            let definitions = OpenAIResponsesMapper.toTools(offered.map { tool in
                .content(tool)
            })
            let audit = try ToolDefinitionAudit(instructions: SystemPrompt.joinedText(system), tools: definitions)
            XCTAssertEqual(Set(audit.sizes.keys), Set(offered.map(\.name)))
            let data = try JSONSerialization.data(withJSONObject: definitions, options: [.sortedKeys, .withoutEscapingSlashes])
            return (audit, data)
        }

        let (original, wire) = try await snapshot()
        let repeated = try await snapshot()
        XCTAssertEqual(original, repeated.audit)
        XCTAssertEqual(wire, repeated.encoded)
        XCTAssertNotNil(original.sizes["todo"])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(original)
        print("ToolDefinitionAudit " + String(decoding: data, as: UTF8.self))
        if let path = ProcessInfo.processInfo.environment["APPAGENT_TOOL_BASELINE"] {
            let previous = try JSONDecoder().decode(ToolDefinitionAudit.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            print("Tool definition changes " + original.changes(from: previous).joined(separator: ", "))
        }

        session.toolPolicy = .init(excludedNames: ["todo"])
        let filtered = try await snapshot().audit
        XCTAssertNil(filtered.sizes["todo"])
        XCTAssertLessThan(filtered.toolBytes, original.toolBytes)
        XCTAssertTrue(filtered.changes(from: original).contains("todo \(try XCTUnwrap(original.sizes["todo"])) -> 0"))
        session.toolPolicy = .init()
        let restored = try await snapshot()
        XCTAssertEqual(restored.audit, original)
        XCTAssertEqual(restored.encoded, wire)
    }

    func testNestedDuplicatesAndReportPrivacy() throws {
        let rule = "Keep this example private and verify the result."
        let tool: [String: Any] = [
            "name": "example", "description": rule,
            "parameters": ["properties": ["rows": ["items": ["description": rule]]]]
        ]
        let audit = try ToolDefinitionAudit(instructions: rule, tools: [tool])
        XCTAssertEqual(audit.repeatedRules.count, 3)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(audit), as: UTF8.self).contains(rule))
        XCTAssertThrowsError(try ToolDefinitionAudit(instructions: "", tools: [tool, tool]))
    }
}
