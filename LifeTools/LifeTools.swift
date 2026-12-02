//
//  LifeTools.swift
//  AppAgentLifeTools
//
//  生活类系统工具的入口：宿主按需选择领域注册，并可挂上读取权限策略。
//
//  独立成 product 是为了不让每个宿主都链接 EventKit：App Store 按链接的框架扫描，链接了就必须在
//  Info.plist 写对应的权限说明（ITMS-90683）。只依赖 AppAgent 的公开 API。
//

import AppAgent
import EventKit
import Foundation

public enum LifeTools {
    /// 工具分组，同时是按需加载组：平时只在系统提示词里占一行，`load_tools` 后才带上完整定义。
    public static let group = "life"
    static let groupSummary = "the user's system Calendar and Reminders — schedules, free time, to-dos, "
        + "due dates and location-based reminders."

    /// 可接入的领域。
    public enum Domain: String, Sendable, CaseIterable {
        case calendar
        case reminders

        var entity: LifeEntity {
            switch self {
            case .calendar:
                return .events
            case .reminders:
                return .reminders
            }
        }
    }

    /// 读取日历与提醒的权限：读到的内容会发给模型服务商，用户点头一次（可选始终允许）。
    public static let readPermission = AppAgentPermission(
        id: "appagent.life.read",
        title: "读取日历与提醒事项",
        summary: "允许 agent 读取你的日历日程和提醒事项，内容会发送给模型用于回答。"
    )

    /// 注册日历 / 提醒事项工具。宿主 Info.plist 缺对应说明的领域会被跳过（申请权限时 App 会直接崩溃），
    /// 返回实际注册了的领域。
    ///
    /// - Parameters:
    ///   - toolCentral: 注册到哪个中心，通常是 `.default`。
    ///   - domains: 要启用的领域。
    ///   - usageDescription: 读取 Info.plist 的方式，测试可替换。
    @discardableResult
    public static func register(
        in toolCentral: ToolCentral = .default,
        domains: Set<Domain> = Set(Domain.allCases),
        usageDescription: @escaping @Sendable (String) -> String? = { key in
            Bundle.main.object(forInfoDictionaryKey: key) as? String
        }
    ) async -> Set<Domain> {
        let store = LifeEventStore(usageDescription: usageDescription)
        var registered: Set<Domain> = []
        for domain in Domain.allCases where domains.contains(domain) {
            guard store.hasUsageDescription(for: domain.entity) else {
                Logger.warning("LifeTools", "skip \(domain.rawValue): Info.plist lacks \(domain.entity.usageDescriptionKey)")
                continue
            }
            switch domain {
            case .calendar:
                await toolCentral.register(CalendarTool(store: store))
            case .reminders:
                await toolCentral.register(RemindersTool(store: store))
            }
            registered.insert(domain)
        }
        if !registered.isEmpty {
            await toolCentral.registerDeferredGroup(group, summary: groupSummary)
        }
        return registered
    }

    /// 工具名是否属于本模块。
    public static func isLifeTool(_ name: String) -> Bool {
        name == CalendarTool.toolName || name == RemindersTool.toolName
    }

    /// 读操作需要的权限；写操作不归它管（新建 / 修改走 moderate，删除走 sensitive 安全卡）。
    /// 宿主可在自己的 `ToolPermissionPolicy` 里调用它，或直接用 `LifeToolsPermissionPolicy`。
    public static func requiredPermission(toolName: String, arguments: [String: JSONValue]) -> AppAgentPermission? {
        guard isLifeTool(toolName) else {
            return nil
        }
        switch arguments["op"]?.stringValue {
        case "list_calendars", "list_lists", "search", "get", "free_slots":
            return readPermission
        default:
            return nil
        }
    }

    /// 结果顶部带上「现在」，模型据此理解相对日期。
    static func stamped(_ result: JSONValue, codec: LifeDateCodec) -> JSONValue {
        var object = codec.nowSummary()
        if case .object(let fields) = result {
            object.merge(fields) { _, new in
                new
            }
        } else {
            object["result"] = result
        }
        return .object(object)
    }
}

/// 只登记生活类读取权限的策略。宿主已有自己的策略时，把 `LifeTools.requiredPermission` 并进去即可。
public struct LifeToolsPermissionPolicy: ToolPermissionPolicy {
    public init() {}

    public var permissions: [AppAgentPermission] {
        [LifeTools.readPermission]
    }

    public func requiredPermission(
        for tool: any ToolProtocol,
        arguments: [String: JSONValue],
        session: AISession
    ) -> AppAgentPermission? {
        LifeTools.requiredPermission(toolName: tool.name, arguments: arguments)
    }
}

extension LifeEventStore {
    /// 用户已明确拒绝 / 受限：预检直接拦，不再申请。
    static func isAccessDenied(_ entity: LifeEntity) -> Bool {
        let status = EKEventStore.authorizationStatus(for: entity.ekType)
        return status == .denied || status == .restricted
    }
}
