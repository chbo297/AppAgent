import Foundation

/// Unreadable entries are isolated to the file snapshot. The message decoder used on
/// the model path stays strict, and recovered history cannot be sent to a model.
struct SnapshotEntry<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

struct SnapshotMessage: Decodable {
    let value: AIAgentMessage?
    let recovered: Bool

    init(from decoder: Decoder) throws {
        if let message = try? AIAgentMessage(from: decoder) {
            value = message
            recovered = false
            return
        }
        value = try? Self.preview(from: decoder)
        recovered = true
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, source, displayPolicy, content, createdAt, turnID
    }

    private static func preview(from decoder: Decoder) throws -> AIAgentMessage? {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let role = try container.decode(AIAgentMessageRole.self, forKey: .role)
        let source = try container.decodeIfPresent(AIAgentMessageSource.self, forKey: .source)
        let display = try container.decodeIfPresent(AIAgentMessageDisplayPolicy.self, forKey: .displayPolicy)
        // Only reconstruct visible conversation text. Unknown display policies and
        // messages from tools, the host or the agent's private notes are left out.
        guard display == nil || display == .normal,
              source == nil || source == (role == .user ? .user : .agent) else {
                  return nil
              }
        let entries = try container.decode([SnapshotEntry<AIAgentMessage.Content>].self, forKey: .content)
        let text: [AIAgentMessage.Content] = entries.compactMap { entry in
            guard case .text(let text)? = entry.value else {
                return nil
            }
            return .text(text)
        }
        return AIAgentMessage(
            id: try container.decode(String.self, forKey: .id), role: role,
            content: text + [.text("\n[部分历史内容无法读取]")],
            createdAt: try container.decode(Date.self, forKey: .createdAt),
            turnID: try? container.decodeIfPresent(Int.self, forKey: .turnID)
        )
    }
}
