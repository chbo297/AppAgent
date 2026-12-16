#if DEBUG
import UIKit

/// Launch fixture for the permissions UI test. It uses SDK tools and a provider
/// that returns scripted tool calls without model configuration.
@MainActor enum DemoPermissionTestFixture {
    static func start(in scene: UIWindowScene) async throws -> AgentUI {
        guard let runID = ProcessInfo.processInfo.environment["APPAGENT_PERMISSION_TEST_RUN"],
              UUID(uuidString: runID) != nil,
              let defaults = UserDefaults(suiteName: "com.appagent.permission-test.\(runID)") else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(runID, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for filename in PermissionTestCommand.filenames {
            try Data("Synthetic permission test file".utf8).write(to: directory.appendingPathComponent(filename))
        }

        let tools = ToolCentral()
        await tools.register(TodoTool())
        await tools.register(FileTool(registry: FileResourceRegistry(agentWorkspaceURL: directory)))
        let providers = ModelProviderCentral()
        await providers.register(name: "local", provider: PermissionTestProvider(directory: directory))
        var profile = AIAgentProfile(autoPersist: false, registerBuiltInTools: false)
        profile.permissionStore = AppAgentPermissionStore(defaults: defaults)
        try AIAgent.default.configure(
            profile: profile, toolCentral: tools, providerCentral: providers,
            modelPolicy: .init(primary: "local/permission"), memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: InMemorySessionStorage(), sessionSelectionStore: UserDefaultsSessionSelectionStore(defaults: defaults)
        )
        let ui = try await AgentUI.start(in: scene)
        ui.session?.setChatPanel(.full)
        ui.show()
        return ui
    }
}

private enum PermissionTestCommand: String, CaseIterable {
    case todo, first, restart, revoked

    var filename: String? {
        self == .todo ? nil : "\(rawValue).txt"
    }
    static var filenames: [String] {
        allCases.compactMap(\.filename)
    }

    var toolCall: AIAgentMessage.ToolCall {
        if let filename {
            return .init(id: UUID().uuidString, name: "file", arguments: [
                "op": .string("delete"), "uri": .string("agent://workspace/\(filename)")
            ])
        }
        let item: JSONValue = .object([
            "id": .string("permission-test"), "content": .string("Synthetic task"), "status": .string("completed")
        ])
        return .init(id: UUID().uuidString, name: "todo", arguments: ["todos": .array([item])])
    }

    func receipt(_ result: AIAgentMessage.ToolCallResult, in directory: URL) -> String {
        if let filename {
            let exists = FileManager.default.fileExists(atPath: directory.appendingPathComponent(filename).path)
            switch (result.isError, exists) {
            case (false, false): return "\(rawValue.uppercased()) FILE DELETED"
            case (true, true): return "\(rawValue.uppercased()) FILE RETAINED"
            default: return "UNEXPECTED FILE RESULT"
            }
        }
        return !result.isError && result.content.contains("completed") ? "TODO UPDATED" : "UNEXPECTED TODO RESULT"
    }
}

private struct PermissionTestProvider: ModelProvider {
    let directory: URL
    let name = "Permission UI fixture"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "permission")]
    let requestTimeout: TimeInterval = 10

    func streamCompletion(
        messages: [AIAgentMessage], system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>], modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            defer {
                continuation.finish()
            }
            guard let index = messages.lastIndex(where: \.isGenuineUserInput),
                  let command = PermissionTestCommand(rawValue: messages[index].text.lowercased()) else {
                continuation.yield(.textDelta("UNKNOWN PERMISSION TEST COMMAND"))
                continuation.yield(.done(stopReason: .endTurn))
                return
            }
            let result = messages.suffix(from: index + 1).lazy.flatMap(\.content).compactMap { part in
                if case .toolResult(let result) = part {
                    return result
                }
                return nil
            }.first
            if let result {
                continuation.yield(.textDelta(command.receipt(result, in: directory)))
                continuation.yield(.done(stopReason: .endTurn))
            } else {
                continuation.yield(.toolCall(command.toolCall))
                continuation.yield(.done(stopReason: .toolUse))
            }
        }
    }
}
#endif
