//
//  AIAgentEvent.swift
//  AppAgent
//

import Foundation

/// Events emitted by AIAgentExecutor during execution, consumed by the UI layer.
public enum AIAgentEvent: Sendable {
    /// AIAgent run started (a new LLM request turn).
    case started(turn: Int)
    /// A chunk of streaming content from the assistant.
    case streamingContent(String)
    /// A chunk of the model's reasoning / thinking summary（仅用于展示「思考过程」，不进历史）。
    case reasoningContent(String)
    /// The assistant is requesting a tool call.
    case toolCallStarted(AIAgentMessage.ToolCall)
    /// A tool finished executing successfully.
    case toolCallCompleted(toolCallId: String, result: Tool.Output)
    /// A tool execution failed with an error.
    case toolCallFailed(toolCallId: String, name: String, error: Error)
    /// The entire agent run completed successfully.
    case completed(AIAgentFinish)
    /// The agent run failed with an error.
    case error(Error)
    /// Token usage update.
    case usage(inputTokens: Int, outputTokens: Int)
    /// 执行过程中给用户看的一句说明（如「会话已压缩」「回复达到输出上限，正在继续」）。
    /// 请求重试只在当下显示，其他说明保存在本轮 `AIAgentTurnRecord.notices`，均不进消息历史。
    case notice(String)
}

/// The final result of an agent run.
public struct AIAgentFinish: Sendable {
    /// The final assistant text response.
    public let text: String
    /// The full updated conversation history.
    public let updatedMessages: [AIAgentMessage]

    public init(text: String, updatedMessages: [AIAgentMessage]) {
        self.text = text
        self.updatedMessages = updatedMessages
    }
}
