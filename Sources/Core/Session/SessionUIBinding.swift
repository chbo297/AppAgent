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
/// 各状态独立记录：
/// - `isUIVisible`：对话界面整体在显示（含收成小球）。界面暂时隐藏时会话仍然绑定着。
/// - `isChatPanelExpanded`：对话界面处于常规展示。收球或为工作区临时收起面板时为 false，后者保留最小档的拖拽条。
///   `AISession.chatPanel` 单独保存常规展示的档位，包含最小档 `.collapsed`。
/// - `isWorkspaceExpanded`：工作区展开（会话要显示工作区、有可显示的内容、工作区功能开着）。
///   收成小球时已显示的工作区保持展开，工作区按自己的显隐操作收起。
/// - `isApplicationActive`：App 处于 active。
/// - `isSceneActive`：绑定窗口所属场景处于 foregroundActive。
///
/// 由 AppAgent 的界面层在状态变化时写入，只在内存里，不落盘。读它不需要在主线程；要据此改界面时
/// 应在主线程同一执行段内重新判断（见 `AgentWorkspaceUI.canAffectHostUI`）。
public struct SessionUIBinding: Sendable, Equatable {
    public var isUIVisible: Bool
    public var isChatPanelExpanded: Bool
    public var isWorkspaceExpanded: Bool
    public var isApplicationActive: Bool
    public var isSceneActive: Bool

    public init(isUIVisible: Bool, isChatPanelExpanded: Bool, isWorkspaceExpanded: Bool,
                isApplicationActive: Bool, isSceneActive: Bool = true) {
        self.isUIVisible = isUIVisible
        self.isChatPanelExpanded = isChatPanelExpanded
        self.isWorkspaceExpanded = isWorkspaceExpanded
        self.isApplicationActive = isApplicationActive
        self.isSceneActive = isSceneActive
    }

    var isReadyForUI: Bool { isUIVisible && isApplicationActive && isSceneActive }

    /// 对话面板此刻在用户眼前：界面显示、App active、面板展开。
    public var isChatPanelVisible: Bool {
        isReadyForUI && isChatPanelExpanded
    }

    /// 工作区此刻在用户眼前：界面显示、App active、工作区展开。
    public var isWorkspaceVisible: Bool {
        isReadyForUI && isWorkspaceExpanded
    }

    /// 对话面板或工作区至少有一个在用户眼前，供依赖可见内容的界面门禁使用。
    /// `open_entry` 检查的是前台 AgentUI 的会话绑定，对话面板收起后仍可开页。
    public var isForeground: Bool {
        isChatPanelVisible || isWorkspaceVisible
    }
}

/// 写入方身份 + 状态，放在同一把锁里，保证「谁写的」和「写了什么」一起变。
struct SessionUIBindingRecord: Sendable, Equatable {
    let owner: ObjectIdentifier
    /// Preserved when the panel changes shape. Renewed on unbind or full UI hide/show.
    let id: UUID
    let binding: SessionUIBinding
}

/// A request keeps the same binding across preparation and temporary scene inactivity.
struct SessionUIOperationBinding: Sendable {
    enum Status { case invalid, waiting, ready }

    let id: UUID
    let session: AISession
    let sceneIdentifier: String?
    private let turnID: Int
    private let status: @MainActor @Sendable () -> Status

    init(session: AISession, sceneIdentifier: String? = nil, status: @escaping @MainActor @Sendable () -> Status) {
        self.id = session.uiBindingRecord?.id ?? UUID()
        self.session = session
        self.sceneIdentifier = sceneIdentifier
        self.turnID = session.currentTurnID
        self.status = status
    }

    static func originating(for tool: any ToolProtocol, session: AISession) async -> Self? {
        if let invocation = ToolExecutionAccess.uiInvocation, invocation.matches(tool, session: session) {
            return invocation.binding
        }
        return await capture(session)
    }

    @MainActor
    static func capture(_ session: AISession) -> Self? {
        #if canImport(UIKit)
        guard let ui = AgentUI.foreground, ui.isVisible, ui.session === session,
              ui.agent.sessionManager.isActive(session), ui.window.sceneActivationState != .unattached,
              let record = session.uiBindingRecord, record.owner == ObjectIdentifier(ui.viewController) else {
            return nil
        }
        let sceneIdentifier = ui.window.sceneIdentifier
        let scene = ui.window.sceneActivitySource.map(ObjectIdentifier.init)
        return Self(session: session, sceneIdentifier: sceneIdentifier) { [weak ui] in
            guard let ui, AgentUI.foreground === ui, ui.isVisible, ui.session === session,
                  ui.agent.sessionManager.isActive(session), session.uiBindingRecord?.id == record.id,
                  ui.window.sceneActivitySource.map(ObjectIdentifier.init) == scene,
                  ui.window.sceneActivationState != .unattached else {
                return .invalid
            }
            return ui.viewController.uiBinding.isReadyForUI && UIApplication.shared.applicationState == .active
                ? .ready : .waiting
        }
        #else
        return nil
        #endif
    }

    @MainActor
    var isCurrent: Bool { status() == .ready && session.currentTurnID == turnID }

    @MainActor
    func commit<Result: Sendable>(
        _ executingTool: any ToolProtocol, arguments: [String: JSONValue],
        perform: @MainActor @Sendable () throws -> Result
    ) async throws -> Result? {
        try Task.checkCancellation()
        guard session.currentTurnID == turnID else { return nil }
        // Several independent tools can be waiting behind the same inactive scene.
        // Exclude that wait for queued callers as well as the head of the line.
        let waitingClock: ToolTimeoutClock?
        let pendingResume = Locked(wrappedValue: false)
        let resumeClock: @Sendable () -> Void
        switch status() {
        case .invalid:
            return nil
        case .waiting:
            waitingClock = ToolTimeoutClock.current
            waitingClock?.pause()
            BackgroundActivity.current?.pause()
            pendingResume.wrappedValue = true
        case .ready:
            waitingClock = nil
        }
        // 取消排队和实际提交共用一次恢复，避免超时时钟一直暂停。
        resumeClock = {
            let shouldResume = pendingResume.mutate { pending in
                let wasPending = pending
                pending = false
                return wasPending
            }
            if shouldResume {
                waitingClock?.resume()
            }
        }
        defer {
            resumeClock()
        }
        return try await session.uiSubmissions.withPermit {
            resumeClock()
            return try await submit(executingTool, arguments: arguments, perform: perform)
        }
    }

    @MainActor private func submit<Result: Sendable>(
        _ executingTool: any ToolProtocol, arguments: [String: JSONValue],
        perform: @MainActor @Sendable () throws -> Result
    ) async throws -> Result? {
        let tool: any ToolProtocol
        if let invocation = ToolExecutionAccess.uiInvocation, invocation.matches(executingTool, session: session) {
            tool = invocation.tool
        } else {
            tool = executingTool
        }
        // Subscribe before the first check so an activation or rebind cannot be lost.
        let (updates, signal) = AsyncStream<Void>.makePair(bufferingPolicy: .bufferingNewest(1))
        let center = NotificationCenter.default
        let observation = center.addObserver(forName: AISession.uiBindingDidChange, object: nil, queue: nil) { note in
            if (note.object as? AISession) === session { signal.yield(()) }
        }
        defer {
            center.removeObserver(observation)
            signal.finish()
        }

        var iterator = updates.makeAsyncIterator()
        while true {
            try Task.checkCancellation()
            guard session.currentTurnID == turnID else { return nil }
            switch status() {
            case .invalid:
                return nil
            case .waiting:
                let timeout = ToolTimeoutClock.current
                timeout?.pause()
                defer { timeout?.resume() }
                BackgroundActivity.current?.pause()
                if await iterator.next() == nil { throw CancellationError() }
            case .ready:
                try await ToolExecutionAccess.requireAllowed(tool, arguments: arguments, session: session)
                try Task.checkCancellation()
                guard session.currentTurnID == turnID else { return nil }
                // Policy may suspend. Re-evaluate the original binding and scene before committing.
                switch status() {
                case .invalid:
                    return nil
                case .waiting:
                    continue
                case .ready:
                    try ToolExecutionAccess.checkUICommit(tool, arguments: arguments, session: session)
                    // A synchronous host policy can reenter the SDK and change the binding.
                    try Task.checkCancellation()
                    guard isCurrent else { continue }
                    guard ToolExecutionAccess.uiInvocation?.active.wrappedValue != false else { return nil }
                    try ToolTimeoutClock.current?.checkDeadline(tool.name)
                    return try perform()
                }
            }
        }
    }
}

extension AISession {
    static let uiBindingDidChange = Notification.Name("AppAgent.sessionUIBindingDidChange")

    /// 本会话和对话界面的绑定状态；nil = 没有绑定在对话界面上。见 `SessionUIBinding`。
    public var uiBinding: SessionUIBinding? {
        uiBindingRecord?.binding
    }

    /// 界面层写入绑定状态。已被另一套界面绑定时，只有前台界面（`takesOver`）能接管。
    func setUIBinding(_ binding: SessionUIBinding, owner: ObjectIdentifier, takesOver: Bool) {
        let changed = $uiBindingRecord.mutate { record in
            guard record == nil || record?.owner == owner || takesOver else { return false }
            let id = record?.owner == owner && record?.binding.isUIVisible == binding.isUIVisible ? record?.id : nil
            let updated = SessionUIBindingRecord(owner: owner, id: id ?? UUID(), binding: binding)
            guard record != updated else { return false }
            record = updated
            return true
        }
        if changed { notifyUIBindingChange() }
    }

    /// 界面层解除绑定（切到别的会话、界面卸载）。只解除自己写的那份。
    func clearUIBinding(owner: ObjectIdentifier) {
        let changed = $uiBindingRecord.mutate { record in
            guard record?.owner == owner else { return false }
            record = nil
            return true
        }
        if changed { notifyUIBindingChange() }
    }

    func notifyUIBindingChange() {
        NotificationCenter.default.post(name: Self.uiBindingDidChange, object: self)
    }
}
