//
//  LifeEventStore.swift
//  AppAgentLifeTools
//
//  日历与提醒事项共用的一个 EKEventStore（Apple 建议一个 App 只用一个）：系统授权、Info.plist 校验，
//  以及把 EventKit 对象转成给模型看的 JSON。具体读写在 +Events / +Reminders 两个扩展里。
//
//  EventKit 对象不跨线程传递：取出来就在当前调用里转成 JSON，结果才离开这一层。
//

import AppAgent
import EventKit
import Foundation

/// 要访问的数据类别。
enum LifeEntity: Sendable {
    case events
    case reminders

    var ekType: EKEntityType {
        switch self {
        case .events:
            return .event
        case .reminders:
            return .reminder
        }
    }

    var displayName: String {
        switch self {
        case .events:
            return "日历"
        case .reminders:
            return "提醒事项"
        }
    }

    /// 当前系统上申请完全访问需要的 Info.plist 键。缺了就申请，App 会直接崩溃。
    var usageDescriptionKey: String {
        if #available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *) {
            switch self {
            case .events:
                return "NSCalendarsFullAccessUsageDescription"
            case .reminders:
                return "NSRemindersFullAccessUsageDescription"
            }
        }
        switch self {
        case .events:
            return "NSCalendarsUsageDescription"
        case .reminders:
            return "NSRemindersUsageDescription"
        }
    }
}

final class LifeEventStore: @unchecked Sendable {
    let codec: LifeDateCodec
    private let usageDescription: @Sendable (String) -> String?
    private let lock = NSLock()
    private var storage = EKEventStore()

    init(codec: LifeDateCodec = LifeDateCodec(), usageDescription: @escaping @Sendable (String) -> String?) {
        self.codec = codec
        self.usageDescription = usageDescription
    }

    var store: EKEventStore {
        lock.lock()
        defer {
            lock.unlock()
        }
        return storage
    }

    /// 宿主 Info.plist 里有没有这一类的说明文字。
    func hasUsageDescription(for entity: LifeEntity) -> Bool {
        guard let text = usageDescription(entity.usageDescriptionKey) else {
            return false
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Authorization

    static func hasFullAccess(_ entity: LifeEntity) -> Bool {
        let status = EKEventStore.authorizationStatus(for: entity.ekType)
        if #available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *) {
            return status == .fullAccess
        }
        return status == .authorized
    }

    /// 第一次用到才申请；已拒绝时直接报错，不反复弹系统框。只写权限读不到数据，按没授权处理并申请升级。
    func ensureAccess(_ entity: LifeEntity) async throws {
        if Self.hasFullAccess(entity) {
            return
        }
        let status = EKEventStore.authorizationStatus(for: entity.ekType)
        if status == .denied || status == .restricted {
            throw Self.deniedFailure(entity)
        }
        guard hasUsageDescription(for: entity) else {
            throw LifeToolFailure(
                "\(entity.displayName)不可用：宿主 App 的 Info.plist 缺少 \(entity.usageDescriptionKey)。"
                    + "这是 App 的配置问题，告诉用户该功能暂不可用，不要重试。"
            )
        }
        let granted: Bool
        do {
            granted = try await requestFullAccess(entity)
        } catch {
            throw LifeToolFailure("申请\(entity.displayName)权限失败：\(error.localizedDescription)")
        }
        guard granted, Self.hasFullAccess(entity) else {
            throw Self.deniedFailure(entity)
        }
        // 刚授权时旧实例里可能还是空的日历列表，换一个新的。
        resetStore()
    }

    private func resetStore() {
        lock.lock()
        defer {
            lock.unlock()
        }
        storage = EKEventStore()
    }

    private func requestFullAccess(_ entity: LifeEntity) async throws -> Bool {
        let store = self.store
        if #available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *) {
            switch entity {
            case .events:
                return try await store.requestFullAccessToEvents()
            case .reminders:
                return try await store.requestFullAccessToReminders()
            }
        }
        return try await store.requestAccess(to: entity.ekType)
    }

    private static func deniedFailure(_ entity: LifeEntity) -> LifeToolFailure {
        LifeToolFailure(
            "没有\(entity.displayName)的完全访问权限。请用户到「设置 › 隐私与安全性 › \(entity.displayName)」里"
                + "为本 App 选择「完全访问」后再试。不要重试，也不要换别的工具绕过。"
        )
    }

    // MARK: - Calendars

    /// 可写的日历：指定 id 时必须存在、类别对、可修改；否则用系统默认的那个。
    func writableCalendar(id: String?, entity: LifeEntity) throws -> EKCalendar {
        let store = self.store
        if let id {
            guard let calendar = store.calendar(withIdentifier: id),
                  calendar.allowedEntityTypes.contains(entity == .events ? .event : .reminder) else {
                throw LifeToolFailure("找不到 id 为 '\(id)' 的\(entity == .events ? "日历" : "提醒事项列表")，先用 list 操作查一下。")
            }
            guard calendar.allowsContentModifications else {
                throw LifeToolFailure("「\(calendar.title)」是只读的（如订阅或节假日日历），换一个可写的。")
            }
            return calendar
        }
        let fallback: EKCalendar?
        switch entity {
        case .events:
            fallback = store.defaultCalendarForNewEvents
        case .reminders:
            fallback = store.defaultCalendarForNewReminders()
        }
        guard let calendar = fallback else {
            throw LifeToolFailure("没有默认的\(entity == .events ? "日历" : "提醒事项列表")，请指定 id（先用 list 操作查看）。")
        }
        return calendar
    }

    /// 按 id 过滤日历；空表示全部。传了但一个都对不上时报错，免得静默查全部。
    func calendars(ids: [String]?, entity: LifeEntity) throws -> [EKCalendar]? {
        guard let ids, !ids.isEmpty else {
            return nil
        }
        let store = self.store
        let found = ids.compactMap { id in
            store.calendar(withIdentifier: id)
        }
        guard !found.isEmpty else {
            throw LifeToolFailure("给定的 id 都对不上现有的\(entity == .events ? "日历" : "提醒事项列表")，先用 list 操作查一下。")
        }
        return found
    }

    func calendarSummary(_ calendar: EKCalendar, isDefault: Bool) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(calendar.calendarIdentifier),
            "title": .string(calendar.title),
            "writable": .bool(calendar.allowsContentModifications),
            "source": .string(calendar.source?.title ?? "")
        ]
        if isDefault {
            object["default"] = .bool(true)
        }
        return .object(object)
    }

    /// 把 EKAlarm 列表换成给模型看的形态。
    func alarmsSummary(_ alarms: [EKAlarm]?) -> JSONValue? {
        LifeAlarms.describe(alarms, codec: codec)
    }
}
