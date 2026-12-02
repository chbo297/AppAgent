//
//  SessionUIBinding.swift
//  AppAgent
//
//  一个会话此刻和对话界面的关系。会话数据（对话、工作区内容）不看这里，随时照常更新；
//  这里只说明会话的内容此刻能不能被用户看到、能不能操作当前界面。
//

import Foundation

/// 会话绑定在对话界面上时的界面状态（`AISession.uiBinding`；nil = 没有绑定在任何对话界面上）。
///
/// 会话一旦绑定，它的对话面板和工作区同时绑定在这套界面上，但两者各自展开 / 收起，互不牵连。
/// 四个状态彼此独立，各自如实记录：
/// - `isUIVisible`：对话界面整体在显示（含收成小球）。界面暂时隐藏时会话仍然绑定着。
/// - `isChatPanelExpanded`：对话面板展开；false 表示输入栏收成了小球。界面隐藏期间记的是下次显示时的样子。
///   注意这和面板档位 `AISession.chatPanel` 不同：档位 `.collapsed` 是展开状态下的最低一档，仍然可见。
/// - `isWorkspaceExpanded`：工作区展开（会话要显示工作区、有可显示的内容、工作区功能开着）。
///   用户点工作区的收起按钮、顶栏开关或模型 `workspace hide` 才会收起，不随对话面板收起。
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

    /// 工作区此刻在用户眼前：界面显示、App active、工作区展开。对话面板收成小球不影响它。
    public var isWorkspaceVisible: Bool {
        isUIVisible && isApplicationActive && isWorkspaceExpanded
    }

    /// 会话在前台：对话面板和工作区至少有一个在用户眼前。只有前台会话可以改动当前界面；
    /// 对话面板收成小球、只剩工作区展开时也算前台。
    public var isForeground: Bool {
        isChatPanelVisible || isWorkspaceVisible
    }
}

/// 写入方身份 + 状态，放在同一把锁里，保证「谁写的」和「写了什么」一起变。
struct SessionUIBindingRecord: Sendable {
    let owner: ObjectIdentifier
    let binding: SessionUIBinding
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
            record = SessionUIBindingRecord(owner: owner, binding: binding)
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
