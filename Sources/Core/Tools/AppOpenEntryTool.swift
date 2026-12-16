//
//  AppOpenEntryTool.swift
//  AppAgent
//

import Foundation

/// Tool that opens product entries within the host app.
///
/// Thin wrapper over `AppEntryOpeningProvider` — the host app provides the actual
/// entry catalog and opening logic.
public struct AppOpenEntryTool: ToolProtocol, SessionUIBoundTool {
    public let name = "open_entry"
    public let description = """
        Open a product entry within the app. An entry may open one page or start a \
        multi-page product flow. Success means the request was accepted/submitted; \
        it does not confirm that the destination is visible or the flow has completed. \
        Check the host's current page before deciding whether to retry. \
        If the result is not_foreground, report that navigation was skipped and do not retry automatically. \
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
    private let bindingOverride: (@MainActor @Sendable (AISession) -> SessionUIOperationBinding?)?

    public init(provider: any AppEntryOpeningProvider) {
        self.provider = provider
        self.bindingOverride = nil
    }

    init(provider: any AppEntryOpeningProvider,
         captureBinding: @escaping @MainActor @Sendable (AISession) -> SessionUIOperationBinding?) {
        self.provider = provider
        self.bindingOverride = captureBinding
    }

    public func chatAction(for arguments: [String: JSONValue]) -> ChatActionPresentation? {
        guard let key = arguments["entryKey"]?.stringValue, !key.isEmpty else {
            return nil
        }
        return provider.chatAction(for: key, parameters: arguments["parameters"]?.objectValue ?? [:])
    }

    public func chatActionArguments(for arguments: [String: JSONValue], result: Tool.Output) -> [String: JSONValue]? {
        guard case .json(let receipt) = result, receipt["submitted"] == .bool(true) else {
            return nil
        }
        return arguments
    }

    public func usesSessionUI(arguments: [String: JSONValue]) -> Bool {
        arguments["entryKey"]?.stringValue?.isEmpty == false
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

        try Task.checkCancellation()
        let binding: SessionUIOperationBinding?
        if let bindingOverride {
            binding = await bindingOverride(session)
        } else {
            binding = await SessionUIOperationBinding.originating(for: self, session: session)
        }
        try await ToolExecutionAccess.authorizePreparation(self, arguments: arguments, session: session)
        let params = arguments["parameters"]?.objectValue ?? [:]
        let navigate = try await provider.prepareEntry(
            entryKey: entryKey, parameters: params, session: session, sceneIdentifier: binding?.sceneIdentifier
        )
        try Task.checkCancellation()
        let submitted = try await binding?.commit(self, arguments: arguments) {
            try navigate()
            #if canImport(UIKit)
            if !Task.isCancelled, binding?.isCurrent == true {
                _ = AgentUI.foreground?.workspace.revealHostInterface(for: session)
            }
            #endif
            return true
        } ?? false
        if !submitted {
            return .json(.object([
                "success": .bool(false),
                "submitted": .bool(false),
                "completion": .string("skipped"),
                "code": .string("not_foreground"),
                "entry_key": .string(entryKey),
                "message": .string("Navigation skipped because the requesting session lost or did not have an eligible UI binding. No jump was queued.")
            ]))
        }
        return .json(.object([
            "success": .bool(true),
            "submitted": .bool(true),
            "completion": .string("unconfirmed"),
            "entry_key": .string(entryKey),
            "message": .string("Product entry request submitted for '\(entryKey)'; presentation and flow completion are unconfirmed.")
        ]))
    }

}
