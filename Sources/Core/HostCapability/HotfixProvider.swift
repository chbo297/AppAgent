//
//  HotfixProvider.swift
//  AppAgent — 宿主能力层
//
//  AppAgent 提供通用的 JS 补丁槽执行核心；宿主可通过 HostToolset 注入
//  自己的目标解析或桥接实现。默认关闭，需宿主显式打开。
//

import Foundation

/// 单个补丁槽信息。
public struct HotfixPatchInfo: Sendable, Codable {
    public var name: String
    public var enabled: Bool
    public var summary: String
    /// "instant"（立即 eval 生效）| "restart"（需重启生效）。
    public var applyMode: String

    public init(name: String, enabled: Bool, summary: String, applyMode: String) {
        self.name = name
        self.enabled = enabled
        self.summary = summary
        self.applyMode = applyMode
    }
}

/// 应用补丁的结果。
public struct HotfixApplyResult: Sendable, Codable {
    public var success: Bool
    public var applyMode: String
    public var message: String
    /// 是否需要重启 app 才能完全生效。
    public var needsRestart: Bool

    /// Events registered during this evaluation. Nil when a provider cannot report registrations.
    public var registeredEvents: [String]?

    public init(success: Bool, applyMode: String, message: String, needsRestart: Bool, registeredEvents: [String]? = nil) {
        self.success = success
        self.applyMode = applyMode
        self.message = message
        self.needsRestart = needsRestart
        self.registeredEvents = registeredEvents
    }
}

public protocol HotfixProvider: Sendable {
    /// True when the provider only installs patches in this process and cannot replay them on restart.
    var isRuntimeOnly: Bool {
        get
    }

    // Providers must enforce context for slot metadata AND execution. Re-enabling a patch
    // cannot broaden its original scope or reuse an earlier turn's tool approval.
    /// 应用一段 JS 补丁到命名槽；applyMode 由服务端建议（instant/restart）。
    func apply(name: String, javascript: String, applyMode: String, summary: String, context: HostInspectionContext) async -> HotfixApplyResult
    /// 开/关某命名补丁槽（重启生效被视为可接受）。
    func setEnabled(name: String, enabled: Bool, context: HostInspectionContext) async -> Bool
    /// 列出已安装的补丁槽。
    func list(context: HostInspectionContext) async -> [HotfixPatchInfo]
    /// 移除某命名补丁槽。
    func remove(name: String, context: HostInspectionContext) async -> Bool
}

public extension HotfixProvider {
    // Existing custom providers retain their own restart semantics.
    var isRuntimeOnly: Bool {
        false
    }
}
