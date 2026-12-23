//
//  AnthropicMapper.swift
//  AppAgent
//

import Foundation

/// Maps between provider-agnostic types and Anthropic wire format.
enum AnthropicMapper {

    // MARK: - Messages: Agnostic → Anthropic

    static func toAnthropicMessages(_ messages: [AIAgentMessage]) -> [AnthropicMessage] {
        var result: [AnthropicMessage] = []
        for message in messages {
            let role = message.role == .user ? "user" : "assistant"
            let messageBlocks = message.content.map(toAnthropicBlock)
            guard !messageBlocks.isEmpty else {
                continue
            }

            if let lastIndex = result.indices.last,
               result[lastIndex].role == role {
                let previousBlocks = Self.blocks(from: result[lastIndex].content)
                result[lastIndex] = AnthropicMessage(
                    role: role,
                    content: .blocks(previousBlocks + messageBlocks)
                )
            } else if messageBlocks.count == 1,
                      case .text(let textBlock) = messageBlocks[0] {
                result.append(
                    AnthropicMessage(
                        role: role,
                        content: .text(textBlock.text)
                    )
                )
            } else {
                result.append(
                    AnthropicMessage(
                        role: role,
                        content: .blocks(messageBlocks)
                    )
                )
            }
        }
        return result
    }

    private static func blocks(
        from content: AnthropicMessageContent
    ) -> [AnthropicContentBlock] {
        switch content {
        case .text(let text):
            return [.text(AnthropicTextBlock(text: text))]
        case .blocks(let blocks):
            return blocks
        }
    }

    private static func toAnthropicBlock(_ part: AIAgentMessage.Content) -> AnthropicContentBlock {
        switch part {
        case .text(let s):
            return .text(AnthropicTextBlock(text: s))
        case .toolUse(let call):
            return .toolUse(AnthropicToolUseBlock(id: call.id, name: call.name, input: call.arguments))
        case .toolResult(let result):
            return .toolResult(AnthropicToolResultBlock(
                toolUseId: result.toolCallId,
                content: result.content,
                images: result.images.map {
                    AnthropicImageBlock(base64: $0.base64, mediaType: $0.mediaType)
                }
            ))
        case .hostContext(let payload):
            return .text(AnthropicTextBlock(text: payload.modelText))
        case .attachment(let attachment):
            guard let image = attachment.image else {
                return .text(AnthropicTextBlock(text: attachment.modelText))
            }
            return .image(AnthropicImageBlock(base64: image.base64, mediaType: image.mediaType))
        }
    }

    // MARK: - System Prompt: ContentOrCacheControl → Anthropic JSON

    /// Convert system prompt segments to Anthropic system array format.
    /// Each .content becomes a { type: "text", text: "..." } block.
    /// A .cacheControl attaches cache_control to the preceding block.
    static func toAnthropicSystem(_ segments: [ContentOrCacheControl<SystemPrompt>]) -> [[String: Any]] {
        var blocks: [[String: Any]] = []

        for segment in segments {
            switch segment {
            case .content(let prompt):
                blocks.append(["type": "text", "text": prompt.text])

            case .cacheControl:
                if !blocks.isEmpty {
                    blocks[blocks.count - 1]["cache_control"] = ["type": "ephemeral"]
                }
            }
        }

        return blocks
    }

    // MARK: - Tools: ContentOrCacheControl → Anthropic JSON

    /// Reserve one breakpoint for growing messages, one for tools, and up to two for system.
    static func applyCacheBreakpoints(
        system: inout [[String: Any]], tools: inout [[String: Any]], messages: inout [[String: Any]]
    ) {
        for index in tools.indices where index != tools.indices.last {
            tools[index].removeValue(forKey: "cache_control")
        }
        let marked = system.indices.filter { index in
            system[index]["cache_control"] != nil
        }
        for index in marked.dropFirst(2) {
            system[index].removeValue(forKey: "cache_control")
        }
        guard let index = messages.indices.last else {
            return
        }
        if let text = messages[index]["content"] as? String {
            messages[index]["content"] = [["type": "text", "text": text,
                                             "cache_control": ["type": "ephemeral"]]]
        } else if var blocks = messages[index]["content"] as? [[String: Any]], let last = blocks.indices.last {
            blocks[last]["cache_control"] = ["type": "ephemeral"]
            messages[index]["content"] = blocks
        }
    }

    /// Convert tool segments to Anthropic tools array format.
    /// Each .content(Tool) becomes a tool definition dict.
    /// A .cacheControl attaches cache_control to the preceding tool.
    static func toAnthropicTools(_ segments: [ContentOrCacheControl<any ToolProtocol>]) -> [[String: Any]] {
        var tools: [[String: Any]] = []

        for segment in segments {
            switch segment {
            case .content(let tool):
                let toolDict: [String: Any] = [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": ToolSchemaMapper.inputSchema(tool.modelParameters)
                ]
                tools.append(toolDict)

            case .cacheControl:
                if !tools.isEmpty {
                    tools[tools.count - 1]["cache_control"] = ["type": "ephemeral"]
                }
            }
        }

        return tools
    }

    // MARK: - SSE Events → Provider Events

    struct StreamState {
        var inputTokens: Int?
        var activeToolCalls: [Int: (id: String, name: String, jsonAccumulator: String)] = [:]
        // Server tools run upstream. Track block boundaries without retaining their inputs.
        var serverToolIndices: Set<Int> = []
        var completedIDs: [Int: String] = [:]
    }

    static func parseSSEEvent(
        _ sseEvent: SSEEvent,
        state: inout StreamState,
        usageOnly: Bool = false
    ) throws -> [ProviderStreamEvent] {
        guard !usageOnly || sseEvent.event == "message_delta" else { return [] }
        let decoder = JSONDecoder()

        guard let data = sseEvent.data.data(using: .utf8) else { return [] }

        switch sseEvent.event {
        case "message_start":
            guard let parsed = try? decoder.decode(SSEMessageStart.self, from: data) else {
                return []
            }
            if let input = parsed.message.usage?.inputTokens {
                state.inputTokens = input
            }
            return []

        case "content_block_start":
            guard let parsed = try? decoder.decode(SSEContentBlockStart.self, from: data) else {
                if !state.activeToolCalls.isEmpty || sseEvent.data.contains("tool_use") {
                    throw ModelError.malformedToolCall("Anthropic 内容块起始分片解码失败")
                }
                return []
            }
            let isServerTool = parsed.contentBlock.type == "server_tool_use"
            if isServerTool || parsed.contentBlock.type == "tool_use" {
                guard let id = parsed.contentBlock.id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let name = parsed.contentBlock.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      parsed.index >= 0, state.activeToolCalls[parsed.index] == nil,
                      !state.serverToolIndices.contains(parsed.index), state.completedIDs[parsed.index] == nil else {
                    throw ModelError.malformedToolCall("Anthropic 工具 ID、名称或索引无效")
                }

                if isServerTool {
                    state.serverToolIndices.insert(parsed.index)
                    return []
                }

                // 网关可能把完整参数直接放在起始块，标准流式响应只给空对象占位。
                let input = parsed.contentBlock.input ?? [:]
                let initial = input.isEmpty ? "" : ToolSchemaMapper.argumentsJSONString(input)
                state.activeToolCalls[parsed.index] = (id: id, name: name, jsonAccumulator: initial)
                Logger.debug("AnthropicMapper", "SSE content_block_start: tool_use index=\(parsed.index), id=\(id), name=\(name)")
            }
            return []

        case "content_block_delta":
            guard let parsed = try? decoder.decode(SSEContentBlockDelta.self, from: data) else {
                if !state.activeToolCalls.isEmpty || sseEvent.data.contains("input_json_delta") {
                    throw ModelError.malformedToolCall("Anthropic 内容增量解码失败")
                }
                return []
            }

            if parsed.delta.type == "text_delta", let text = parsed.delta.text {
                return [.textDelta(text)]
            }
            // 扩展思考：thinking_delta 只用于展示「思考过程」，不参与历史。
            if parsed.delta.type == "thinking_delta", let thinking = parsed.delta.thinking {
                return [.reasoningDelta(thinking)]
            }
            if parsed.delta.type == "input_json_delta" {
                guard let json = parsed.delta.partialJson else {
                    throw ModelError.malformedToolCall("Anthropic 工具参数分片缺少 partial_json")
                }
                if state.serverToolIndices.contains(parsed.index) {
                    return []
                }
                guard state.activeToolCalls[parsed.index] != nil else {
                    throw ModelError.malformedToolCall("Anthropic 工具参数分片缺少对应的工具")
                }
                StreamIdleGuard.Activity.current?.receivedArguments(json)
                state.activeToolCalls[parsed.index]?.jsonAccumulator += json
            }
            return []

        case "content_block_stop":
            // Check if a tool call completed at this index
            struct BlockStop: Decodable { let index: Int }
            guard let parsed = try? decoder.decode(BlockStop.self, from: data) else { return [] }

            if state.serverToolIndices.remove(parsed.index) != nil {
                return []
            }
            if let toolInfo = state.activeToolCalls.removeValue(forKey: parsed.index) {
                let arguments: [String: JSONValue]
                // A tool with no parameters may have no input_json_delta at all.
                let raw = toolInfo.jsonAccumulator.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty {
                    arguments = [:]
                } else if let jsonData = raw.data(using: .utf8),
                   let decoded = try? decoder.decode([String: JSONValue].self, from: jsonData) {
                    arguments = decoded
                } else {
                    // 参数 JSON 不完整：多半是撞到 max_tokens 被截断。先放回去，等 message_delta
                    // 的 stop_reason 再定性——是 max_tokens 就丢掉这个调用让上层续写，否则才算协议错误。
                    state.activeToolCalls[parsed.index] = toolInfo
                    Logger.debug("AnthropicMapper", "SSE content_block_stop: incomplete tool arguments, name=\(toolInfo.name), deferred until stop_reason")
                    return []
                }
                guard !state.completedIDs.values.contains(toolInfo.id) else {
                    throw ModelError.malformedToolCall("Anthropic 工具 ID 重复")
                }
                state.completedIDs[parsed.index] = toolInfo.id
                Logger.debug("AnthropicMapper", "SSE content_block_stop: tool completed, name=\(toolInfo.name), id=\(toolInfo.id), argKeys=[\(arguments.keys.sorted().joined(separator: ", "))]")
                return [.toolCall(AIAgentMessage.ToolCall(id: toolInfo.id, name: toolInfo.name, arguments: arguments))]
            }
            return []

        case "message_delta":
            guard let parsed = try? decoder.decode(SSEMessageDelta.self, from: data) else { return [] }
            var events: [ProviderStreamEvent] = []

            // input_tokens 只在 message_start 上报，output_tokens 只在 message_delta 上报；
            // 两半都拿到才发一次 .usage（此前要求同帧双非空，usage 永远发不出去）。
            let input = parsed.usage?.inputTokens ?? state.inputTokens
            let output = parsed.usage?.outputTokens
            StreamIdleGuard.Activity.current?.recordUsage(input: input, output: output)
            if let input, let output {
                Logger.debug("AnthropicMapper", "SSE message_delta: usage inputTokens=\(input), outputTokens=\(output)")
                events.append(.usage(inputTokens: input, outputTokens: output))
            }

            if !usageOnly, let stop = parsed.delta.stopReason {
                var reason = ProviderStreamEvent.StopReason(rawValue: stop) ?? .unknown
                Logger.debug("AnthropicMapper", "SSE message_delta: stopReason=\(stop), reason=\(reason)")
                guard state.serverToolIndices.isEmpty || reason == .maxTokens else {
                    throw ModelError.malformedToolCall("Anthropic 服务端工具块未关闭")
                }
                // 还留着的都是参数不完整的调用（见 content_block_stop），一律不执行。
                if !state.activeToolCalls.isEmpty {
                    let names = state.activeToolCalls.keys.sorted().compactMap {
                        state.activeToolCalls[$0]?.name
                    }
                    state.activeToolCalls.removeAll()
                    guard reason == .maxTokens else {
                        throw ModelError.malformedToolCall("Anthropic 工具参数不是完整的 JSON 对象（\(names.joined(separator: ", "))）")
                    }
                    events.append(contentsOf: names.map { ProviderStreamEvent.discardedToolCall(name: $0) })
                }

                // 部分网关将工具轮改写为普通结束。仅在所有工具块均已完整关闭时恢复。
                if reason == .endTurn && !state.completedIDs.isEmpty {
                    Logger.warning("AnthropicMapper", "stop_reason=end_turn，按完整工具调用处理")
                    reason = .toolUse
                }
                events.append(.done(stopReason: reason))
            }
            return events

        default:
            return []
        }
    }
}
