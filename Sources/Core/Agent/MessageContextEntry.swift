//
//  MessageContextEntry.swift
//  AppAgent
//

import Foundation

/// A factual entry in an agent, session, or runtime scope of a hidden Context JSON frame.
/// Frames do not rewrite user input or open a turn; an empty scope clears its prior facts.
/// See docs/Context.md for request ordering and successful-delivery semantics.
public struct MessageContextEntry: Sendable, Codable, Equatable {
    /// The label for this context entry (e.g., "Current time", "User location").
    public let label: String
    /// The value of this context entry (e.g., "2026-04-11T14:30:00.000Z").
    public let value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}
