#if canImport(UIKit)
import Foundation

/// 设置页的可编辑列表。只管理本页的选择、排序和筛选，测速任务及其持久化由 Core 管理。
struct AppAgentModelList {
    /// 单条模型（模型 × 协议）的实测状态。
    enum ProbeState {
        case untested
        case testing
        /// 可用，附首 token 返回时长（秒）。
        case available(AppAgentModelAvailability)
        /// 不可用，附简短原因。
        case unavailable(String)

        init(_ result: AppAgentModelAvailability) {
            self = result.isAvailable ? .available(result) : .unavailable(result.failureReason ?? "不可用")
        }
    }

    /// 模型行的可编辑工作态：候选（模型 id + 协议）、是否勾选启用、实测状态。
    struct Row {
        var candidate: AppAgentModelCandidate
        let version: [Int]
        var selectionOrder: Int?

        init(candidate: AppAgentModelCandidate, selectionOrder: Int? = nil,
             supportsExplicitPromptCaching: Bool = false, inputModalities: [String]? = nil) {
            self.candidate = candidate
            self.version = candidate.version
            self.selectionOrder = selectionOrder
            self.supportsExplicitPromptCaching = supportsExplicitPromptCaching
            self.inputModalities = inputModalities
        }

        var failed: Bool {
            if case .unavailable = probe {
                return true
            }
            return false
        }

        var probeCandidate: AppAgentModelCandidate {
            var target = candidate
            if let inputModalities {
                target.declaredImageInput = inputModalities.contains("image")
            }
            return target
        }

        var imageCheck: AppAgentModelAvailability.ImageCheck {
            let result: AppAgentModelAvailability?
            if case .available(let measured) = probe {
                result = measured
            } else {
                result = nil
            }
            return ModelImageSupport.status(inputModalities: inputModalities,
                                            catalog: candidate.declaredImageInput, result: result)
        }

        var supportsImages: Bool {
            !failed && imageCheck == .verified
        }

        var imageOnly: Bool {
            if case .available(let result) = probe, result.currentImageCheck == .verified {
                return result.imageOnly
            }
            return false
        }

        var imageLabel: String {
            if failed {
                return "图片未确认"
            }
            switch imageCheck {
            case .verified:
                if imageOnly {
                    return "支持图片 · 联合调用未验证"
                }
                return "支持图片"
            case .unsupported: return "不支持图片"
            case .unconfirmed: return "图片未确认"
            case .untested:
                if case .testing = probe {
                    return "图片检测中…"
                }
                return "图片待测"
            }
        }

        var enabled: Bool {
            selectionOrder != nil
        }

        let supportsExplicitPromptCaching: Bool
        let inputModalities: [String]?
        var probe: ProbeState = .untested
    }

    private(set) var rows: [Row]
    // 搜索只投影行下标，不复制选择和测速状态。
    private(set) var matches: [Int]?

    init(_ settings: AppAgentEndpointSettings) {
        rows = settings.normalized.enabledModels.enumerated().map { index, ref in
            Row(candidate: .init(modelId: ref.modelId, apiProtocol: ref.apiProtocol),
                selectionOrder: index, supportsExplicitPromptCaching: ref.supportsExplicitPromptCaching,
                inputModalities: ref.inputModalities)
        }
    }

    var visibleModelCount: Int {
        matches?.count ?? rows.count
    }

    var selectedRows: [Row] {
        rows.filter(\.enabled).sorted { left, right in
            (left.selectionOrder ?? 0) < (right.selectionOrder ?? 0)
        }
    }

    func rank(of row: Row) -> Int? {
        guard let order = row.selectionOrder else {
            return nil
        }
        return rows.lazy.compactMap(\.selectionOrder).filter {
            $0 < order
        }.count
    }

    private var nextSelectionOrder: Int {
        (rows.compactMap(\.selectionOrder).max() ?? -1) + 1
    }

    var enabledModels: [AppAgentModelRef] {
        selectedRows.map {
            AppAgentModelRef(modelId: $0.candidate.modelId, apiProtocol: $0.candidate.apiProtocol,
                             supportsExplicitPromptCaching: $0.supportsExplicitPromptCaching,
                             inputModalities: $0.inputModalities)
        }
    }

    mutating func toggle(_ index: Int) {
        rows[index].selectionOrder = rows[index].enabled ? nil : nextSelectionOrder
    }

    mutating func select(_ candidate: AppAgentModelCandidate) {
        if let index = rows.firstIndex(where: {
            $0.candidate == candidate
        }) {
            if !rows[index].enabled {
                toggle(index)
            }
        } else {
            rows.append(Row(candidate: candidate, selectionOrder: nextSelectionOrder))
        }
    }

    mutating func move(from source: Int, to destination: Int) {
        let moved = rows.remove(at: source)
        rows.insert(moved, at: destination)
        for index in rows.indices where rows[index].enabled {
            rows[index].selectionOrder = index
        }
    }

    mutating func prioritize(_ candidates: [AppAgentModelCandidate]) {
        let priority = Set(candidates)
        rows = rows.filter {
            priority.contains($0.candidate)
        } + rows.filter {
            !priority.contains($0.candidate)
        }
    }

    mutating func refreshCatalog(_ candidates: [AppAgentModelCandidate]) {
        let available = Set(candidates)
        rows.removeAll {
            !$0.enabled && !available.contains($0.candidate)
        }
        merge(candidates)
        for index in rows.indices where !available.contains(rows[index].candidate) {
            rows[index].probe = .unavailable("未在当前列表中找到")
        }
    }

    func testCandidates(selectedOnly: Bool) -> [AppAgentModelCandidate] {
        if selectedOnly {
            return selectedRows.map(\.probeCandidate)
        }
        if let matches {
            return matches.map {
                rows[$0].probeCandidate
            }
        }
        return rows.map(\.probeCandidate)
    }

    mutating func startTesting(_ candidates: [AppAgentModelCandidate]) {
        let targets = Set(candidates)
        for index in rows.indices where targets.contains(rows[index].candidate) {
            rows[index].probe = .testing
        }
    }

    mutating func stopTesting(clearResults: Bool) {
        for index in rows.indices {
            if clearResults {
                rows[index].probe = .untested
            }
            else if case .testing = rows[index].probe {
                rows[index].probe = .untested
            }
        }
    }

    mutating func record(_ result: AppAgentModelAvailability) -> Int? {
        guard let index = rows.firstIndex(where: {
            $0.candidate == result.candidate
        }),
              case .testing = rows[index].probe else {
            return nil
        }
        rows[index].probe = ProbeState(result)
        return index
    }

    mutating func apply(_ snapshot: ModelProbeSnapshot) {
        for index in rows.indices {
            let candidate = rows[index].candidate
            if let result = snapshot.results[candidate] {
                rows[index].probe = ProbeState(result)
            } else {
                rows[index].probe = snapshot.testing.contains(candidate) ? .testing : .untested
            }
        }
    }

    /// 合并探查结果：已有条目保留用户勾选，新条目默认未勾选。
    mutating func merge(_ candidates: [AppAgentModelCandidate]) {
        let metadata = Dictionary(candidates.map {
            ($0, $0)
        }, uniquingKeysWith: { first, _ in
            first
        })
        for index in rows.indices {
            if let refreshed = metadata[rows[index].candidate] {
                rows[index].candidate = refreshed
            }
        }
        var known = Set(rows.map(\.candidate))
        for candidate in candidates where known.insert(candidate).inserted {
            rows.append(Row(candidate: candidate))
        }
    }

    mutating func sort(byLatency: Bool, live: Bool) {
        func latency(_ row: Row) -> TimeInterval {
            if case .available(let result) = row.probe,
               let value = result.firstTokenLatency, value.isFinite, value >= 0 {
                return value
            }
            return .infinity
        }
        rows = rows.enumerated().sorted { lhs, rhs in
            if let left = lhs.element.selectionOrder, let right = rhs.element.selectionOrder {
                return left < right
            }
            if lhs.element.enabled != rhs.element.enabled {
                return lhs.element.enabled
            }
            guard byLatency else {
                return lhs.offset < rhs.offset
            }
            let left = latency(lhs.element)
            let right = latency(rhs.element)
            if left != right {
                return left < right
            }
            if live {
                let leftFailed = lhs.element.failed
                let rightFailed = rhs.element.failed
                if leftFailed != rightFailed {
                    return rightFailed
                }
                let left = lhs.element.version
                let right = rhs.element.version
                if left != right {
                    return right.lexicographicallyPrecedes(left)
                }
            }
            return lhs.offset < rhs.offset
        }.map {
            $0.element
        }
    }

    /// 同分沿用列表顺序。允许用空格组合模型名片段与协议，如「gpt mini responses」。
    mutating func filter(_ input: String, keepingOrder: Bool, imagesOnly: Bool = false) {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard imagesOnly || !query.isEmpty else {
            matches = nil
            return
        }
        let words = query.split(whereSeparator: \.isWhitespace)
        var buckets = Array(repeating: [Int](), count: 5)
        for (index, row) in rows.enumerated() {
            if imagesOnly && !row.supportsImages {
                continue
            }
            let name = row.candidate.modelId.lowercased()
            let proto = Self.protocolDisplayName(row.candidate.apiProtocol).lowercased()
            let rank: Int
            if !keepingOrder && name == query {
                rank = 0
            } else if !keepingOrder && name.hasPrefix(query) {
                rank = 1
            } else if !keepingOrder && name.split(whereSeparator: {
                !$0.isLetter && !$0.isNumber
            })
                .contains(where: {
                    $0.hasPrefix(query)
                }) {
                rank = 2
            } else if !keepingOrder && words.allSatisfy({
                name.contains($0)
            }) {
                rank = 3
            } else {
                guard words.allSatisfy({
                    name.contains($0) || proto.contains($0)
                }) else {
                    continue
                }
                rank = 4
            }
            buckets[rank].append(index)
        }
        matches = buckets.flatMap {
            $0
        }
    }

    static func protocolDisplayName(_ p: APIProtocol) -> String {
        switch p {
        case .anthropicMessages: return "Anthropic"
        case .openaiCompletions: return "Chat Completions"
        case .openaiResponses: return "Responses"
        default: return p.rawValue
        }
    }
}
#endif
