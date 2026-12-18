//
//  OpenAIChatCompletionsMapper.swift
//  AppAgent
//

import Foundation

/// Maps provider-agnostic types to and from the OpenAI Chat Completions wire format.
enum OpenAIChatCompletionsMapper {
    // nil 表示从未收到参数字段，空串是网关对无参调用的显式表示。
    typealias ActiveToolCall = (id: String, name: String, arguments: String?)

    // MARK: - Request

    static func toMessages(
        _ messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>]
    ) -> [[String: Any]] {
        var result: [[String: Any]] = []

        let systemText = SystemPrompt.joinedText(system)
        if !systemText.isEmpty {
            result.append(["role": "system", "content": systemText])
        }

        for message in messages {
            switch message.role {
            case .user:
                appendUserMessage(message, to: &result)
            case .assistant:
                appendAssistantMessage(message, to: &result)
            }
        }

        return result
    }

    static func toTools(_ segments: [ContentOrCacheControl<any ToolProtocol>]) -> [[String: Any]] {
        var tools: [[String: Any]] = []

        for segment in segments {
            if case .content(let tool) = segment {
                tools.append([
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": ToolSchemaMapper.inputSchema(tool.modelParameters)
                    ]
                ])
            }
        }

        return tools
    }

    private static func appendUserMessage(_ message: AIAgentMessage, to result: inout [[String: Any]]) {
        var textBuffer = ""
        // 用户附图时 content 必须是 parts 数组（text + image_url）；没有图就保持字符串形式。
        var imageParts: [[String: Any]] = []
        var toolImageParts: [[String: Any]] = []

        func appendText(_ text: String) {
            if !textBuffer.isEmpty {
                textBuffer += "\n\n"
            }
            textBuffer += text
        }

        for part in message.content {
            switch part {
            case .text(let text):
                textBuffer += text
            case .toolResult(let resultPart):
                // 同批 tool 消息必须连续，附图等全部结果写完再发送。
                var toolContent = resultPart.content
                if !resultPart.images.isEmpty {
                    toolContent += "\n[\(resultPart.images.count) image(s) attached after tool results]"
                }
                result.append([
                    "role": "tool",
                    "tool_call_id": resultPart.toolCallId,
                    "content": toolContent
                ])
                if !resultPart.images.isEmpty {
                    toolImageParts.append([
                        "type": "text",
                        "text": "Image(s) returned by tool call \(resultPart.toolCallId)."
                    ])
                    for image in resultPart.images {
                        toolImageParts.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(image.mediaType);base64,\(image.base64)"]
                        ])
                    }
                }
            case .toolUse:
                break
            case .hostContext(let payload):
                appendText(payload.modelText)
            case .attachment(let attachment):
                guard let image = attachment.image else {
                    // 后面紧跟的 `.text` 是直接拼接的，先补好段落分隔，免得文件描述和提问粘成一行。
                    appendText(attachment.modelText + "\n\n")
                    continue
                }
                if !textBuffer.isEmpty {
                    imageParts.append(["type": "text", "text": textBuffer])
                    textBuffer = ""
                }
                imageParts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:\(image.mediaType);base64,\(image.base64)"]
                ])
            }
        }

        if !toolImageParts.isEmpty {
            result.append(["role": "user", "content": toolImageParts])
        }
        if !imageParts.isEmpty {
            if !textBuffer.isEmpty {
                imageParts.append(["type": "text", "text": textBuffer])
            }
            result.append(["role": "user", "content": imageParts])
        } else if !textBuffer.isEmpty {
            result.append(["role": "user", "content": textBuffer])
        }
    }

    private static func appendAssistantMessage(_ message: AIAgentMessage, to result: inout [[String: Any]]) {
        let text = message.content.compactMap { part -> String? in
            if case .text(let text) = part { return text }
            return nil
        }.joined()

        let toolCalls = message.content.compactMap { part -> [String: Any]? in
            guard case .toolUse(let call) = part else { return nil }
            return [
                "id": call.id,
                "type": "function",
                "function": [
                    "name": call.name,
                    "arguments": ToolSchemaMapper.argumentsJSONString(call.arguments)
                ]
            ]
        }

        guard !text.isEmpty || !toolCalls.isEmpty else { return }

        var item: [String: Any] = ["role": "assistant"]
        item["content"] = text.isEmpty ? NSNull() : text
        if !toolCalls.isEmpty {
            item["tool_calls"] = toolCalls
        }
        result.append(item)
    }

    // MARK: - Response

    static func parseSSEEvent(
        _ sseEvent: SSEEvent,
        activeToolCalls: inout [Int: ActiveToolCall],
        usageOnly: Bool = false
    ) throws -> [ProviderStreamEvent] {
        let payload = sseEvent.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard payload != "[DONE]" else {
            // A proxy marker cannot confirm a complete tool-call response.
            activeToolCalls.removeAll()
            return []
        }

        guard let data = payload.data(using: .utf8),
              let chunk = try? JSONDecoder().decode(OpenAIStreamChunk.self, from: data) else {
            if !usageOnly, sseEvent.event != "ping", sseEvent.event != "heartbeat",
               !activeToolCalls.isEmpty || payload.contains("tool_calls") || payload.contains("function_call") {
                activeToolCalls.removeAll()
                throw ModelError.malformedToolCall("Chat Completions 工具分片解码失败")
            }
            return []
        }

        var events: [ProviderStreamEvent] = []

        if let usage = chunk.usage {
            StreamIdleGuard.Activity.current?.recordUsage(
                input: usage.promptTokens, output: usage.completionTokens,
                cached: usage.inputDetails?.cached, reasoning: usage.outputDetails?.reasoning
            )
            events.append(.usage(
                inputTokens: usage.promptTokens ?? 0,
                outputTokens: usage.completionTokens ?? 0
            ))
        }

        // 请求只取一个候选，不能把不同候选的同号工具分片拼在一起。
        guard !usageOnly, let choice = chunk.choices.first(where: {
            ($0.index ?? 0) == 0
        }) else {
            return events
        }
        let delta = choice.payload
        if let reasoning = delta?.reasoningContent ?? delta?.reasoning, !reasoning.isEmpty {
            events.append(.reasoningDelta(reasoning))
        }
        if let content = delta?.content, !content.isEmpty {
            events.append(.textDelta(content))
        }
        defer {
            if choice.finishReason != nil {
                activeToolCalls.removeAll()
            }
        }
        try accumulate(choice, into: &activeToolCalls)
        guard let finish = choice.finishReason?.lowercased() else {
            return events
        }
        switch finish {
        case "stop", "end_turn", "tool_calls", "function_call", "tool_use":
            let normalStop = finish == "stop" || finish == "end_turn"
            if normalStop && activeToolCalls.isEmpty {
                events.append(.done(stopReason: .endTurn))
                break
            }
            let calls = try flushToolCalls(activeToolCalls, allowGeneratedID: !normalStop)
            if calls.isEmpty {
                Logger.warning("OpenAIChatCompletions", "finish_reason=\(finish) 但没有解析到任何工具调用，chunk=\(payload.prefix(500))")
            } else if normalStop {
                Logger.warning("OpenAIChatCompletions", "finish_reason=\(finish)，按 \(calls.count) 个完整工具调用处理")
            }
            events.append(contentsOf: calls)
            events.append(.done(stopReason: .toolUse))
        case "length", "max_tokens":
            for index in activeToolCalls.keys.sorted() {
                if let call = activeToolCalls[index] {
                    events.append(.discardedToolCall(name: call.name))
                }
            }
            events.append(.done(stopReason: .maxTokens))
        case "stop_sequence":
            events.append(.done(stopReason: .stopSequence))
        default:
            events.append(.done(stopReason: .unknown))
        }
        return events
    }

    private static func accumulate(_ choice: OpenAIChoice, into calls: inout [Int: ActiveToolCall]) throws {
        var fragments = choice.payload?.toolCalls ?? []
        if let legacy = choice.payload?.functionCall {
            guard fragments.isEmpty else {
                throw ModelError.malformedToolCall("Chat Completions 混用了两种工具调用格式")
            }
            fragments = [OpenAIToolCallDelta(index: 0, id: "call_0", function: legacy)]
        }

        guard !fragments.isEmpty else {
            return
        }

        // 完整 message 可按数组位置编号。流式 delta 无索引时只接受单个 0 号调用。
        let positional = choice.delta == nil && calls.isEmpty && fragments.allSatisfy {
            $0.index == nil
        }
        let single = fragments.count == 1 && (calls.isEmpty || (calls.count == 1 && calls[0] != nil))
        var seen = Set<Int>()
        for (offset, fragment) in fragments.enumerated() {
            guard fragment.index != nil || positional || single else {
                throw ModelError.malformedToolCall("Chat Completions 并行工具分片缺少索引")
            }
            let index = fragment.index ?? offset
            guard index >= 0, seen.insert(index).inserted else {
                throw ModelError.malformedToolCall("Chat Completions 工具索引无效或重复")
            }

            // GLM 续传的空 id/name 不覆盖首片，非空字段必须一致。
            var active = calls.removeValue(forKey: index) ?? (id: "", name: "", arguments: nil)
            let id = nonEmpty(fragment.id) ?? active.id
            let name = nonEmpty(fragment.function?.name) ?? active.name
            guard active.id.isEmpty || active.id == id, active.name.isEmpty || active.name == name else {
                throw ModelError.malformedToolCall("Chat Completions 同一索引的工具 ID 或名称冲突")
            }
            active.id = id
            active.name = name
            if let arguments = fragment.function?.arguments {
                StreamIdleGuard.Activity.current?.receivedArguments(arguments)
                if active.arguments == nil {
                    active.arguments = ""
                }
                active.arguments?.append(arguments)
            }
            calls[index] = active
        }
    }

    /// 空字符串按「这一片没给这个字段」处理：流式续传分片里 `id` / `name` 经常是 `""`。
    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func flushToolCalls(
        _ calls: [Int: ActiveToolCall], allowGeneratedID: Bool
    ) throws -> [ProviderStreamEvent] {
        var ids = Set<String>()
        var events: [ProviderStreamEvent] = []
        for (index, call) in calls.sorted(by: { lhs, rhs in
            lhs.key < rhs.key
        }) {
            let id = call.id.isEmpty && allowGeneratedID ? "call_\(index)" : call.id
            guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ids.insert(id).inserted,
                  !call.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let arguments = call.arguments else {
                throw ModelError.malformedToolCall("Chat Completions 工具调用缺少 ID、名称、参数或 ID 重复")
            }
            events.append(.toolCall(AIAgentMessage.ToolCall(
                id: id, name: call.name, arguments: try decodeArguments(arguments)
            )))
        }
        return events
    }

    /// 无参工具（如 `screenshot`）经网关转成 Chat Completions 时 `arguments` 是 `""`，按空对象处理。
    private static func decodeArguments(_ raw: String) throws -> [String: JSONValue] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return [:]
        }
        guard let data = trimmed.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            throw ModelError.malformedToolCall("Chat Completions 工具参数不是完整的 JSON 对象")
        }
        return decoded
    }


}

private struct OpenAIStreamChunk: Decodable {
    let choices: [OpenAIChoice]
    let usage: OpenAIUsage?
}

private struct OpenAIChoice: Decodable {
    let index: Int?
    let delta: OpenAIDelta?
    /// 有些 OpenAI 兼容端点在**流式**分片里用 `message` 而不是 `delta`（非标准，但确实存在）。
    /// `delta` 以前是非 Optional，这类分片会整块解码失败被静默丢掉 —— 模型带着
    /// `finish_reason: "tool_calls"` 回来、我们却一个调用都没解析到，就是这么来的。
    let message: OpenAIDelta?
    let finishReason: String?

    /// 这一片真正承载内容的那个字段。
    var payload: OpenAIDelta? { delta ?? message }

    enum CodingKeys: String, CodingKey {
        case index, delta, message
        case finishReason = "finish_reason"
    }
}

private struct OpenAIDelta: Decodable {
    let content: String?
    let toolCalls: [OpenAIToolCallDelta]?
    /// 老式单函数调用。新端点都用 `tool_calls`，但兼容层里仍有发这个的。
    let functionCall: OpenAIFunctionDelta?
    /// 推理模型的思考增量：DeepSeek 及部分 OpenAI 兼容网关用 `reasoning_content`，部分网关用 `reasoning`。
    let reasoningContent: String?
    let reasoning: String?

    enum CodingKeys: String, CodingKey {
        case content, reasoning
        case toolCalls = "tool_calls"
        case functionCall = "function_call"
        case reasoningContent = "reasoning_content"
    }
}

private struct OpenAIToolCallDelta: Decodable {
    let index: Int?
    let id: String?
    let function: OpenAIFunctionDelta?
}

private struct OpenAIFunctionDelta: Decodable {
    let name: String?
    let arguments: String?
}

private struct OpenAIUsage: Decodable {
    let promptTokens: Int?
    let completionTokens: Int?
    let inputDetails: OpenAITokenDetails?
    let outputDetails: OpenAITokenDetails?

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case inputDetails = "prompt_tokens_details"
        case outputDetails = "completion_tokens_details"
    }
}
