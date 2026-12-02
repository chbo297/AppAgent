//
//  LifeToolSupport.swift
//  AppAgentLifeTools
//
//  日历 / 提醒事项两个工具共用的纯逻辑：参数读取、日期解析与输出、重复规则、闹钟、空闲时间计算。
//  这里不碰授权和 EKEventStore，单测直接调。
//

import AppAgent
import CoreLocation
import EventKit
import Foundation

/// 工具层的预期失败：参数不对、没权限、找不到条目。文案直接给模型看，写清下一步该怎么做。
struct LifeToolFailure: Error, Sendable {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

// MARK: - Arguments

extension Dictionary where Key == String, Value == JSONValue {
    /// 去掉首尾空白后的非空字符串。
    func lifeString(_ key: String) -> String? {
        guard let text = self[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    func lifeNumber(_ key: String) -> Double? {
        if let number = self[key]?.numberValue {
            return number
        }
        return self[key]?.stringValue.flatMap(Double.init)
    }

    func lifeBool(_ key: String) -> Bool? {
        if let flag = self[key]?.boolValue {
            return flag
        }
        switch self[key]?.stringValue?.lowercased() {
        case "true":
            return true
        case "false":
            return false
        default:
            return nil
        }
    }

    func lifeStrings(_ key: String) -> [String]? {
        guard let values = self[key]?.arrayValue else {
            return lifeString(key).map { value in
                [value]
            }
        }
        let strings = values.compactMap { value in
            value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { value in
            !value.isEmpty
        }
        return strings.isEmpty ? nil : strings
    }

    func lifeNumbers(_ key: String) -> [Double]? {
        guard let values = self[key]?.arrayValue else {
            return lifeNumber(key).map { value in
                [value]
            }
        }
        return values.compactMap { value in
            value.numberValue ?? value.stringValue.flatMap(Double.init)
        }
    }

    /// 字段是否被显式置空（`null`、`""` 或 `"none"`），用于「清掉到期时间 / 重复规则」。
    func lifeIsCleared(_ key: String) -> Bool {
        guard let value = self[key] else {
            return false
        }
        if case .null = value {
            return true
        }
        if let text = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return text.isEmpty || text == "none"
        }
        return false
    }
}

// MARK: - Dates

/// 解析出来的时间：`isDateOnly` 表示只给了日期（全天 / 只有到期日的提醒）。
struct LifeDateValue: Sendable, Equatable {
    let date: Date
    let isDateOnly: Bool
}

/// 时间的读写口径：输入接受带时区的 ISO 8601、不带时区的本地时间（按 `timeZone` 理解）和纯日期；
/// 输出一律是带时区偏移的 ISO 8601，外加星期几，减少模型自己推算日期出错。
struct LifeDateCodec: Sendable {
    let timeZone: TimeZone
    let calendar: Calendar

    init(timeZone: TimeZone = .current) {
        self.timeZone = timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
    }

    private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    func parse(_ text: String) -> LifeDateValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        for options in [
            ISO8601DateFormatter.Options.withInternetDateTime,
            [.withInternetDateTime, .withFractionalSeconds]
        ] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: trimmed) {
                return LifeDateValue(date: date, isDateOnly: false)
            }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return LifeDateValue(date: date, isDateOnly: false)
            }
        }
        formatter.dateFormat = "yyyy-MM-dd"
        if let date = formatter.date(from: trimmed) {
            return LifeDateValue(date: calendar.startOfDay(for: date), isDateOnly: true)
        }
        return nil
    }

    func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    func formatDay(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func weekday(_ date: Date) -> String {
        let index = calendar.component(.weekday, from: date) - 1
        return Self.weekdays[max(0, min(6, index))]
    }

    /// 「HH:mm」→ 当天的分钟数。
    static func minutesOfDay(_ text: String) -> Int? {
        let parts = text.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...24).contains(hour), (0..<60).contains(minute) else {
            return nil
        }
        let total = hour * 60 + minute
        return total <= 24 * 60 ? total : nil
    }

    /// 工具结果顶部的「现在」，模型据此理解「明天」「下周三」。
    func nowSummary(_ now: Date = Date()) -> [String: JSONValue] {
        [
            "now": .string(format(now)),
            "today": .string("\(formatDay(now)) \(weekday(now))"),
            "time_zone": .string(timeZone.identifier)
        ]
    }

    func required(_ arguments: [String: JSONValue], _ key: String) throws -> LifeDateValue {
        guard let text = arguments.lifeString(key) else {
            throw LifeToolFailure("Missing '\(key)'. Use ISO 8601, e.g. 2026-12-02T09:00:00+08:00, or a date like 2026-12-02.")
        }
        return try parsed(text, key: key)
    }

    func optional(_ arguments: [String: JSONValue], _ key: String) throws -> LifeDateValue? {
        guard let text = arguments.lifeString(key), text.lowercased() != "none" else {
            return nil
        }
        return try parsed(text, key: key)
    }

    private func parsed(_ text: String, key: String) throws -> LifeDateValue {
        guard let value = parse(text) else {
            throw LifeToolFailure("Invalid '\(key)': '\(text)'. Use ISO 8601, e.g. 2026-12-02T09:00:00+08:00, or a date like 2026-12-02.")
        }
        return value
    }
}

// MARK: - Recurrence

/// 重复规则的参数形态：`{frequency, interval, days_of_week, end_date, count}`。
struct LifeRecurrence: Sendable, Equatable {
    enum Frequency: String, Sendable, CaseIterable {
        case daily
        case weekly
        case monthly
        case yearly

        var ekValue: EKRecurrenceFrequency {
            switch self {
            case .daily:
                return .daily
            case .weekly:
                return .weekly
            case .monthly:
                return .monthly
            case .yearly:
                return .yearly
            }
        }
    }

    static let weekdayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    var frequency: Frequency
    var interval: Int
    /// 1 = 周日 … 7 = 周六（EKWeekday 的取值）。
    var weekdays: [Int]
    var endDate: Date?
    var count: Int?

    static func parse(_ value: JSONValue?, codec: LifeDateCodec) throws -> LifeRecurrence? {
        guard let value else {
            return nil
        }
        if let shorthand = value.stringValue?.lowercased(), let frequency = Frequency(rawValue: shorthand) {
            return LifeRecurrence(frequency: frequency, interval: 1, weekdays: [], endDate: nil, count: nil)
        }
        guard let object = value.objectValue else {
            throw LifeToolFailure("Invalid 'recurrence'. Use {frequency: daily|weekly|monthly|yearly, interval, days_of_week, end_date, count}.")
        }
        guard let raw = object.lifeString("frequency")?.lowercased(), let frequency = Frequency(rawValue: raw) else {
            throw LifeToolFailure("'recurrence.frequency' must be one of daily, weekly, monthly, yearly.")
        }
        let interval = Int(object.lifeNumber("interval") ?? 1)
        guard interval >= 1 else {
            throw LifeToolFailure("'recurrence.interval' must be 1 or more.")
        }
        var weekdays: [Int] = []
        for name in object.lifeStrings("days_of_week") ?? [] {
            guard let index = weekdayNames.firstIndex(of: String(name.lowercased().prefix(3))) else {
                throw LifeToolFailure("Invalid weekday '\(name)' in 'recurrence.days_of_week'. Use mon, tue, wed, thu, fri, sat, sun.")
            }
            weekdays.append(index + 1)
        }
        let endDate = try codec.optional(object, "end_date")?.date
        let count = object.lifeNumber("count").map { value in
            Int(value)
        }
        if let count, count < 1 {
            throw LifeToolFailure("'recurrence.count' must be 1 or more.")
        }
        guard endDate == nil || count == nil else {
            throw LifeToolFailure("Give 'recurrence.end_date' or 'recurrence.count', not both.")
        }
        return LifeRecurrence(frequency: frequency, interval: interval, weekdays: weekdays, endDate: endDate, count: count)
    }

    var rule: EKRecurrenceRule {
        let end: EKRecurrenceEnd?
        if let endDate {
            end = EKRecurrenceEnd(end: endDate)
        } else if let count {
            end = EKRecurrenceEnd(occurrenceCount: count)
        } else {
            end = nil
        }
        let days = weekdays.compactMap { value in
            EKWeekday(rawValue: value).map { weekday in
                EKRecurrenceDayOfWeek(weekday)
            }
        }
        return EKRecurrenceRule(
            recurrenceWith: frequency.ekValue,
            interval: interval,
            daysOfTheWeek: days.isEmpty ? nil : days,
            daysOfTheMonth: nil,
            monthsOfTheYear: nil,
            weeksOfTheYear: nil,
            daysOfTheYear: nil,
            setPositions: nil,
            end: end
        )
    }

    static func describe(_ rule: EKRecurrenceRule, codec: LifeDateCodec) -> JSONValue {
        var object: [String: JSONValue] = [
            "interval": .number(Double(rule.interval))
        ]
        switch rule.frequency {
        case .daily:
            object["frequency"] = .string("daily")
        case .weekly:
            object["frequency"] = .string("weekly")
        case .monthly:
            object["frequency"] = .string("monthly")
        case .yearly:
            object["frequency"] = .string("yearly")
        @unknown default:
            object["frequency"] = .string("other")
        }
        if let days = rule.daysOfTheWeek, !days.isEmpty {
            object["days_of_week"] = .array(days.map { day in
                .string(weekdayNames[max(0, min(6, day.dayOfTheWeek.rawValue - 1))])
            })
        }
        if let end = rule.recurrenceEnd {
            if let date = end.endDate {
                object["end_date"] = .string(codec.format(date))
            } else if end.occurrenceCount > 0 {
                object["count"] = .number(Double(end.occurrenceCount))
            }
        }
        return .object(object)
    }
}

/// 更新时的三种意图：不动、清掉、改成新值。
enum LifeFieldUpdate<Value: Sendable>: Sendable {
    case keep
    case clear
    case set(Value)
}

// MARK: - Alarms

enum LifeAlarms {
    /// 「提前 N 分钟」→ 相对提醒；0 表示准点。
    static func relative(minutesBefore: [Double]) throws -> [EKAlarm] {
        try minutesBefore.map { minutes in
            guard minutes >= 0, minutes <= 60 * 24 * 60 else {
                throw LifeToolFailure("'alarms_minutes_before' values must be between 0 and 86400 (60 days).")
            }
            return EKAlarm(relativeOffset: -minutes * 60)
        }
    }

    static func describe(_ alarms: [EKAlarm]?, codec: LifeDateCodec) -> JSONValue? {
        guard let alarms, !alarms.isEmpty else {
            return nil
        }
        return .array(alarms.map { alarm in
            var object: [String: JSONValue] = [:]
            if let date = alarm.absoluteDate {
                object["at"] = .string(codec.format(date))
            } else {
                object["minutes_before"] = .number((-alarm.relativeOffset / 60).rounded())
            }
            if let location = alarm.structuredLocation {
                object["location"] = .string(location.title ?? "")
                object["proximity"] = .string(alarm.proximity == .leave ? "leave" : "arrive")
            }
            return .object(object)
        })
    }
}

/// 到达 / 离开某地时提醒。坐标是 WGS84（GPS）；地图类宿主自己的坐标系要先转换。
struct LifeLocationTrigger: Sendable, Equatable {
    var title: String
    var latitude: Double
    var longitude: Double
    var radius: Double
    var leaving: Bool

    static func parse(_ value: JSONValue?) throws -> LifeLocationTrigger? {
        guard let object = value?.objectValue else {
            return nil
        }
        guard let title = object.lifeString("title"),
              let latitude = object.lifeNumber("latitude"),
              let longitude = object.lifeNumber("longitude") else {
            throw LifeToolFailure("'location_trigger' needs title, latitude and longitude (WGS84).")
        }
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw LifeToolFailure("'location_trigger' latitude/longitude out of range.")
        }
        let proximity = object.lifeString("proximity")?.lowercased() ?? "arrive"
        guard proximity == "arrive" || proximity == "leave" else {
            throw LifeToolFailure("'location_trigger.proximity' must be arrive or leave.")
        }
        let radius = object.lifeNumber("radius_m") ?? 100
        return LifeLocationTrigger(
            title: title,
            latitude: latitude,
            longitude: longitude,
            radius: max(50, min(radius, 10_000)),
            leaving: proximity == "leave"
        )
    }

    var alarm: EKAlarm {
        let location = EKStructuredLocation(title: title)
        location.geoLocation = CLLocation(latitude: latitude, longitude: longitude)
        location.radius = radius
        let alarm = EKAlarm()
        alarm.structuredLocation = location
        alarm.proximity = leaving ? .leave : .enter
        return alarm
    }
}

// MARK: - Free time

enum LifeFreeSlots {
    /// 在 `range` 里扣掉 `busy`，返回不短于 `minimumDuration` 的空档。
    /// `dailyWindow` 是每天可用的分钟区间（如 9:00–18:00 → 540...1080），nil 表示整天都算。
    static func compute(
        busy: [DateInterval],
        within range: DateInterval,
        minimumDuration: TimeInterval,
        dailyWindow: ClosedRange<Int>?,
        calendar: Calendar,
        limit: Int
    ) -> [DateInterval] {
        let merged = merge(busy)
        var result: [DateInterval] = []
        for window in windows(in: range, dailyWindow: dailyWindow, calendar: calendar) {
            var cursor = window.start
            for interval in merged where interval.end > window.start && interval.start < window.end {
                if interval.start > cursor {
                    append(DateInterval(start: cursor, end: min(interval.start, window.end)), minimumDuration, &result)
                }
                cursor = max(cursor, interval.end)
                if cursor >= window.end {
                    break
                }
            }
            if cursor < window.end {
                append(DateInterval(start: cursor, end: window.end), minimumDuration, &result)
            }
            if result.count >= limit {
                return Array(result.prefix(limit))
            }
        }
        return result
    }

    private static func append(_ interval: DateInterval, _ minimum: TimeInterval, _ result: inout [DateInterval]) {
        if interval.duration >= max(minimum, 1) {
            result.append(interval)
        }
    }

    private static func merge(_ intervals: [DateInterval]) -> [DateInterval] {
        let sorted = intervals.sorted { lhs, rhs in
            lhs.start < rhs.start
        }
        var merged: [DateInterval] = []
        for interval in sorted {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    private static func windows(
        in range: DateInterval,
        dailyWindow: ClosedRange<Int>?,
        calendar: Calendar
    ) -> [DateInterval] {
        guard let dailyWindow else {
            return [range]
        }
        var windows: [DateInterval] = []
        var day = calendar.startOfDay(for: range.start)
        while day < range.end {
            let start = day.addingTimeInterval(TimeInterval(dailyWindow.lowerBound * 60))
            let end = day.addingTimeInterval(TimeInterval(dailyWindow.upperBound * 60))
            let clippedStart = max(start, range.start)
            let clippedEnd = min(end, range.end)
            if clippedEnd > clippedStart {
                windows.append(DateInterval(start: clippedStart, end: clippedEnd))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else {
                break
            }
            day = next
        }
        return windows
    }
}

// MARK: - Output

enum LifeText {
    /// 列表里的备注只给开头，完整内容用 get 取。
    static func truncated(_ text: String?, limit: Int = 200) -> String? {
        guard let text, !text.isEmpty else {
            return nil
        }
        guard text.count > limit else {
            return text
        }
        return String(text.prefix(limit)) + "…"
    }
}
