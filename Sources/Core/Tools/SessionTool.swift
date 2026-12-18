//
//  SessionTool.swift
//  AppAgent
//

import Foundation

/// Unified session discovery, search, and lifecycle tool.
///
/// The model sees one session capability. Internally the read/search and lifecycle
/// implementations remain separate so persistence and UI mutation rules stay local.
public struct SessionTool: SessionUIBoundTool {
    public func usesSessionUI(arguments: [String: JSONValue]) -> Bool {
        arguments["op"]?.stringValue == "switch"
    }

    public let name = "session"
    public let description = """
        Manage conversations and chat_panel. read_image retrieves past images. models reports model, protocol and sanitized URLs.
        """
    public let parameters = Tool.Schema(
        properties: [
            "op": .string(enumValues: [
                    "search", "list", "read", "read_image", "create", "switch", "set_model", "models",
                    "rename", "archive", "list_archived", "restore_archived", "merge", "chat_panel"
                ],
                defaultValue: .string("list")
            ),
            "attachment_id": .string(description: "read_image upload ID."),
            "screenshot_id": .string(description: "read_image historical screenshot ID."),
            "query": .string(),
            "session_id": .string(),
            "title": .string(description: "Create or rename."),
            "model": .string(description: "providerName/modelId"),
            "source_session_ids": .array(
                description: "Merge at least two.",
                items: .string()
            ),
            "offset": .integer(description: "Message or image index.", minimum: 0),
            "message_byte_offset": .integer(
                description: "Resume fragmented UTF-8 message.",
                minimum: 0
            ),
            "limit": .integer(
                description: "Search uses 1–10, default 5.",
                minimum: 1,
                maximum: 500,
                defaultValue: .number(50)
            ),
            "state": .string(
                description: "chat_panel only.",
                enumValues: SessionChatPanel.allCases.map(\.rawValue)
            )
        ],
        required: []
    )
    public let group = ToolGroups.session
    public let safetyLevel: Tool.SafetyLevel = .safe
    public let outputMaxBytes: Int? = 64 * 1024

    public init() {}

    public func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel {
        switch arguments["op"]?.stringValue ?? "list" {
        case "search", "list", "read", "read_image", "models", "list_archived":
            return .safe
        case "create", "rename", "switch", "set_model", "merge", "restore_archived", "chat_panel", "archive":
            return .moderate
        default:
            return .sensitive
        }
    }

    public func execute(
        arguments: [String: JSONValue],
        session: AISession
    ) async throws -> Tool.Output {
        let op = arguments["op"]?.stringValue ?? "list"
        if op == "read_image" {
            return try readImage(arguments: arguments, session: session)
        }
        if op == "search" {
            var searchArguments = arguments
            searchArguments.removeValue(forKey: "op")
            return try await SessionSearchExecutor().execute(
                arguments: searchArguments,
                session: session
            )
        }
        if op == "chat_panel" {
            var panelArguments = arguments
            panelArguments.removeValue(forKey: "op")
            return try await SessionChatPanelExecutor().execute(
                arguments: panelArguments,
                session: session
            )
        }
        var manageArguments = arguments
        if op == "list" {
            manageArguments["op"] = .string("list")
        }
        return try await SessionLifecycleExecutor(tool: self).execute(
            arguments: manageArguments,
            session: session
        )
    }
}

private extension SessionTool {

    func readImage(arguments: [String: JSONValue], session: AISession) throws -> Tool.Output {
        if let target = arguments["session_id"], target.stringValue != session.id {
            return .error("read_image only reads images in the current session.")
        }
        let messages = session.messages
        if let requested = arguments["screenshot_id"] {
            guard arguments["attachment_id"] == nil, let id = requested.stringValue, !id.isEmpty else {
                return .error("Provide one nonempty screenshot_id or attachment_id.")
            }
            guard let capture = SessionScreenshots(messages).byID[id],
                  let data = Data(base64Encoded: capture.image.base64), !data.isEmpty else {
                return .error("Screenshot unavailable in this session. Omit IDs to list saved images.")
            }
            var output = Tool.ImageOutput(
                data: data, mediaType: capture.image.mediaType,
                caption: "Historical screenshot \(id), captured at Unix time \(capture.date.timeIntervalSince1970). It shows the screen at that time."
            )
            output.sourceScreenshotID = id
            return .image(output)
        }
        if let requested = arguments["attachment_id"] {
            guard let id = requested.stringValue, !id.isEmpty else {
                return .error("attachment_id must be a nonempty string.")
            }
            guard let attachment = messages.userImage(id: id) else {
                return .error("Unknown image attachment_id in this session. Omit attachment_id to list images.")
            }
            guard let image = attachment.image, let data = Data(base64Encoded: image.base64), !data.isEmpty else {
                return .error("The saved image data for this attachment is unreadable.")
            }
            var output = Tool.ImageOutput(
                data: data,
                mediaType: image.mediaType,
                caption: "Session image \(id): \(attachment.name)"
            )
            output.sourceAttachmentID = id
            return .image(output)
        }

        let offset = try SessionToolAccess.integer(arguments, "offset", default: 0, clamp: 0...Int.max)
        let limit = try SessionToolAccess.integer(arguments, "limit", default: 50, clamp: 1...100)
        var index = 0
        var images: [JSONValue] = []
        for message in messages where message.isGenuineUserInput {
            for attachment in message.attachments where attachment.kind == .image {
                if images.count == limit {
                    return .json(.object(["images": .array(images), "next_offset": .number(Double(index))]))
                }
                index += 1
                guard index > offset else {
                    continue
                }
                images.append(.object([
                    "attachment_id": .string(attachment.id),
                    "name": .string(attachment.name),
                    "turn": message.turnID.map { turn in
                        .number(Double(turn))
                    } ?? .null
                ]))
            }
        }
        for capture in SessionScreenshots(messages).ordered {
            if images.count == limit {
                return .json(.object(["images": .array(images), "next_offset": .number(Double(index))]))
            }
            index += 1
            guard index > offset else {
                continue
            }
            images.append(.object([
                "screenshot_id": .string(capture.id),
                "name": .string("Historical screenshot"),
                "turn": capture.turnID.map {
                    .number(Double($0))
                } ?? .null,
                "captured_at_unix": .number(capture.date.timeIntervalSince1970)
            ]))
        }
        return .json(.object(["images": .array(images), "next_offset": .null]))
    }
}
