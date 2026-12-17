//
//  OpenAIResponsesMapper.swift
//  AppAgent
//

import Foundation

/// Maps provider-agnostic types to and from the OpenAI Responses API wire format
/// (`POST /v1/responses`). Unlike Chat Completions, the Responses API uses a typed
/// `input` array (`input_text` / `output_text` / `function_call` / `function_call_output`),
/// a leading `developer` message and optional request `instructions`, flat `function` tools, and a
/// typed streaming event protocol (`response.output_text.delta`, `response.function_call_arguments.delta`,
/// `response.completed`, …) instead of chat-completions choices/deltas.
///
/// Tool-call accumulation reuses `OpenAIChatCompletionsMapper.ActiveToolCall`
/// (`(id, name, arguments)`) keyed by `output_index`, so the provider can thread the same
/// accumulator dictionary through `parseProviderSSEEvent`.
enum OpenAIResponsesMapper {

    // MARK: - Request

    /// Standard Responses separates reusable guidance from request-local content.
    /// Explicit-cache gateways instead require all marked blocks in developer input.
    static func promptFields(
        system: [ContentOrCacheControl<SystemPrompt>],
        messages: [AIAgentMessage],
        explicitCaching: Bool
    ) -> [String: Any] {
        var fields: [String: Any] = [:]
        var input: [[String: Any]] = []
        if explicitCaching {
            input = explicitSystemInput(system)
            fields["prompt_cache_options"] = ["mode": "explicit"]
        } else {
            var shared: [String] = []
            var current: [String] = []
            for part in system {
                guard case .content(let prompt) = part, !prompt.text.isEmpty else {
                    continue
                }
                switch prompt.kind {
                case .sharedRules:
                    shared.append(prompt.text)
                case .memory, .turnRules:
                    current.append(prompt.text)
                }
            }
            if !shared.isEmpty {
                input.append(["role": "developer", "content": shared.joined(separator: "\n\n")])
            }
            if !current.isEmpty {
                fields["instructions"] = current.joined(separator: "\n\n")
            }
        }
        fields["input"] = toInput(messages, prefix: input)
        return fields
    }

    private static func explicitSystemInput(_ system: [ContentOrCacheControl<SystemPrompt>]) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        for segment in system {
            switch segment {
            case .content(let prompt):
                blocks.append(["type": "input_text", "text": prompt.text])
            case .cacheControl:
                if let last = blocks.indices.last {
                    blocks[last]["prompt_cache_breakpoint"] = ["mode": "explicit"]
                }
            }
        }
        return blocks.isEmpty ? [] : [["role": "developer", "content": blocks]]
    }

    static func toInput(_ messages: [AIAgentMessage], prefix: [[String: Any]] = []) -> [[String: Any]] {
        var result = prefix
        result.reserveCapacity(prefix.count + messages.count)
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
                    "name": tool.name,
                    "description": tool.description,
                    "strict": false, // Responses otherwise promotes optional fields to required.
                    "parameters": ToolSchemaMapper.inputSchema(tool.modelParameters)
                ])
            }
        }
        return tools
    }

    private static func appendUserMessage(_ message: AIAgentMessage, to result: inout [[String: Any]]) {
        var content: [[String: Any]] = []

        func flushContent() {
            guard !content.isEmpty else { return }
            result.append(["role": "user", "content": content])
            content = []
        }

        for part in message.content {
            switch part {
            case .text(let text):
                content.append(["type": "input_text", "text": text])
            case .toolResult(let resultPart):
                // function_call_output is a top-level input item, not nested in a role message.
                flushContent()
                var output = resultPart.content
                if !resultPart.images.isEmpty {
                    output += "\n[\(resultPart.images.count) image(s) attached in the next input item]"
                }
                result.append([
                    "type": "function_call_output",
                    "call_id": resultPart.toolCallId,
                    "output": output
                ])
                // `function_call_output.output` 也只吃字符串，所以图片跟在后面一条
                // user message 里，用 Responses API 的 input_image。
                if !resultPart.images.isEmpty {
                    var parts: [[String: Any]] = [[
                        "type": "input_text",
                        "text": "Image(s) returned by tool call \(resultPart.toolCallId)."
                    ]]
                    for image in resultPart.images {
                        parts.append([
                            "type": "input_image",
                            "image_url": "data:\(image.mediaType);base64,\(image.base64)"
                        ])
                    }
                    result.append(["role": "user", "content": parts])
                }
            case .toolUse:
                break
            case .hostContext(let payload):
                content.append([
                    "type": "input_text",
                    "text": payload.modelText
                ])
            case .attachment(let attachment):
                if let image = attachment.image {
                    content.append([
                        "type": "input_image",
                        "image_url": "data:\(image.mediaType);base64,\(image.base64)"
                    ])
                } else {
                    content.append([
                        "type": "input_text",
                        "text": attachment.modelText
                    ])
                }
            }
        }

        flushContent()
    }

    private static func appendAssistantMessage(_ message: AIAgentMessage, to result: inout [[String: Any]]) {
        let textContent = message.content.compactMap { part -> [String: Any]? in
            guard case .text(let text) = part, !text.isEmpty else { return nil }
            return ["type": "output_text", "text": text]
        }
        if !textContent.isEmpty {
            result.append(["role": "assistant", "content": textContent])
        }

        for part in message.content {
            guard case .toolUse(let call) = part else { continue }
            result.append([
                "type": "function_call",
                "call_id": call.id,
                "name": call.name,
                "arguments": ToolSchemaMapper.argumentsJSONString(call.arguments)
            ])
        }
    }

    // MARK: - Response

    /// Parse one Responses-API SSE event. Tool-call state is keyed by `output_index` and
    /// reuses the Chat Completions `ActiveToolCall` tuple so the provider can share one
    /// accumulator across protocols.
    static func parseSSEEvent(
        _ sseEvent: SSEEvent,
        activeToolCalls: inout [Int: OpenAIChatCompletionsMapper.ActiveToolCall],
        usageOnly: Bool = false
    ) throws -> [ProviderStreamEvent] {
        let payload = sseEvent.data.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = parseProviderErrorPayload(payload, eventType: sseEvent.event) {
            activeToolCalls.removeAll()
            throw error
        }
        // 代理的 [DONE] 不能替代 response.completed，也不能提交尚未完成的工具调用。
        guard payload != "[DONE]" else {
            activeToolCalls.removeAll()
            return []
        }

        guard let data = payload.data(using: .utf8),
              let event = try? JSONDecoder().decode(ResponsesStreamEvent.self, from: data) else {
            if usageOnly { return [] }
            let type = (try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])?["type"] as? String
            switch type ?? sseEvent.event {
            case "response.output_item.added", "response.output_item.done", "response.function_call_arguments.delta",
                 "response.function_call_arguments.done", "response.completed", "response.incomplete", "response.output_text.delta":
                activeToolCalls.removeAll()
                throw ModelError.decodingError("无法解析 Responses 事件 \(type ?? sseEvent.event)")
            default:
                return []
            }
        }

        guard !usageOnly || event.type == "response.completed" || event.type == "response.incomplete" else { return [] }
        switch event.type {
        case "response.queued", "response.in_progress":
            StreamIdleGuard.Activity.current?.receivedSignal(heartbeat: false)

        case "response.reasoning_summary_text.delta":
            if event.delta?.isEmpty == false {
                StreamIdleGuard.Activity.current?.receivedSignal(heartbeat: false)
            }

        case "response.output_text.delta":
            if let delta = event.delta, !delta.isEmpty {
                return [.textDelta(delta)]
            }

        case "response.output_item.added", "response.output_item.done":
            if let item = event.item, item.type == "function_call" {
                guard let index = event.outputIndex else {
                    throw ModelError.malformedToolCall("Responses 工具调用缺少 output_index")
                }
                let hadArguments = activeToolCalls[index]?.arguments.isEmpty == false
                try store(item, at: index, in: &activeToolCalls)

                // 有些响应直接给出完整参数。只记首次进展，工具仍等 response.completed 后执行。
                if !hadArguments, let arguments = item.arguments {
                    StreamIdleGuard.Activity.current?.receivedArguments(arguments)
                }
            }

        case "response.function_call_arguments.delta", "response.function_call_arguments.done":
            guard let index = event.outputIndex else {
                throw ModelError.malformedToolCall("Responses 工具参数缺少 output_index")
            }
            var call = activeToolCalls[index] ?? (id: "", name: "", arguments: "")
            if event.type == "response.function_call_arguments.done" {
                guard let arguments = event.arguments else {
                    throw ModelError.malformedToolCall("Responses 最终参数缺少 arguments")
                }
                if call.arguments.isEmpty {
                    StreamIdleGuard.Activity.current?.receivedArguments(arguments)
                }
                call.arguments = arguments
            } else if let delta = event.delta {
                StreamIdleGuard.Activity.current?.receivedArguments(delta)
                call.arguments += delta
            }
            activeToolCalls[index] = call

        case "response.completed", "response.incomplete":
            var events: [ProviderStreamEvent] = []
            if let usage = event.response?.usage {
                StreamIdleGuard.Activity.current?.recordUsage(
                    input: usage.inputTokens, output: usage.outputTokens,
                    cached: usage.inputDetails?.cached, reasoning: usage.outputDetails?.reasoning,
                    cacheWrite: usage.inputDetails?.cacheWrite, longWrite: usage.inputDetails?.longWrite
                )
                events.append(.usage(
                    inputTokens: usage.inputTokens ?? 0,
                    outputTokens: usage.outputTokens ?? 0
                ))
            }
            guard !usageOnly else { return events }
            if event.type == "response.incomplete" {
                let reason = event.response?.incompleteDetails?.reason
                let names = activeToolCalls.keys.sorted().compactMap { activeToolCalls[$0]?.name }
                activeToolCalls.removeAll()
                // 撞到输出上限：工具调用可能只写了一半，一律不执行，交给上层续写（模型会重发）。
                guard reason == "max_output_tokens" else {
                    throw ModelError.upstreamError(
                        type: "response.incomplete", code: reason,
                        message: "模型响应未完成，未执行本次工具调用。"
                    )
                }
                events.append(contentsOf: names.map { ProviderStreamEvent.discardedToolCall(name: $0) })
                events.append(.done(stopReason: .maxTokens))
            } else {
                if let output = event.response?.output {
                    activeToolCalls.removeAll()
                    for (index, item) in output.enumerated() where item.type == "function_call" {
                        guard item.arguments != nil else {
                            throw ModelError.malformedToolCall("Responses 最终工具调用缺少 arguments")
                        }
                        try store(item, at: index, in: &activeToolCalls)
                    }
                }
                let hadToolCalls = !activeToolCalls.isEmpty
                events.append(contentsOf: try flushToolCalls(&activeToolCalls))
                events.append(.done(stopReason: hadToolCalls ? .toolUse : .endTurn))
            }
            return events

        default:
            return []
        }

        return []
    }

    private static func store(
        _ item: ResponsesOutputItem, at index: Int,
        in calls: inout [Int: OpenAIChatCompletionsMapper.ActiveToolCall]
    ) throws {
        let previous = calls[index]
        if let previous, !previous.id.isEmpty, let id = item.callId, previous.id != id {
            throw ModelError.malformedToolCall("Responses 同一 output_index 的 call_id 冲突")
        }
        calls[index] = (id: item.callId ?? previous?.id ?? "",
                        name: item.name ?? previous?.name ?? "",
                        arguments: item.arguments ?? previous?.arguments ?? "")
    }

    private static func flushToolCalls(
        _ activeToolCalls: inout [Int: OpenAIChatCompletionsMapper.ActiveToolCall]
    ) throws -> [ProviderStreamEvent] {
        defer {
            activeToolCalls.removeAll()
        }
        var callIDs = Set<String>()
        return try activeToolCalls
            .sorted { $0.key < $1.key }
            .map { _, toolCall -> ProviderStreamEvent in
                guard !toolCall.name.isEmpty, !toolCall.id.isEmpty else {
                    throw ModelError.malformedToolCall("Responses 工具调用缺少名称或 call_id")
                }
                guard callIDs.insert(toolCall.id).inserted else {
                    throw ModelError.malformedToolCall("Responses 重复的 call_id")
                }
                return .toolCall(AIAgentMessage.ToolCall(
                    id: toolCall.id,
                    name: toolCall.name,
                    arguments: try decodeArguments(toolCall.arguments)
                ))
            }
    }

    /// 无参工具的 `arguments` 可能是 `""`，按空对象处理。
    private static func decodeArguments(_ raw: String) throws -> [String: JSONValue] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return [:]
        }
        guard let data = trimmed.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            throw ModelError.malformedToolCall("Responses 工具参数不是完整的 JSON 对象")
        }
        return decoded
    }


}

// MARK: - Streaming event decoding

private struct ResponsesStreamEvent: Decodable {
    let type: String
    let delta: String?
    let arguments: String?
    let outputIndex: Int?
    let item: ResponsesOutputItem?
    let response: ResponsesResponseObject?

    enum CodingKeys: String, CodingKey {
        case type
        case delta
        case arguments
        case outputIndex = "output_index"
        case item
        case response
    }
}

private struct ResponsesOutputItem: Decodable {
    let type: String?
    let callId: String?
    let name: String?
    let arguments: String?

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        type = try fields.decodeIfPresent(String.self, forKey: .type)
        guard type == "function_call" else {
            callId = nil
            name = nil
            arguments = nil
            return
        }
        callId = try fields.decodeIfPresent(String.self, forKey: .callId)
        name = try fields.decodeIfPresent(String.self, forKey: .name)
        arguments = try fields.decodeIfPresent(String.self, forKey: .arguments)
    }

    enum CodingKeys: String, CodingKey {
        case type
        case callId = "call_id"
        case name
        case arguments
    }
}

private struct ResponsesResponseObject: Decodable {
    let status: String?
    let output: [ResponsesOutputItem]?
    let usage: ResponsesUsage?
    let incompleteDetails: ResponsesIncompleteDetails?

    enum CodingKeys: String, CodingKey {
        case status
        case output
        case usage
        case incompleteDetails = "incomplete_details"
    }
}

/// Optional diagnostics from compatible providers must never invalidate a usable response.
struct OpenAITokenDetails: Decodable {
    let cacheWrite: Int?
    let longWrite: Int?
    let cached: Int?
    let reasoning: Int?

    private enum CodingKeys: String, CodingKey {
        case cacheWrite = "cache_write_tokens"
        case writeDetails = "cache_write_tokens_details"
        case cached = "cached_tokens"
        case reasoning = "reasoning_tokens"
    }

    init(from decoder: Decoder) throws {
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        cacheWrite = try? values?.decode(Int.self, forKey: .cacheWrite)
        let details = try? values?.decode([String: Int].self, forKey: .writeDetails)
        longWrite = details?["ttl_12h_tokens"]
        cached = try? values?.decode(Int.self, forKey: .cached)
        reasoning = try? values?.decode(Int.self, forKey: .reasoning)
    }
}

private struct ResponsesUsage: Decodable {
    let inputTokens: Int?
    let outputTokens: Int?
    let inputDetails: OpenAITokenDetails?
    let outputDetails: OpenAITokenDetails?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case inputDetails = "input_tokens_details"
        case outputDetails = "output_tokens_details"
    }
}

private struct ResponsesIncompleteDetails: Decodable {
    let reason: String?
}

/// Decoded SSE data only. Unknown event names and payloads must never become metric labels.
struct ResponsesStreamMetrics {
    private struct Total {
        var count = 0
        var bytes = 0
    }

    private var totals: [String: Total] = [:]

    mutating func record(_ event: SSEEvent) {
        let key: String
        switch event.event {
        case "response.created":
            key = "created"
        case "response.in_progress":
            key = "inProgress"
        case "response.queued":
            key = "queued"
        case "response.completed", "response.incomplete", "response.failed":
            key = "terminal"
        case "response.function_call_arguments.delta":
            key = "arguments"
        case "response.output_text.delta":
            key = "text"
        default:
            key = "other"
        }
        totals[key, default: Total()].count += 1
        totals[key, default: Total()].bytes += event.data.utf8.count
    }

    var summary: String {
        totals.keys.sorted().map { key in
            let total = totals[key, default: Total()]
            return "\(key)Count=\(total.count) \(key)Bytes=\(total.bytes)"
        }.joined(separator: " ")
    }
}
