//
//  SessionChatPanelExecutor.swift
//  AppAgent
//

import Foundation

/// `session` 工具的 op='chat_panel'：设置本会话的对话面板档位。
///
/// 只改会话数据（随会话落盘）；这个会话在屏幕上时 UI 层立即应用，否则切过去时再应用。
/// 输入框是小球还是展开是全局的，不在这里改。
struct SessionChatPanelExecutor {
    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        guard let raw = arguments["state"]?.stringValue, let panel = SessionChatPanel(rawValue: raw) else {
            return .error("state must be collapsed, half or full.")
        }
        session.setChatPanel(panel)
        return .json(.object([
            "chatPanel": .string(panel.rawValue)
        ]))
    }
}
