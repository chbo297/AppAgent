//
//  TodoTool.swift
//  AppAgent
//

import Foundation

/// Tool that provides session-level task list management.
///
/// State is stored in `session.uiState` so the UI layer can observe changes.
/// Reference: hermes-agent `todo` tool.
public final class TodoTool: ToolProtocol {
    private static let statuses = ["pending", "in_progress", "completed", "cancelled"]
    public let name = "todo"
    public let description = "Read or update the current session checklist."
    public let parameters = Tool.Schema(
        properties: [
            "op": .string(enumValues: ["list", "upsert", "replace"]),
            "todos": .array(
                description: "upsert by id, replace the entire list.",
                items: .object(
                    properties: [
                        "id": .string(description: "Unique item identifier"),
                        "content": .string(description: "Task description"),
                        "status": .string(
                            description: "Current status",
                            enumValues: TodoTool.statuses
                        )
                    ],
                    required: ["id", "content", "status"]
                )
            )
        ],
        required: ["op"]
    )
    public let group: String = "core"
    public let safetyLevel: Tool.SafetyLevel = .safe

    /// Internal todo storage key in SessionUIState.
    private static let stateKey = "todos"

    public init() {}

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        arguments["op"] == .string("list") ? .safe : .moderate
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        guard let op = arguments["op"]?.stringValue, ["list", "upsert", "replace"].contains(op),
              Set(arguments.keys).isSubset(of: ["op", "todos"]) else {
            return .error("Use list, upsert by id, or replace for a complete list.")
        }
        if op == "list" {
            guard arguments["todos"] == nil else {
                return .error("list takes no todos. Use upsert to update items.")
            }
            return currentListOutput(session: session)
        }
        guard !SessionToolAccess.isReadOnly(session) else {
            return .error("The current session is read-only.")
        }
        guard let rows = arguments["todos"]?.arrayValue, op == "replace" || !rows.isEmpty else {
            return .error("Supply todos. Only replace accepts an empty list.")
        }
        var items = op == "replace" ? [] : loadTodos(session: session)
        var ids = Set<String>()
        for (index, row) in rows.enumerated() {
            guard let id = row["id"]?.stringValue, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ids.insert(id).inserted, let content = row["content"]?.stringValue,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let status = row["status"]?.stringValue, Self.statuses.contains(status) else {
                return .error("todos[\(index)] needs a unique id, content and a valid status. Nothing changed.")
            }
            let item = TodoItem(id: id, content: content, status: status)
            if let i = items.firstIndex(where: { existing in
                existing.id == id
            }) {
                items[i] = item
            } else {
                items.append(item)
            }
        }
        saveTodos(items, session: session)
        return currentListOutput(session: session)
    }

    // MARK: - Private

    private func currentListOutput(session: AISession) -> Tool.Output {
        let todos = loadTodos(session: session)
        if todos.isEmpty {
            return .json(.object([
                "todos": .array([]),
                "message": .string("Task list is empty.")
            ]))
        }
        let items: [JSONValue] = todos.map { item in
            .object([
                "id": .string(item.id),
                "content": .string(item.content),
                "status": .string(item.status)
            ])
        }
        return .json(.object(["todos": .array(items)]))
    }

    private func loadTodos(session: AISession) -> [TodoItem] {
        (session.uiState.get(Self.stateKey) as [TodoItem]?) ?? []
    }

    private func saveTodos(_ items: [TodoItem], session: AISession) {
        session.uiState.set(Self.stateKey, value: items)
    }
}

// MARK: - TodoItem

/// A single task item in the session's todo list.
public struct TodoItem: Sendable {
    public let id: String
    public let content: String
    public let status: String // pending, in_progress, completed, cancelled

    public init(id: String, content: String, status: String) {
        self.id = id
        self.content = content
        self.status = status
    }
}
