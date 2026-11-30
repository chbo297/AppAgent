//
//  AISession+Workspace.swift
//  AppAgent
//
//  改本会话的对话面板档位和工作区数据。只改数据并落盘；界面由 UI 层观察
//  `uiState` 的对应 key，在这个会话是当前会话时应用。
//

import Foundation

public struct SessionWorkspaceError: LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

extension AISession {

    /// `uiState.onChange` 在对话面板档位变化时带的 key。
    public static let chatPanelChangedKey = "chatPanel"

    /// 工作区数据变了（不论是不是当前会话）。object 为该 AISession。界面和宿主状态都听它。
    public static let workspaceDidChangeNotification = Notification.Name("AISessionWorkspaceDidChange")

    public func setChatPanel(_ panel: SessionChatPanel) {
        guard panel != chatPanel else {
            return
        }
        chatPanel = panel
        uiState.set(Self.chatPanelChangedKey, value: panel.rawValue)
        persistSoon()
    }

    /// 业务内容与交互配置独立合并；nil 删除键，不改变插槽显隐。
    public func updateSlotContent(_ changes: [String: String?], slot name: String) throws {
        try updateWorkspace { workspace in
            var slot = workspace.slots[name] ?? SessionWorkspace.Slot()
            for (key, value) in changes {
                slot.content[key] = value
            }
            workspace.slots[name] = slot
        }
    }

    public func updateSlotState(_ changes: [String: String?], slot name: String) throws {
        try updateWorkspace { workspace in
            var slot = workspace.slots[name] ?? SessionWorkspace.Slot()
            for (key, value) in changes {
                slot.state[key] = value
            }
            workspace.slots[name] = slot
        }
    }

    public func slotContent(slot name: String) -> [String: String] {
        workspace.slots[name]?.content ?? [:]
    }

    public func slotState(slot name: String) -> [String: String] {
        workspace.slots[name]?.state ?? [:]
    }

    public func updateH5State(_ changes: [String: String?]) throws {
        try updateWorkspace { workspace in
            for (key, value) in changes {
                workspace.h5.state[key] = value
            }
        }
    }

    /// 改本会话的工作区：改完整体校验，超限或 `change` 抛错就整笔不改。返回改后的数据。
    @discardableResult
    public func updateWorkspace(_ change: (inout SessionWorkspace) throws -> Void) throws -> SessionWorkspace {
        let result: Result<(SessionWorkspace, Bool), Error> = $workspace.mutate { value in
            var next = value
            do {
                try change(&next)
            } catch {
                return .failure(error)
            }
            if let violation = SessionWorkspaceLimits.violation(in: next) {
                return .failure(SessionWorkspaceError(violation))
            }
            let changed = next != value
            value = next
            return .success((next, changed))
        }
        let (next, changed) = try result.get()
        if changed {
            persistSoon()
            NotificationCenter.default.post(name: Self.workspaceDidChangeNotification, object: self)
        }
        return next
    }

    /// 界面数据（面板、工作区）不走一轮结束时的自动保存，改完就存。页面 setState、插槽回写可能很密，
    /// 一个窗口内的多次改动合并成一次整份保存；清掉排队标记后再取快照，之后的改动会再排一次，不会漏存。
    private func persistSoon() {
        guard let manager = agentMask?.agent?.sessionManager else {
            return
        }
        let shouldSchedule = $interfaceSavePending.mutate { pending -> Bool in
            guard !pending else {
                return false
            }
            pending = true
            return true
        }
        guard shouldSchedule else {
            return
        }
        let session = self
        Task {
            try? await Task.sleep(nanoseconds: Self.interfaceSaveDelay)
            session.interfaceSavePending = false
            // 清标记在 save 之前：saving 期间的新写入必须还能另排一次保存。
            // 每次重试都让 manager 在串行队列里取最新快照，不捕获旧快照。
            for attempt in 0...3 {
                do {
                    try await manager.saveSession(session)
                    return
                } catch SessionLifecycleError.inactive {
                    // 归档/替换后的旧对象不再有保存资格，这是正常生命周期，不重试。
                    return
                } catch {
                    if attempt == 3 {
                        Logger.error("AISession", "interface save failed after 3 retries: session=\(session.id), error=\(error)")
                        return
                    }
                    Logger.warning("AISession", "interface save failed; retry \(attempt + 1)/3: session=\(session.id), error=\(error)")
                    try? await Task.sleep(nanoseconds: Self.interfaceSaveDelay << attempt)
                }
            }
        }
    }

    private static let interfaceSaveDelay: UInt64 = 300_000_000
}
