//
//  SSEParser.swift
//  AppAgent
//

import Foundation

public struct SSEEvent: Sendable {
    public let event: String
    public let data: String

    public init(event: String, data: String) {
        self.event = event
        self.data = data
    }
}

/// Preserve blank SSE delimiters, including across CRLF and UTF-8 byte boundaries.
struct SSELineBuffer {
    private var bytes: [UInt8] = []
    private var afterCR = false
    private var firstLine = true

    mutating func append(_ byte: UInt8) -> String? {
        if afterCR {
            afterCR = false
            if byte == 10 {
                return nil
            }
        }
        guard byte == 10 || byte == 13 else {
            bytes.append(byte)
            return nil
        }
        afterCR = byte == 13
        return takeLine()
    }

    mutating func finish() -> String? {
        bytes.isEmpty ? nil : takeLine()
    }

    private mutating func takeLine() -> String {
        let start = firstLine && bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        let line = String(decoding: bytes.dropFirst(start), as: UTF8.self)
        bytes.removeAll(keepingCapacity: true)
        firstLine = false
        return line
    }
}

public struct SSEParser {
    private var event = ""
    private var data: [String] = []

    public init() {}

    public mutating func processLine(_ line: String) -> SSEEvent? {
        guard !line.isEmpty else {
            return flush()
        }
        // A combining mark can form a single Character with the colon or separator space.
        let scalars = line.unicodeScalars
        let fields = scalars.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let value = fields.count == 2 ? fields[1] : scalars.prefix(0)
        let text = value.first == " " ? value.dropFirst() : value
        switch String(fields[0]) {
        case "event":
            event = String(text)
        case "data":
            data.append(String(text))
        default:
            break
        }
        return nil
    }

    public mutating func flush() -> SSEEvent? {
        defer {
            event = ""
            data.removeAll(keepingCapacity: true)
        }
        guard !data.isEmpty else {
            return nil
        }
        return SSEEvent(event: event, data: data.joined(separator: "\n"))
    }
}
