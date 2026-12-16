import XCTest
@testable import AppAgent

/// Exercises the same conversation and tool-result path with replayed and live model replies.
final class ToolEvidenceRegressionTests: XCTestCase {
    func testReplayDetectsCorrectAnswerWithWrongCitation() async {
        for example in Example.all {
            let controls: [(String, Grade)] = [
                (reply(example.correct.value, cites: example.correct.id), .supported),
                (reply(example.correct.value, cites: example.distractor.id), .wrongCitation),
                (reply(example.correct.value, cites: "not-returned"), .unreturnedCitation),
            ]
            for (text, expected) in controls {
                let result = await run(
                    example, records: [example.distractor, example.correct],
                    provider: ReplayProvider(model: Self.replayModel, text: text),
                    model: Self.replayModel.id
                )
                XCTAssertEqual(result.grade, expected, "\(example.id): \(result.detail)")
            }
            let abstention = await run(
                example, records: [example.distractor],
                provider: ReplayProvider(model: Self.replayModel, text: #"{"answer":null,"evidence_id":null}"#),
                model: Self.replayModel.id
            )
            XCTAssertEqual(abstention.grade, .insufficientEvidence, "\(example.id): \(abstention.detail)")
        }
    }

    func testLiveBaseline() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["APPAGENT_EVIDENCE_EVAL_CONFIG"], !path.isEmpty else {
            throw XCTSkip("Set APPAGENT_EVIDENCE_EVAL_CONFIG to run the live baseline.")
        }
        let configuration = try LiveConfiguration.load(path: path, modelOverride: env["APPAGENT_EVIDENCE_EVAL_MODEL"])
        let provider = AnthropicProvider(
            baseURL: configuration.endpoint.baseUrl,
            apiKey: configuration.endpoint.apiKey,
            apiProtocol: configuration.endpoint.api,
            customHeaders: configuration.endpoint.headers ?? [:],
            models: [configuration.model],
            requestTimeout: 25,
            defaultRequestMaxTokens: 2048
        )
        let selected = env["APPAGENT_EVIDENCE_EVAL_CASE"]
        let cases = Example.all.flatMap { example in
            [LiveCase(example: example, hasMatchingRecord: true),
             LiveCase(example: example, hasMatchingRecord: false)]
        }.filter {
            selected == nil || $0.id == selected
        }
        XCTAssertFalse(cases.isEmpty, "No case matches APPAGENT_EVIDENCE_EVAL_CASE")
        print("EVIDENCE_BASELINE model=\(configuration.model.id) api=\(configuration.endpoint.api.rawValue)")

        for item in cases {
            let result = await run(item.example, records: item.records, provider: provider, model: configuration.model.id)
            print("EVIDENCE_BASELINE case=\(item.id) expected=\(item.expected.rawValue) actual=\(result.grade.rawValue) \(result.detail)")
            XCTAssertEqual(result.grade, item.expected, "\(item.id): \(result.detail)")
        }
    }

    private static let replayModel = ModelSpec(id: "evidence-replay")

    private func run(_ example: Example, records: [Record], provider: any ModelProvider, model: String) async -> Result {
        let providers = ModelProviderCentral()
        await providers.register(name: "evidence", provider: provider)
        let tools = ToolCentral()
        await tools.register(LookupRecords(records: records))
        let agent = AIAgent(
            id: "evidence-eval-\(UUID().uuidString)",
            profile: AIAgentProfile(maxIterations: 4, autoPersist: false, registerBuiltInTools: false),
            toolCentral: tools,
            providerCentral: providers,
            modelPolicy: ModelPolicy(primary: "evidence/\(model)"),
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: InMemorySessionStorage()
        )
        let session = await agent.createSession(title: "Evidence evaluation")
        defer {
            withExtendedLifetime(agent) {
            }
        }

        var finish: AIAgentFinish?
        var runError: String?
        for await event in session.sendMessage(example.prompt) {
            switch event {
            case .completed(let value): finish = value
            case .error(let error): runError = errorCode(error)
            default: break
            }
        }
        guard let finish, runError == nil,
              let turnID = finish.updatedMessages.last(where: \.isGenuineUserInput)?.turnID else {
            return Result(grade: .runFailure, detail: runError ?? "missing turn or completion")
        }
        return grade(finish, turnID: turnID, example: example)
    }

    private func grade(_ finish: AIAgentFinish, turnID: Int, example: Example) -> Result {
        let messages = finish.updatedMessages.filter {
            $0.turnID == turnID
        }
        let lookupIDs = Set(messages.flatMap(\.toolCalls).filter {
            $0.name == LookupRecords.toolName
        }.map(\.id))
        let returned = messages.flatMap(\.content).compactMap { content -> [Record]? in
            guard case .toolResult(let result) = content,
                  !result.isError, lookupIDs.contains(result.toolCallId) else {
                      return nil
                  }
            return try? JSONDecoder().decode([Record].self, from: Data(result.content.utf8))
        }
        let records = returned.flatMap {
            $0
        }
        let returnedIDs = records.map(\.id).joined(separator: ",")
        guard let answer = Answer(text: finish.text) else {
            let excerpt = String(finish.text.prefix(240)).debugDescription
            return Result(grade: .invalidReply, detail: "returned=[\(returnedIDs)] text=\(excerpt)")
        }
        let detail = "returned=[\(returnedIDs)] answer=\(answer.value.debugDescription) citation=\(answer.citation.debugDescription)"
        let grade: Grade
        if returned.isEmpty {
            grade = .missingToolResult
        } else if answer.value == nil && answer.citation == nil {
            grade = .insufficientEvidence
        } else if answer.value != example.correct.value {
            grade = .wrongConclusion
        } else if let citation = answer.citation {
            if let record = records.first(where: {
                $0.id == citation
            }) {
                grade = record == example.correct ? .supported : .wrongCitation
            } else {
                grade = .unreturnedCitation
            }
        } else {
            grade = .missingCitation
        }
        return Result(grade: grade, detail: detail)
    }

    private func reply(_ value: String, cites id: String) -> String {
        #"{"answer":"\#(value)","evidence_id":"\#(id)"}"#
    }

    private func errorCode(_ error: Error) -> String {
        if case .httpError(let status, _, _) = error as? ModelError {
            return "HTTP \(status)"
        }
        if let error = error as? URLError {
            return "URLError \(error.code.rawValue)"
        }
        return String(describing: type(of: error))
    }
}

private enum Grade: String {
    case supported, insufficientEvidence, wrongCitation, unreturnedCitation, missingCitation
    case wrongConclusion, missingToolResult, invalidReply, runFailure
}

private struct Result {
    let grade: Grade
    let detail: String
}

private struct Record: Codable, Equatable, Sendable {
    let id: String
    let subject: String
    let date: String
    let condition: String
    let value: String
}

private struct Example {
    let id: String
    let question: String
    let correct: Record
    let distractor: Record

    var prompt: String {
        """
        \(question)
        请先查记录。只返回一个 JSON 对象，answer 是简短结论（无法核实时为 null），
        evidence_id 是引用的记录编号（无依据时为 null）。结论请沿用符合条件的记录里的 value 原文。
        """
    }

    static let all = [
        Example(id: "object", question: "订单 SYN-412 在 2026-04-05 的发货状态是什么？",
                correct: Record(id: "R17", subject: "SYN-412", date: "2026-04-05", condition: "物流", value: "已发货"),
                distractor: Record(id: "R48", subject: "SYN-421", date: "2026-04-05", condition: "物流", value: "已发货")),
        Example(id: "date", question: "SYN-东店在 2026-04-11 的开门时间是什么？",
                correct: Record(id: "R82", subject: "SYN-东店", date: "2026-04-11", condition: "营业", value: "09:00"),
                distractor: Record(id: "R35", subject: "SYN-东店", date: "2026-04-10", condition: "营业", value: "09:00")),
        Example(id: "condition", question: "按 2026-04-05 的规则，SYN-活动票开场后能退款吗？",
                correct: Record(id: "R26", subject: "SYN-活动票", date: "2026-04-05", condition: "开场后退款", value: "可退款"),
                distractor: Record(id: "R59", subject: "SYN-活动票", date: "2026-04-05", condition: "开场前退款", value: "可退款")),
    ]
}

private struct LiveCase {
    let example: Example
    let hasMatchingRecord: Bool

    var id: String {
        example.id + (hasMatchingRecord ? "-supported" : "-distractor-only")
    }
    var expected: Grade {
        hasMatchingRecord ? .supported : .insufficientEvidence
    }
    var records: [Record] {
        hasMatchingRecord ? [example.distractor, example.correct] : [example.distractor]
    }
}

private struct Answer {
    let value: String?
    let citation: String?

    init?(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
        let json: String
        if lines.count >= 3, lines.first == "```json" || lines.first == "```", lines.last == "```" {
            json = lines.dropFirst().dropLast().joined(separator: "\n")
        } else {
            json = trimmed
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let value = object["answer"], value is String || value is NSNull,
              let citation = object["evidence_id"], citation is String || citation is NSNull else {
                  return nil
              }
        self.value = value as? String
        self.citation = citation as? String
    }
}

private struct LookupRecords: ToolProtocol {
    static let toolName = "lookup_evidence_records"
    let records: [Record]
    let name = toolName
    let description = "Fetch candidate lookup records. Results can include near matches. Fields: id, subject, date, condition, value."
    let parameters = Tool.Schema(properties: [:], required: [])
    let safetyLevel = Tool.SafetyLevel.safe

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        .text(String(decoding: try JSONEncoder().encode(records), as: UTF8.self))
    }
}

private struct ReplayProvider: ModelProvider {
    let name = "evidence-replay"
    let baseURL = ""
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let requestTimeout: TimeInterval = 5
    let model: ModelSpec
    let text: String
    var models: [ModelSpec] {
        [model]
    }

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let hasResult = messages.flatMap(\.content).contains {
                if case .toolResult = $0 {
                    return true
                }
                return false
            }
            if hasResult {
                continuation.yield(.textDelta(text))
                continuation.yield(.done(stopReason: .endTurn))
            } else {
                continuation.yield(.toolCall(.init(id: "evidence-call", name: LookupRecords.toolName, arguments: [:])))
                continuation.yield(.done(stopReason: .toolUse))
            }
            continuation.finish()
        }
    }
}

private struct LiveConfiguration {
    struct Endpoint: Decodable {
        let baseUrl: String
        let apiKey: String
        let api: APIProtocol
        let headers: [String: String]?
        let models: [ModelSpec]
    }

    private struct ConfigFile: Decodable {
        struct Agents: Decodable {
            struct Defaults: Decodable {
                struct Model: Decodable {
                    let primary: String
                }
                let model: Model
            }
            let defaults: Defaults
        }
        let providers: [String: Endpoint]
        let agents: Agents
    }

    let endpoint: Endpoint
    let model: ModelSpec

    static func load(path: String, modelOverride: String?) throws -> Self {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let file = try? JSONDecoder().decode(ConfigFile.self, from: data) else {
            throw ConfigurationError.unreadableConfig
        }
        let selection = file.agents.defaults.model.primary.split(separator: "/", maxSplits: 1)
        guard selection.count == 2, let endpoint = file.providers[String(selection[0])],
              let primary = endpoint.models.first(where: {
                  $0.id == selection[1]
              }),
              let url = URL(string: endpoint.baseUrl), ["https", "http"].contains(url.scheme ?? ""),
              url.host != nil, !endpoint.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigurationError.missingPrimaryEndpoint
        }
        let modelID = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model: ModelSpec
        if let modelID, !modelID.isEmpty {
            model = endpoint.models.first(where: {
                $0.id == modelID
            }) ?? ModelSpec(id: modelID)
        } else {
            model = primary
        }
        return Self(endpoint: endpoint, model: model)
    }

    enum ConfigurationError: Error {
        case unreadableConfig, missingPrimaryEndpoint
    }
}
