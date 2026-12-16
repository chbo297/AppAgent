import Foundation

/// Fixed host-app definition, captured by each session's agent mask.
/// Runtime state and dynamic rules belong to context, not this value.
public struct HostAppProfile: Sendable, Equatable {
    public var name: String
    public var summary: String
    public var definition: String

    public init(name: String = "", summary: String = "", definition: String = "") {
        self.name = name
        self.summary = summary
        self.definition = definition
    }

    /// Default App definition, resolved once when the Agent is created.
    public static func fromBundle(_ bundle: Bundle = .main) -> HostAppProfile {
        HostAppProfile(name: resolveName(
            bundleDisplayName: bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
            bundleName: bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
        ))
    }

    static func resolveName(bundleDisplayName: String?, bundleName: String?) -> String {
        [bundleDisplayName, bundleName].compactMap { candidate in
            candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.first { candidate in
            !candidate.isEmpty
        } ?? "宿主应用"
    }

    /// The sole assembly of the host definition; never copied into prompt builders.
    public var systemPrompt: SystemPrompt? {
        var parts: [String] = []
        if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("Name: \(name)")
        }
        if !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(summary)
        }
        if !definition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(definition)
        }
        guard !parts.isEmpty else {
            return nil
        }
        return SystemPrompt("# Host App\n" + parts.joined(separator: "\n\n"), kind: .sharedRules)
    }
}
