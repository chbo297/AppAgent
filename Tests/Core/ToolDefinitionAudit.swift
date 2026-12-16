import Foundation

/// Test-only audit of a Responses tool offer. Never include messages, credentials or prompt text in the report.
struct ToolDefinitionAudit: Codable, Equatable {
    let instructionBytes: Int
    let toolBytes: Int
    let sizes: [String: Int]
    let repeatedRules: [String]

    enum InvalidDefinition: Error {
        case missingOrDuplicateName
    }

    init(instructions: String, tools: [[String: Any]]) throws {
        func size(_ value: Any) throws -> Int {
            try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]).count
        }

        // Only flag whole repeated sentences. Short labels and reusable enum values are expected.
        func sentences(_ text: String) -> Set<String> {
            Set(text.components(separatedBy: CharacterSet(charactersIn: ".。；;\n")).compactMap { part in
                let normalized = part.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return normalized.count >= 20 ? normalized : nil
            })
        }

        func descriptions(_ schema: [String: Any]) -> Set<String> {
            var result = sentences(schema["description"] as? String ?? "")
            if let items = schema["items"] as? [String: Any] {
                result.formUnion(descriptions(items))
            }
            if let properties = schema["properties"] as? [String: [String: Any]] {
                for child in properties.values {
                    result.formUnion(descriptions(child))
                }
            }
            return result
        }

        var sizes: [String: Int] = [:]
        var repeated: [String] = []
        let system = sentences(instructions)
        for tool in tools {
            guard let name = tool["name"] as? String, !name.isEmpty, sizes[name] == nil else {
                throw InvalidDefinition.missingOrDuplicateName
            }
            sizes[name] = try size(tool)
            let purpose = sentences(tool["description"] as? String ?? "")
            let parameters = descriptions(tool["parameters"] as? [String: Any] ?? [:])
            if !system.isDisjoint(with: purpose) {
                repeated.append(name + "/system-description")
            }
            if !system.isDisjoint(with: parameters) {
                repeated.append(name + "/system-schema")
            }
            if !purpose.isDisjoint(with: parameters) {
                repeated.append(name + "/description-schema")
            }
        }
        instructionBytes = instructions.utf8.count
        toolBytes = try size(tools)
        self.sizes = sizes
        repeatedRules = repeated.sorted()
    }

    func changes(from previous: Self) -> [String] {
        let names = Set(sizes.keys).union(previous.sizes.keys)
        return names.sorted().compactMap { name in
            guard previous.sizes[name] != sizes[name] else {
                return nil
            }
            return "\(name) \(previous.sizes[name] ?? 0) -> \(sizes[name] ?? 0)"
        }
    }
}
