import CryptoKit
import Foundation

/// Offline diagnostics for tool event order. The exported schema has no free-form payload fields.
enum AppAgentToolReplay {
    static let fileName = "tool-replay.html"

    enum EventKind: String, Encodable {
        case started, returned
    }

    enum Termination: String, Encodable {
        case answered, empty, cancelled, failed, interrupted, noTerminalEvent
    }

    struct Event: Encodable {
        let kind: EventKind
        let callID: String
        var batch: Int?
        var isError: Bool?
        var truncated: Bool?
    }

    struct Turn: Encodable {
        private enum CodingKeys: String, CodingKey {
            case turn, events, termination
        }
        let turn: Int
        let runID: UUID?
        var events: [Event] = []
        var termination: Termination?
    }

    private static let turnLimit = 64
    private static let eventLimit = 256

    /// Owned by AppAgentDebugLog under its lock. Run IDs only scope the buffer and are never exported.
    struct Buffer {
        private var order: [UUID] = []
        private var turns: [UUID: Turn] = [:]

        mutating func begin(turn: Int, runID: UUID) {
            guard turns[runID] == nil else {
                return
            }
            if order.count == turnLimit {
                turns.removeValue(forKey: order.removeFirst())
            }
            order.append(runID)
            turns[runID] = Turn(turn: turn, runID: runID)
        }

        mutating func record(_ kind: EventKind, callID: String, runID: UUID,
                             isError: Bool? = nil, truncated: Bool? = nil) {
            guard let count = turns[runID]?.events.count, turns[runID]?.termination == nil else {
                return
            }
            guard count < eventLimit else {
                // Discard the whole trace so dropping a return cannot look like a runtime fault.
                remove(runID)
                return
            }
            turns[runID]?.events.append(Event(kind: kind, callID: safeCallID(callID), isError: isError, truncated: truncated))
        }

        mutating func finish(_ termination: Termination, runID: UUID) {
            guard let count = turns[runID]?.events.count, turns[runID]?.termination == nil else {
                return
            }
            if count == 0 {
                remove(runID)
            } else {
                turns[runID]?.termination = termination
            }
        }

        mutating func discardUnfinished() {
            for runID in order where turns[runID]?.termination == nil {
                remove(runID)
            }
        }

        var snapshot: [Turn] {
            order.compactMap {
                turns[$0]
            }.filter {
                !$0.events.isEmpty
            }
        }

        private mutating func remove(_ runID: UUID) {
            turns.removeValue(forKey: runID)
            order.removeAll {
                $0 == runID
            }
        }
    }

    // Read only the identifiers and outcome. A session can contain large images and workspace snapshots.
    private struct History: Decodable {
        struct Record: Decodable {
            let turnID: Int
            let runID: UUID?
            let startedAt: Date
            let outcome: AIAgentTurnRecord.Outcome?
        }
        struct Message: Decodable {
            struct Part: Decodable {
                struct Call: Decodable {
                    let id: String
                }
                struct Result: Decodable {
                    let toolCallId: String
                    let isError: Bool
                    let truncated: Bool?

                    private enum CodingKeys: CodingKey {
                        case toolCallId, isError, truncated, content
                    }

                    init(from decoder: Decoder) throws {
                        let fields = try decoder.container(keyedBy: CodingKeys.self)
                        toolCallId = try fields.decode(String.self, forKey: .toolCallId)
                        isError = try fields.decode(Bool.self, forKey: .isError)
                        if let flag = try fields.decodeIfPresent(Bool.self, forKey: .truncated) {
                            truncated = flag
                        } else {
                            // Older snapshots only contain the executor's inline budget warning.
                            let text = try? fields.decode(String.self, forKey: .content)
                            truncated = text?.contains("\n\n…[truncated: ") == true
                                && text?.contains("-byte tool output budget. Narrow the request") == true ? true : nil
                        }
                    }
                }
                let type: String
                let toolCall: Call?
                let toolResult: Result?
            }
            let turnID: Int?
            let content: [Part]
        }
        let turnRecords: [Record]
        let messages: [Message]
    }

    /// Runtime events win. Saved messages retain batch order, not concurrent completion order.
    static func merged(runtime: [Turn], sessions: URL) -> [Turn] {
        var runtime = runtime
        let room = turnLimit - runtime.count
        let incomplete = runtime.indices.filter { index in
            runtime[index].events.contains {
                $0.kind == .returned && $0.isError == nil
            }
        }
        guard room > 0 || !incomplete.isEmpty else {
            return runtime
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var seen = Set(runtime.compactMap(\.runID))
        var saved: [(date: Date, turn: Turn)] = []
        let files = (try? FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)) ?? []
        for file in files.sorted(by: {
            $0.path < $1.path
        }) where file.pathExtension == "json" {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  let history = try? decoder.decode(History.self, from: data) else {
                continue
            }
            let messages = Dictionary(grouping: history.messages, by: \.turnID)
            for record in history.turnRecords.reversed() {
                if let id = record.runID, let index = incomplete.first(where: {
                    runtime[$0].runID == id
                }) {
                    fillMissingReceipts(in: &runtime[index], from: messages[record.turnID] ?? [])
                }
                guard room > 0 else {
                    continue
                }
                if saved.count == room, let oldest = saved.first, record.startedAt < oldest.date {
                    continue
                }
                if let id = record.runID, seen.contains(id) {
                    continue
                }
                guard let group = messages[record.turnID],
                      let turn = recovered(record, messages: group) else {
                    continue
                }
                if let id = record.runID {
                    seen.insert(id)
                }
                let index = saved.firstIndex {
                    $0.date >= record.startedAt
                } ?? saved.endIndex
                saved.insert((record.startedAt, turn), at: index)
                if saved.count > room {
                    saved.removeFirst()
                }
            }
        }
        return saved.map(\.turn) + runtime
    }

    /// 只按同一轮中的调用 ID 补充状态，保留并发工具实际完成的顺序。
    private static func fillMissingReceipts(in turn: inout Turn, from messages: [History.Message]) {
        for message in messages {
            for part in message.content {
                guard let result = part.toolResult else {
                    continue
                }
                let id = safeCallID(result.toolCallId)
                guard let index = turn.events.firstIndex(where: {
                    $0.kind == .returned && $0.callID == id && $0.isError == nil
                }) else {
                    continue
                }
                turn.events[index].isError = result.isError
                turn.events[index].truncated = result.truncated
            }
        }
    }

    private static func recovered(_ record: History.Record, messages: [History.Message]) -> Turn? {
        var turn = Turn(turn: record.turnID, runID: record.runID)
        var batch = 0
        for message in messages {
            if message.content.contains(where: {
                $0.type == "toolUse"
            }) {
                batch += 1
            }
            for part in message.content {
                if part.type == "toolUse", let call = part.toolCall {
                    turn.events.append(Event(kind: .started, callID: safeCallID(call.id), batch: batch))
                } else if part.type == "toolResult", let result = part.toolResult {
                    guard batch > 0 else {
                        return nil
                    }
                    turn.events.append(Event(kind: .returned, callID: safeCallID(result.toolCallId),
                                             batch: batch, isError: result.isError, truncated: result.truncated))
                }
                if turn.events.count > eventLimit {
                    return nil
                }
            }
        }
        guard !turn.events.isEmpty else {
            return nil
        }
        switch record.outcome {
        case .answered: turn.termination = .answered
        case .empty: turn.termination = .empty
        case .cancelled: turn.termination = .cancelled
        case .failed: turn.termination = .failed
        case .interrupted: turn.termination = .interrupted
        case nil: break
        }
        return turn
    }

    // Keep ordinary opaque IDs comparable with the other logs. Alias irregular IDs, whose
    // characters or length may carry unrelated data. The per-process key also scopes the aliases.
    private static let aliasKey = SymmetricKey(size: .bits256)

    private static func safeCallID(_ id: String) -> String {
        let bytes = id.utf8
        if !bytes.isEmpty, bytes.count <= 128, bytes.allSatisfy({ byte in
            switch byte {
            case 45, 46, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }) {
            return id
        }
        let digest = HMAC<SHA256>.authenticationCode(for: Data(bytes), using: aliasKey)
        return "~" + digest.prefix(16).map {
            String(format: "%02x", $0)
        }.joined()
    }
}
