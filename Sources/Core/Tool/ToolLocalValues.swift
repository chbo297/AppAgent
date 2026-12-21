import Foundation

extension Tool {
    /// Register an exact value for this execution only. Copy the returned token into a
    /// reply or a later tool argument. A direct call outside the executor has no store.
    public static func localValueReference(_ value: JSONValue) -> String? {
        ToolLocalValues.current?.insert(value)
    }
}

/// One store per run, shared by its concurrent tool calls. Values never cross turns.
final class ToolLocalValues: Sendable {
    @TaskLocal static var current: ToolLocalValues?

    struct Entry: Sendable {
        let value: JSONValue
        let text: String
    }

    private let entries = Locked<[String: Entry]>(wrappedValue: [:])

    var snapshot: [String: Entry] {
        entries.wrappedValue
    }

    func insert(_ value: JSONValue) -> String? {
        let text: String
        if case .string(let raw) = value {
            text = raw
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(value) else {
                return nil
            }
            text = String(decoding: data, as: UTF8.self)
        }
        return entries.mutate { entries in
            if let existing = entries.first(where: { item in
                item.value.text.utf8.elementsEqual(text.utf8) && item.value.value == value
            }) {
                return existing.key
            }
            guard entries.count < 512, text.utf8.count <= 128 * 1024 else {
                return nil
            }
            var key: String
            repeat {
                key = "{{v:" + UUID().uuidString.prefix(8) + "}}"
            } while entries[key] != nil
            entries[key] = Entry(value: value, text: text)
            return key
        }
    }
}

/// Only replace complete tokens issued by a tool. Never interpret the inserted data.
struct ToolValueRenderer {
    private let values: [String: ToolLocalValues.Entry]
    private var pending = ""
    private var remaining = 512 * 1024
    private(set) var invalid = false
    private(set) var changed = false

    init(_ store: ToolLocalValues) {
        values = store.snapshot
    }

    /// Keep only a possible unfinished token between provider deltas.
    mutating func render(_ text: String, final: Bool = true) -> String {
        guard !pending.isEmpty || text.contains("{") else {
            return text
        }
        var rest = (pending + text)[...]
        pending = ""
        var output = ""
        while let start = rest.firstIndex(of: "{") {
            output += rest[..<start]
            rest = rest[start...]
            let candidate = rest.prefix(14)
            if !final && candidate.count < 14 && ("{{v:".hasPrefix(candidate) || candidate.hasPrefix("{{v:")) {
                pending = String(candidate)
                return output
            }
            guard candidate.count == 14, candidate.hasPrefix("{{v:"), candidate.hasSuffix("}}"),
                  candidate.dropFirst(4).prefix(8).allSatisfy(\.isHexDigit) else {
                output.append(rest.removeFirst())
                continue
            }
            rest = rest.dropFirst(14)
            changed = true
            if let entry = values[String(candidate)], take(entry) {
                output += entry.text
            } else {
                invalid = true
                output += "[引用不可用，请重新读取]"
            }
        }
        return output + rest
    }

    private mutating func take(_ entry: ToolLocalValues.Entry) -> Bool {
        remaining -= entry.text.utf8.count
        return remaining >= 0
    }

    static func containsReference(_ value: JSONValue) -> Bool {
        switch value {
        case .string(let text):
            return text.contains("{{v:")
        case .array(let array):
            return array.contains(where: containsReference)
        case .object(let object):
            return object.values.contains(where: containsReference)
        default:
            return false
        }
    }

    /// Resolve before the execution gate, preflight, safety classification and consent.
    mutating func argument(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text):
            if let entry = values[text] {
                if !take(entry) {
                    invalid = true
                }
                return entry.value
            }
            return .string(render(text))
        case .array(let array):
            return .array(array.map { item in
                argument(item)
            })
        case .object(let object):
            return .object(object.mapValues { item in
                argument(item)
            })
        default:
            return value
        }
    }
}
