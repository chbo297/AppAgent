#if canImport(UIKit)
import Foundation

/// Host supplies short, localized, user-safe text. The SDK never falls back to printing payloads.
public struct ToolActivitySummary: Equatable {
    public let title: String
    public let details: [String]
    public let priority: Int
    public let groupKey: String?

    public init(title: String, details: [String] = [], priority: Int = 0, groupKey: String? = nil) {
        func line(_ value: String) -> String {
            value.prefix(128).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        self.title = line(title)
        self.details = Array(details.map(line).filter {
            !$0.isEmpty
        }.prefix(2))
        self.priority = priority
        self.groupKey = groupKey
    }

    /// One batch of calls in declaration order. Key results by call ID, not completion order.
    public typealias Provider = @MainActor ([AppAgentActivityItem], Locale) -> [String: ToolActivitySummary]
}

extension AppAgentActivityItem {
    /// Live results use the original JSON. A stored receipt can end with the SDK's first-use guide.
    public var structuredResult: JSONValue? {
        guard state == .done, hasToolResult else {
            return nil
        }
        if let liveJSON {
            return liveJSON
        }
        guard let receipt, receipt.utf8.count <= 512 * 1024 else {
            return nil
        }
        let end = receipt.range(of: "\n\n--- \(title) usage guide (")?.lowerBound ?? receipt.endIndex
        return try? JSONDecoder().decode(JSONValue.self, from: Data(receipt[..<end].utf8))
    }

    var safeSummary: ToolActivitySummary {
        if state == .failed {
            return .init(title: ActivityCopy.text("这一步未能完成"))
        }
        if state == .done && !hasToolResult {
            return .init(title: ActivityCopy.text("未收到结果"))
        }
        if let summary, !summary.title.isEmpty {
            return summary
        }
        let key: String
        switch title {
        case "workspace": key = "准备展示结果"
        case "web_search": key = "搜索网页"
        case "web_fetch": key = "读取网页"
        case "file": key = "处理文件"
        case "memory": key = "处理记忆"
        case "screenshot": key = "查看屏幕"
        case "clarify": key = "确认需求"
        case "todo": key = "整理任务"
        case "skill": key = "查阅技能"
        case "app_ui": key = "查看应用界面"
        default: key = state == .running ? "正在处理…" : "已处理"
        }
        return .init(title: ActivityCopy.text(key))
    }
}

enum ActivityCopy {
    static func text(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: "AppAgentActivity")
    }
}

extension AppAgentActivityTimeline {
    @MainActor
    mutating func prepareSummaries(_ provider: ToolActivitySummary.Provider?, locale: Locale = .current) {
        guard let provider, !showsRawDetails else {
            return
        }
        for batch in Dictionary(grouping: items.indices.filter {
            items[$0].kind == .tool
        },
                                by: {
                                    items[$0].batch
                                }).values {
            let summaries = provider(batch.map {
                items[$0]
            }, locale)
            for index in batch {
                items[index].summary = summaries[items[index].id]
            }
        }
    }

    /// Shared by the ordinary chat header and Workspace. Never read diagnostic strings here.
    func runningSummary(actionsOnly: Bool = false) -> ToolActivitySummary {
        if requestProgress?.phase == .backoff {
            return .init(title: ActivityCopy.text("正在重试…"))
        }
        if let batch = items.last(where: {
            $0.kind == .tool
        })?.batch {
            let latest = items.filter {
                $0.kind == .tool && $0.batch == batch
            }
            let pending = latest.filter {
                $0.state == .running
            }
            // Tool calls arrive while the response is still streaming. Keep the latest
            // confirmed details during the next request, then yield to the new response.
            if pending.isEmpty && stage == .streaming {
                return .init(title: ActivityCopy.text("正在生成…"))
            }
            var actions = pending
            if actions.isEmpty {
                actions = latest.filter {
                    $0.state != .failed
                }
            }
            if actions.isEmpty {
                return .init(title: ActivityCopy.text("正在整理信息…"))
            }
            if let best = actions.map(\.safeSummary).max(by: {
                $0.priority < $1.priority
            }) {
                if pending.isEmpty && (stage == .requesting || actionsOnly) {
                    return .init(title: ActivityCopy.text("正在整理信息…"), details: actionsOnly ? [] : best.details)
                }
                return actionsOnly ? .init(title: best.title) : best
            }
        }
        let key: String
        switch stage {
        case .preparing: key = "正在准备…"
        case .streaming: key = "正在生成…"
        case .tooling: key = "正在处理…"
        default: key = "正在思考…"
        }
        return .init(title: ActivityCopy.text(key))
    }

    func displayTitle(expanded: Bool = false) -> String {
        if showsRawDetails {
            return headerTitle()
        }
        if failedStage != nil {
            return ""
        }
        guard isRunning else {
            return ActivityCopy.text(displayedFailedStage != nil ? "部分步骤未完成" : "处理过程")
        }
        if requestProgress?.phase != .backoff {
            if expanded, stage == .tooling {
                let pending = items.contains {
                    $0.kind == .tool && $0.state == .running
                }
                return ActivityCopy.text(pending ? "正在处理…" : "正在整理信息…")
            }
            if stage == .requesting, stepCount == 0 {
                let seconds = max(0, Int(Date().timeIntervalSince(requestStartedAt ?? startedAt)))
                return String(format: ActivityCopy.text("正在思考… · %d 秒"), seconds)
            }
        }
        return runningSummary().title
    }

    /// Expanded ordinary rows are also allow-listed. Raw arguments, reasoning and errors stay in diagnostics.
    var displayItems: [AppAgentActivityItem] {
        if showsRawDetails {
            return items
        }
        var rows: [AppAgentActivityItem] = []
        var previousDetail: String?
        for item in items {
            if item.kind == .thinking {
                continue
            }
            var row = item
            if item.kind == .tool {
                let summary = item.safeSummary
                row.title = summary.title
                row.detail = summary.details.joined(separator: "\n")
                defer {
                    previousDetail = row.detail
                }
                if let last = rows.last, last.kind == .tool, last.title == row.title,
                   last.state == row.state, last.batch == row.batch {
                    if previousDetail == row.detail {
                        continue
                    }
                    // Adjacent results may share a heading. Keep all their individual details.
                    if let group = summary.groupKey, last.summary?.groupKey == group,
                       !row.detail.isEmpty, !last.detail.isEmpty {
                        rows[rows.count - 1].detail += "\n" + row.detail
                        continue
                    }
                }
            }
            rows.append(row)
        }
        return rows
    }
}
#endif
