//
//  SkillsTool.swift
//  AppAgent
//

import Foundation

// MARK: - SkillTool

/// Unified skill discovery, loading, and user-skill management tool.
///
/// The default operation is `catalog`, which only returns category summaries.
/// Models can progressively expand a category with `list`, load one skill with
/// `load`, and access linked resources with the same operation.
public struct SkillTool: ToolProtocol {
    public let name = "skill"
    public let description = """
        Discover and load AppAgent skills progressively. \
        Use op='catalog' for compact category summaries, op='list' to expand one category, \
        and op='load' to read a skill's full SKILL.md and linked_files. Reuse that body. Load references with this same tool and the owning skill's name. \
        Use op='create' or 'delete' only when managing user skills.
        """
    public let parameters = Tool.Schema(
        properties: [
            "op": .string(
                description: "Operation.",
                enumValues: ["catalog", "list", "load", "create", "delete"],
                defaultValue: .string("catalog")
            ),
            "category": .string(
                description: "Category to expand for op='list' or the category for op='create'."
            ),
            "name": .string(
                description: "Skill name for op='load', 'create', or 'delete'."
            ),
            "file_path": .string(
                description: "Omit for the skill body. For a linked resource, use a path from linked_files."
            ),
            "content": .string(
                description: "Complete SKILL.md content for op='create'."
            )
        ],
        required: []
    )
    public let group: String = "skills"
    public let safetyLevel: Tool.SafetyLevel = .safe

    private let managerOverride: SkillsManager?

    /// Resolve the owning agent's skills when this tool executes.
    public init() {
        managerOverride = nil
    }

    public init(manager: SkillsManager) {
        managerOverride = manager
    }

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments["op"]?.stringValue ?? "catalog" {
        case "catalog", "list", "load":
            return .safe
        case "create", "delete":
            return .sensitive
        default:
            return .safe
        }
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        guard let manager = resolvedManager(in: session) else {
            return .error("No skills manager is available for this session.")
        }
        let op = arguments["op"]?.stringValue ?? "catalog"

        switch op {
        case "catalog":
            return await catalog(manager: manager)
        case "list":
            return await list(category: arguments["category"]?.stringValue, manager: manager)
        case "load":
            if let path = arguments["file_path"], path.stringValue == nil {
                return .error("Expected a linked resource path string for file_path.")
            }
            // Resolve the body before checking access. A linked-file grant cannot grant the body.
            let path = arguments["file_path"]?.stringValue
            return await load(
                name: arguments["name"]?.stringValue,
                filePath: path == "SKILL.md" ? nil : path,
                session: session,
                manager: manager
            )
        case "create":
            return try await create(
                name: arguments["name"]?.stringValue,
                category: arguments["category"]?.stringValue,
                content: arguments["content"]?.stringValue,
                manager: manager
            )
        case "delete":
            return try await delete(name: arguments["name"]?.stringValue, manager: manager)
        default:
            return .error("Unknown op '\(op)'. Use catalog, list, load, create, or delete.")
        }
    }

    func resolvedManager(in session: AISession) -> SkillsManager? {
        managerOverride ?? session.agentMask?.skillsManager
    }

    private func catalog(manager: SkillsManager) async -> Tool.Output {
        let skills = await manager.listSkills().filter(\.modelInvocable)
        var counts: [String: Int] = [:]
        for skill in skills {
            let category = skill.category ?? "uncategorized"
            counts[category, default: 0] += 1
        }

        let categories = counts.keys.sorted().map { category in
            JSONValue.object([
                "category": .string(category),
                "count": .number(Double(counts[category] ?? 0))
            ])
        }

        return .json(.object([
            "categories": .array(categories),
            "skill_count": .number(Double(skills.count)),
            "next": .string("Use op='list' with a category before loading a specific skill.")
        ]))
    }

    private func list(category: String?, manager: SkillsManager) async -> Tool.Output {
        let skills = await manager.listSkills(category: category).filter(\.modelInvocable)
        let items = skills.map { skill in
            var item: [String: JSONValue] = [
                "name": .string(skill.name),
                "description": .string(skill.description)
            ]
            if let category = skill.category {
                item["category"] = .string(category)
            }
            return JSONValue.object(item)
        }

        return .json(.object([
            "category": category.map(JSONValue.string) ?? .null,
            "skills": .array(items),
            "count": .number(Double(items.count))
        ]))
    }

    // Keep the permission check and read on the same discovery entry across skill mutations.
    private func load(name: String?, filePath: String?, session: AISession, manager: isolated SkillsManager) -> Tool.Output {
        guard let name, !name.isEmpty else {
            return .error("Missing required parameter: name for op='load'.")
        }
        let notFound = Tool.Output.error("Skill '\(name)' not found. Use op='catalog' or op='list' first.")
        guard let skill = manager.metadata(named: name),
              skill.modelInvocable || (filePath != nil && session.hasExplicitlySelectedSkill(name)) else {
            return notFound
        }

        if let filePath {
            guard let content = manager.linkedFile(skillName: name, filePath: filePath) else {
                let owners = manager.listSkills().filter {
                    $0.modelInvocable && $0.name != name && $0.linkedFiles.contains(filePath)
                }.prefix(3).map(\.name)
                let hint = owners.isEmpty
                    ? "Use only paths in this skill's linked_files."
                    : "For this path use skill op='load' with name from: " + owners.joined(separator: ", ")
                return .error("Linked file '\(filePath)' is unavailable in '\(name)'. " + hint)
            }
            return .json(.object([
                "name": .string(skill.name),
                "file_path": .string(filePath),
                "content": .string(content)
            ]))
        }

        guard let body = manager.instructions(named: name) else {
            return notFound
        }
        var result: [String: JSONValue] = [
            "name": .string(skill.name),
            "description": .string(skill.description),
            "content": .string(body)
        ]
        if let category = skill.category {
            result["category"] = .string(category)
        }
        if !skill.linkedFiles.isEmpty {
            result["linked_files"] = .array(skill.linkedFiles.map(JSONValue.string))
        }
        return .json(.object(result))
    }

    private func create(name: String?, category: String?, content: String?, manager: SkillsManager) async throws -> Tool.Output {
        guard let name, !name.isEmpty else {
            return .error("Missing required parameter: name for op='create'.")
        }
        guard let content, !content.isEmpty else {
            return .error("Missing required parameter: content for op='create'.")
        }
        try await manager.createSkill(name: name, content: content, category: category)
        return .json(.object([
            "success": .bool(true),
            "name": .string(name),
            "category": category.map(JSONValue.string) ?? .null
        ]))
    }

    private func delete(name: String?, manager: SkillsManager) async throws -> Tool.Output {
        guard let name, !name.isEmpty else {
            return .error("Missing required parameter: name for op='delete'.")
        }
        try await manager.deleteSkill(name: name)
        return .json(.object([
            "success": .bool(true),
            "name": .string(name)
        ]))
    }
}
