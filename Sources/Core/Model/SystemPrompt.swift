//
//  SystemPrompt.swift
//  AppAgent
//

import Foundation

/// One application-supplied segment. Host observations and user input belong in messages.
public struct SystemPrompt: Sendable {
    public enum Kind: Sendable {
        /// Agent and host definitions and rules for the tools currently offered.
        case sharedRules

        /// Runtime and session guidance evaluated for this request.
        case turnRules

        /// Fenced background from MemoryStore, never an active request.
        case memory
    }

    public let kind: Kind
    public var text: String

    /// Session additions are scoped to the current request by default.
    public init(_ text: String) {
        self.init(text, kind: .turnRules)
    }

    public init(_ text: String, kind: Kind) {
        self.text = text
        self.kind = kind
    }

    /// Full ordered text for single-message protocols and prompt audits.
    static func joinedText(_ parts: [ContentOrCacheControl<SystemPrompt>]) -> String {
        parts.compactMap { part -> String? in
            guard case .content(let prompt) = part else {
                return nil
            }
            return prompt.text
        }.joined(separator: "\n\n")
    }
}
