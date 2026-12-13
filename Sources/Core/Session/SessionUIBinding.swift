//
//  SessionUIBinding.swift
//  AppAgent
//
//  一个会话此刻和对话界面的关系。会话数据（对话、工作区内容）不看这里，随时照常更新；
//  这里只说明会话的内容此刻能不能被用户看到、能不能操作当前界面。
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 会话绑定在对话界面上时的界面状态（`AISession.uiBinding`；nil = 没有绑定在任何对话界面上）。
///
/// 会话一旦绑定，它的对话面板和工作区同时绑定在这套界面上，但两者各自展开 / 收起，互不牵连。
/// 四个状态彼此独立，各自如实记录：
/// - `isUIVisible`：对话界面整体在显示（含收成小球）。界面暂时隐藏时会话仍然绑定着。
/// - `isChatPanelExpanded`：对话面板展开；false 表示已收球或正在专注浏览工作区。界面隐藏期间记的是下次显示时的样子。
///   注意这和面板档位 `AISession.chatPanel` 不同：档位 `.collapsed` 是展开状态下的最低一档，仍然可见。
/// - `isWorkspaceExpanded`：工作区展开（会话要显示工作区、有可显示的内容、工作区功能开着）。
///   整体收球时为 false。会话记录的开关保留。
/// - `isApplicationActive`：App 处于 active。
///
/// 由 AppAgent 的界面层在状态变化时写入，只在内存里，不落盘。读它不需要在主线程；要据此改界面时
/// 应在主线程同一执行段内重新判断（见 `AgentWorkspaceUI.canAffectHostUI`）。
public struct SessionUIBinding: Sendable, Equatable {
    public var isUIVisible: Bool
    public var isChatPanelExpanded: Bool
    public var isWorkspaceExpanded: Bool
    public var isApplicationActive: Bool

    public init(isUIVisible: Bool, isChatPanelExpanded: Bool, isWorkspaceExpanded: Bool, isApplicationActive: Bool) {
        self.isUIVisible = isUIVisible
        self.isChatPanelExpanded = isChatPanelExpanded
        self.isWorkspaceExpanded = isWorkspaceExpanded
        self.isApplicationActive = isApplicationActive
    }

    /// 对话面板此刻在用户眼前：界面显示、App active、面板展开。
    public var isChatPanelVisible: Bool {
        isUIVisible && isApplicationActive && isChatPanelExpanded
    }

    /// 工作区此刻在用户眼前：界面显示、App active、工作区展开。
    public var isWorkspaceVisible: Bool {
        isUIVisible && isApplicationActive && isWorkspaceExpanded
    }

    /// 对话面板或工作区至少有一个在用户眼前，供依赖可见内容的界面门禁使用。
    /// `open_entry` 检查的是前台 AgentUI 的会话绑定，对话面板收起后仍可开页。
    public var isForeground: Bool {
        isChatPanelVisible || isWorkspaceVisible
    }
}

/// 写入方身份 + 状态，放在同一把锁里，保证「谁写的」和「写了什么」一起变。
struct SessionUIBindingRecord: Sendable {
    let owner: ObjectIdentifier
    /// Preserved when the panel changes shape. Renewed on unbind or full UI hide/show.
    let id: UUID
    let binding: SessionUIBinding
}

/// Identifies an originating UI binding across async work and synchronous host callbacks.
struct ForegroundSessionBinding: Sendable {
    let session: AISession
    let id: UUID

    init?(session: AISession) {
        guard let record = session.uiBindingRecord, record.binding.isUIVisible, record.binding.isApplicationActive else {
            return nil
        }
        self.session = session
        self.id = record.id
    }

    @MainActor
    var isCurrent: Bool { Self.currentID(for: session) == id }

    @MainActor
    static func currentID(for session: AISession) -> UUID? {
        #if canImport(UIKit)
        guard let ui = AgentUI.foreground, ui.isVisible, ui.session === session, ui.agent.sessionManager.isActive(session),
              ui.viewController.isApplicationActive, UIApplication.shared.applicationState == .active,
              let record = session.uiBindingRecord, record.owner == ObjectIdentifier(ui.viewController) else {
            return nil
        }
        return record.id
        #else
        return nil
        #endif
    }
}

extension AISession {

    /// 本会话和对话界面的绑定状态；nil = 没有绑定在对话界面上。见 `SessionUIBinding`。
    public var uiBinding: SessionUIBinding? {
        uiBindingRecord?.binding
    }

    /// 界面层写入绑定状态。已被另一套界面绑定时，只有前台界面（`takesOver`）能接管。
    func setUIBinding(_ binding: SessionUIBinding, owner: ObjectIdentifier, takesOver: Bool) {
        $uiBindingRecord.mutate { record in
            guard record == nil || record?.owner == owner || takesOver else {
                return
            }
            let id = record?.owner == owner && record?.binding.isUIVisible == binding.isUIVisible ? record?.id : nil
            record = SessionUIBindingRecord(owner: owner, id: id ?? UUID(), binding: binding)
        }
    }

    /// 界面层解除绑定（切到别的会话、界面卸载）。只解除自己写的那份。
    func clearUIBinding(owner: ObjectIdentifier) {
        $uiBindingRecord.mutate { record in
            if record?.owner == owner {
                record = nil
            }
        }
    }
}
