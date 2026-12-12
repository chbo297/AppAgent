//
//  AppOpenEntryTool.swift
//  AppAgent
//

import Foundation

/// Tool that opens product entries within the host app.
///
/// Thin wrapper over `AppEntryOpeningProvider` — the host app provides the actual
/// entry catalog and opening logic.
public struct AppOpenEntryTool: ToolProtocol {
    public let name = "open_entry"
    public let description = """
        Open a product entry within the app. An entry may open one page or start a \
        multi-page product flow. Success means the request was accepted/submitted; \
        it does not confirm that the destination is visible or the flow has completed. \
        Check the host's current page before deciding whether to retry. \
        Call with no arguments to list available entries.
        """
    public let parameters = Tool.Schema(
        properties: [
            "entryKey": .string(description: "Key of the entry to open. Omit to list available entries."),
            "parameters": .object(
                description: "Parameters for the entry, matching its declared schema."
            )
        ],
        required: []
    )
    public let group: String = "custom"
    public let safetyLevel: Tool.SafetyLevel = .moderate

    private let provider: any AppEntryOpeningProvider

    public init(provider: any AppEntryOpeningProvider) {
        self.provider = provider
    }

    public func chatAction(for arguments: [String: JSONValue]) -> ChatActionPresentation? {
        guard let key = arguments["entryKey"]?.stringValue, !key.isEmpty else {
            return nil
        }
        return provider.chatAction(for: key, parameters: arguments["parameters"]?.objectValue ?? [:])
    }

    public func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        // No entryKey → list available entries
        guard let entryKey = arguments["entryKey"]?.stringValue, !entryKey.isEmpty else {
            let entries = await provider.availableEntries()
            let items: [JSONValue] = entries.map { entry in
                var obj: [String: JSONValue] = [
                    "key": .string(entry.key),
                    "name": .string(entry.name),
                    "description": .string(entry.description)
                ]
                if let schema = entry.parameterSchema, !schema.properties.isEmpty {
                    obj["parameters"] = .array(schema.properties.keys.sorted().map {
                        .string($0)
                    })
                    if !schema.required.isEmpty {
                        obj["required"] = .array(schema.required.map {
                            .string($0)
                        })
                    }
                }
                return .object(obj)
            }
            return .json(.object([
                "available_entries": .array(items),
                "count": .number(Double(items.count))
            ]))
        }

        let params = arguments["parameters"]?.objectValue ?? [:]
        try await provider.openEntry(entryKey: entryKey, parameters: params)
        #if canImport(UIKit)
        await MainActor.run {
            if !Task.isCancelled {
                _ = AgentUI.foreground?.workspace.revealHostInterface(for: session)
            }
        }
        #endif

        return .json(.object([
            "success": .bool(true),
            "submitted": .bool(true),
            "completion": .string("unconfirmed"),
            "entry_key": .string(entryKey),
            "message": .string("Product entry request submitted for '\(entryKey)'; presentation and flow completion are unconfirmed.")
        ]))
    }
}
