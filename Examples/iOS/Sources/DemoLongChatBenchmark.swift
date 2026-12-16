#if APPAGENT_LONG_CHAT_BENCHMARK
import BOUIKit
import OSLog
import UIKit

@MainActor
final class DemoLongChatBenchmark {
    private struct Refresh {
        let start: CFTimeInterval
        let end: CFTimeInterval
        let parses: Int
        let breakdown: AppAgentChatBenchmarkHooks.Breakdown
    }

    private static let signposts = OSSignposter(subsystem: "com.appagent.demo.benchmark", category: .pointsOfInterest)
    private static weak var active: DemoLongChatBenchmark?
    static let usesImmediateRefresh = ProcessInfo.processInfo.arguments.contains("-long-chat-immediate")
    static let usesUnthrottledFrames = ProcessInfo.processInfo.arguments.contains("-long-chat-frames")
    static let uses33msRefresh = ProcessInfo.processInfo.arguments.contains("-long-chat-33ms")
    static let usesSharedMarkdown = !ProcessInfo.processInfo.arguments.contains("-long-chat-no-shared-markdown")
    static let usesTailReplyFooter = !ProcessInfo.processInfo.arguments.contains("-long-chat-table-tail")

    private var frameTimes: [CFTimeInterval] = []
    private var refreshTimes: [Refresh] = []
    private var markdownParses = 0
    private var terminalAppliedAt: CFTimeInterval?
    private var expectedText = ""
    private var reportLines: [String] = []

    static func beginRefresh() -> (time: CFTimeInterval, parses: Int)? {
        guard let active else {
            return nil
        }
        AppAgentChatBenchmarkHooks.beginBreakdown()
        return (CACurrentMediaTime(), active.markdownParses)
    }

    static func endRefresh(_ start: (time: CFTimeInterval, parses: Int)?) {
        guard let start, let active else {
            return
        }
        let end = CACurrentMediaTime()
        let breakdown = AppAgentChatBenchmarkHooks.finishBreakdown()
        active.refreshTimes.append(Refresh(start: start.time, end: end, parses: active.markdownParses - start.parses,
                                           breakdown: breakdown))
    }

    static func recordMarkdownParse() {
        active?.markdownParses += 1
    }

    static func recordTerminal(_ message: ChatMessage?) {
        guard let active, active.terminalAppliedAt == nil, let message,
              message.status == .complete, message.text == active.expectedText else {
                  return
              }
        active.terminalAppliedAt = CACurrentMediaTime()
    }

    static func run(in scene: UIWindowScene, retainUI: (AgentUI) -> Void) async {
        UIApplication.shared.isIdleTimerDisabled = true
        let benchmark = DemoLongChatBenchmark()
        active = benchmark
        AppAgentChatBenchmarkHooks.refreshInterval = usesUnthrottledFrames ? 0
            : uses33msRefresh ? 1.0 / 30 : AppAgentStreamingTextFrame.defaultInterval
        AppAgentChatBenchmarkHooks.immediateRefresh = usesImmediateRefresh
        AppAgentChatBenchmarkHooks.sharesMarkdown = usesSharedMarkdown
        AppAgentChatBenchmarkHooks.usesTailReplyFooter = usesTailReplyFooter
        AppAgentChatBenchmarkHooks.beginRefresh = beginRefresh
        AppAgentChatBenchmarkHooks.endRefresh = endRefresh
        AppAgentChatBenchmarkHooks.recordMarkdownParse = recordMarkdownParse
        AppAgentChatBenchmarkHooks.recordTerminal = recordTerminal
        defer {
            active = nil
            AppAgentChatBenchmarkHooks.beginRefresh = nil
            AppAgentChatBenchmarkHooks.endRefresh = nil
            AppAgentChatBenchmarkHooks.recordMarkdownParse = nil
            AppAgentChatBenchmarkHooks.recordTerminal = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            try await benchmark.replay(in: scene, retainUI: retainUI)
        } catch {
            benchmark.emit("LONGCHAT ERROR \(error)")
        }
    }

    private func replay(in scene: UIWindowScene, retainUI: (AgentUI) -> Void) async throws {
        let arguments = ProcessInfo.processInfo.arguments
        let fixture = DemoLongChatFeed.Fixture.allCases.first {
            arguments.contains("-long-chat-\($0.rawValue)")
        } ?? .short
        let feed = DemoLongChatFeed(fixture: fixture)
        expectedText = feed.expectedText
        let providers = ModelProviderCentral()
        await providers.register(name: feed.name, provider: feed)
        let agent = AIAgent(
            id: "local-long-chat-benchmark",
            profile: AIAgentProfile(promptBuilders: [], autoPersist: false, registerBuiltInTools: false),
            toolCentral: ToolCentral(),
            providerCentral: providers,
            modelPolicy: ModelPolicy("\(feed.name)/replay"),
            memoryStorage: InMemoryMemoryStorage(),
            sessionStorage: InMemorySessionStorage(),
            sessionSelectionStore: BenchmarkSessionSelection()
        )
        let ui = try await AgentUI.start(in: scene, agent: agent)
        guard let session = ui.session else {
            throw BenchmarkError.missingSession
        }
        retainUI(ui)
        ui.show()
        let controller = ui.viewController
        controller.chatPanelCoordinator.move(to: .full, animated: false)
        let turns = arguments.contains("-long-chat-small-history") ? 500 : 5_000
        let history: [AIAgentMessage] = (1...turns).flatMap { turn in
            [
                AIAgentMessage(role: .user, content: [.text("回放历史问题 \(turn)")], turnID: turn),
                AIAgentMessage(role: .assistant, content: [.text("这里是**离线生成**的历史回复。")], turnID: turn)
            ]
        }
        let link = CADisplayLink(target: self, selector: #selector(onFrame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        defer {
            link.invalidate()
        }
        let mode = Self.usesImmediateRefresh ? "immediate" : Self.usesUnthrottledFrames ? "coalesced"
            : Self.uses33msRefresh ? "33ms" : "default"
        emit("LONGCHAT config mode=\(mode) refresh_interval=\(AppAgentChatBenchmarkHooks.refreshInterval) tail_footer=\(Self.usesTailReplyFooter) shared_markdown=\(Self.usesSharedMarkdown) fixture=\(fixture.rawValue) chars=\(expectedText.count) history=\(history.count) displayHz=60 maxHz=\(scene.screen.maximumFramesPerSecond) breakdown=exclusive")

        for round in 0...3 {
            session.clearHistory()
            session.updateMessages(history)
            controller.reloadFromSession(forceScrollToBottom: true, reason: .browsing)
            controller.view.layoutIfNeeded()
            guard controller.chatMessages.count == history.count else {
                throw BenchmarkError.invalidHistory
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)

            if round != 0 {
                let idle = CACurrentMediaTime()
                let signpost = Self.signposts.beginInterval("Idle", id: Self.signposts.makeSignpostID(), "\(round)")
                try await Task.sleep(nanoseconds: 1_500_000_000)
                Self.signposts.endInterval("Idle", signpost)
                report(round: round, phase: "idle", from: idle, to: CACurrentMediaTime())
            }

            frameTimes.removeAll(keepingCapacity: true)
            refreshTimes.removeAll(keepingCapacity: true)
            terminalAppliedAt = nil
            await feed.schedule.reset()
            emit("LONGCHAT round=\(round) replay-start time=\(CACurrentMediaTime())")
            let signpost = Self.signposts.beginInterval("Replay", id: Self.signposts.makeSignpostID(), "\(round)")
            controller.sendMessage(text: "请回放固定流式回复。")
            let deadline = CACurrentMediaTime() + 20
            while CACurrentMediaTime() < deadline {
                if !session.isRunning, controller.chatMessages.last?.status == .complete,
                   controller.chatMessages.last?.text == expectedText,
                   controller.chatMessages.count == history.count + 2 {
                    break
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            Self.signposts.endInterval("Replay", signpost)
            guard !session.isRunning, controller.chatMessages.last?.status == .complete,
                  controller.chatMessages.last?.text == expectedText,
                  controller.chatMessages.count == history.count + 2,
                  let range = await feed.schedule.range, let done = await feed.schedule.done,
                  let terminalAppliedAt else {
                      throw BenchmarkError.incompleteReplay
                  }
            report(round: round, phase: "stream", from: range.lowerBound, to: range.upperBound,
                   terminalLatency: (terminalAppliedAt - done) * 1000)
        }
        try verifyTailLayout(in: controller.chatPanelView.listView, historyCount: history.count)
        emit("LONGCHAT COMPLETE")
    }

    /// Runs after timing so the scroll and text geometry checks do not affect the samples.
    private func verifyTailLayout(in list: AppAgentChatMessageListView, historyCount: Int) throws {
        guard let table = list.participantScrollView as? UITableView else {
            throw BenchmarkError.tailLayout("table")
        }
        let question = ChatMessage(role: .user, text: "尾回复滚动验收")
        let reply = ChatMessage(role: .assistant, text: "开始", status: .streaming)
        let index = historyCount + 1
        list.setMessages(Array(list.messages.prefix(historyCount)) + [question, reply])
        list.layoutIfNeeded()
        table.layoutIfNeeded()
        let initial = list.messageFrame(at: index)
        let tolerance = 1 / max(table.traitCollection.displayScale, 1)
        guard table.numberOfRows(inSection: 0) == index + (Self.usesTailReplyFooter ? 0 : 1),
              abs(table.bo_maximumContentOffsetY - table.contentOffset.y) <= tolerance else {
            throw BenchmarkError.tailLayout("initial presentation")
        }

        let firstText = String(repeating: "**逐步增长**的正文。\n\n", count: 80)
        func grow(_ text: String) -> Int {
            AppAgentChatBenchmarkHooks.beginBreakdown()
            list.updateMessage(text: text, status: .streaming, messageID: reply.id)
            table.layoutIfNeeded()
            return AppAgentChatBenchmarkHooks.finishBreakdown().heightRequests
        }
        let pinnedHeightRequests = grow(firstText)
        let firstGrowth = list.messageFrame(at: index)
        guard firstGrowth.height > initial.height,
              abs(table.bo_maximumContentOffsetY - table.contentOffset.y) <= tolerance else {
            throw BenchmarkError.tailLayout("follow bottom")
        }

        let row = historyCount / 2
        let path = IndexPath(row: row, section: 0)
        let anchor = list.messageFrame(at: row).minY + 17
        table.setContentOffset(CGPoint(x: 0, y: anchor), animated: false)
        table.layoutIfNeeded()
        let longText = firstText + String(repeating: "继续增长的段落。\n\n", count: 80) + "最后一行"
        let anchoredHeightRequests = grow(longText)
        guard table.indexPathsForVisibleRows?.min() == path,
              abs(table.contentOffset.y - anchor) <= tolerance,
              list.messageFrame(at: index).height > firstGrowth.height else {
            throw BenchmarkError.tailLayout("history anchor")
        }

        list.scrollToBottom(animated: false)
        table.layoutIfNeeded()
        guard let cell = list.visibleMessageCell(at: index) else {
            throw BenchmarkError.tailLayout("tail cell")
        }
        cell.layoutIfNeeded()
        let textView = cell.messageTextView
        textView.layoutIfNeeded()
        let caret = textView.convert(textView.caretRect(for: textView.endOfDocument), to: table)
        let viewport = table.bounds.inset(by: table.adjustedContentInset)
        guard textView.text == AppAgentMarkdown.attributed(
            longText, baseFont: .systemFont(ofSize: 15), color: AppAgentAppearance.primaryText
        ).string, caret.height > 0, caret.maxY <= list.messageFrame(at: index).maxY + tolerance,
           viewport.intersects(caret) else {
            throw BenchmarkError.tailLayout("last line of long text")
        }
        list.updateMessage(text: longText, status: .complete, messageID: reply.id)
        list.releaseFinishedReplySpace()
        table.layoutIfNeeded()
        guard table.numberOfRows(inSection: 0) == index + 1,
              table.tableFooterView == nil,
              abs(table.bo_maximumContentOffsetY - table.contentOffset.y) <= tolerance,
              list.visibleMessageCell(at: index)?.messageTextView.text.hasSuffix("最后一行") == true else {
            throw BenchmarkError.tailLayout("terminal history row")
        }
        if Self.usesTailReplyFooter, pinnedHeightRequests != 0 || anchoredHeightRequests != 0 {
            throw BenchmarkError.tailLayout("history rows were measured after footer growth")
        }
        emit("LONGCHAT verify history=\(historyCount) tail_footer=\(Self.usesTailReplyFooter) anchor=pass follow=pass long_text=pass terminal=pass pinned_height_requests=\(pinnedHeightRequests) anchored_height_requests=\(anchoredHeightRequests)")
    }

    @objc private func onFrame(_ link: CADisplayLink) {
        frameTimes.append(link.timestamp)
    }

    private func report(round: Int, phase: String, from start: CFTimeInterval, to end: CFTimeInterval,
                        terminalLatency: Double? = nil) {
        let frames = frameTimes.filter {
            $0 >= start && $0 <= end
        }
        let intervals = zip(frames.dropFirst(), frames).map {
            ($0 - $1) * 1000
        }
        let missedVsyncs = intervals.reduce(0) { total, ms in
            total + max(0, Int((ms * 60 / 1000).rounded()) - 1)
        }
        let refreshes = refreshTimes.filter {
            $0.start >= start && $0.start <= end
        }
        let refresh = refreshes.map {
            ($0.end - $0.start) * 1000
        }
        let expectedCallbacks = Int(((end - start) * 60).rounded())
        let firstRefresh = refreshes.first.map {
            ($0.end - start) * 1000
        } ?? -1
        let bucketTotal = (frames.indices.dropFirst()).map { index in
            refreshes.reduce(0.0) { total, sample in
                total + max(0, min(sample.end, frames[index]) - max(sample.start, frames[index - 1]))
            } * 1000
        }
        let parseCount = refreshes.reduce(0) {
            $0 + $1.parses
        }
        emit("LONGCHAT round=\(round) phase=\(phase) start=\(start) end=\(end) frames=\(intervals.count) " +
              "frame_ms=\(Self.stats(intervals)) missed_vsyncs=\(missedVsyncs) " +
              "callbacks=\(frames.count) expected_callbacks=\(expectedCallbacks) first_refresh_ms=\(firstRefresh) " +
              "refresh_count=\(refresh.count) parse_count=\(parseCount) " +
              "refresh_ms=\(Self.stats(refresh)) refresh_per_interval_ms=\(Self.stats(bucketTotal)) " +
              "refresh_total_ms=\(refresh.reduce(0, +)) terminal_ms=\(terminalLatency ?? -1) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
        if phase == "stream" {
            reportBreakdown(round: round, refreshes: refreshes)
        }
    }

    private func reportBreakdown(round: Int, refreshes: [Refresh]) {
        let lines = refreshes.enumerated().map { index, refresh in
            let elapsed = refresh.end - refresh.start
            let value = refresh.breakdown
            let phases = AppAgentChatBenchmarkHooks.Phase.allCases.map { phase in
                "\(phase)_ms=\(Self.milliseconds(value.times[phase.rawValue]))"
            }.joined(separator: " ")
            let other = max(0, elapsed - value.times.reduce(0, +))
            return "LONGCHAT detail round=\(round) refresh=\(index + 1) total_ms=\(Self.milliseconds(elapsed)) " +
                "\(phases) other_ms=\(Self.milliseconds(other)) " +
                "height_requests=\(value.heightRequests) batches=\(value.batchUpdates) offset_writes=\(value.offsetWrites)"
        }
        if !lines.isEmpty {
            emit(lines.joined(separator: "\n"))
        }
    }

    private static func milliseconds(_ seconds: CFTimeInterval) -> String {
        String(format: "%.3f", seconds * 1000)
    }

    private func emit(_ line: String) {
        reportLines.append(line)
        print(line)
        fflush(nil)
        // 无线调试断开后可重连，只取这个合成回放产生的报告。
        if let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? reportLines.joined(separator: "\n").write(
                to: cache.appendingPathComponent("AppAgentLongChatBenchmark.txt"), atomically: true, encoding: .utf8
            )
        }
    }

    private static func stats(_ values: [Double]) -> String {
        let sorted = values.sorted()
        guard let last = sorted.last else {
            return "empty"
        }
        let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        return [median, sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1], last]
            .map {
                String(format: "%.3f", $0)
            }.joined(separator: ",")
    }

    private enum BenchmarkError: Error {
        case missingSession, invalidHistory, incompleteReplay
        case tailLayout(String)
    }
}

private struct BenchmarkSessionSelection: SessionSelectionStore {
    func selectedSessionID(agentID: String) -> String? {
        nil
    }
    func record(sessionID: String, agentID: String) {
    }
}

private struct DemoLongChatFeed: ModelProvider {
    enum Fixture: String, CaseIterable {
        case short, mixed, code

        var text: String {
            switch self {
            case .short:
                String(repeating: "**流式**文本逐步排版。\n\n", count: 90)
            case .mixed:
                (1...24).map { index in
                    "### 段落 \(index)\n\n说明 **格式** 和 [参考][ref]。\n\n- 甲\n- 乙\n\n| 项目 | 值 |\n| --- | --- |\n| A | B |\n\n```swift\nlet value = \(index)\n```\n\n"
                }.joined() + "[ref]: https://example.com/offline\n"
            case .code:
                "下面是一段完整的示例。\n\n```swift\n" + (1...64).map { index in
                    "func step\(index)(_ x: Int) -> Int {\n    return x + \(index)\n}\n\n"
                }.joined() + "```\n\n代码示例结束。"
            }
        }
    }

    actor Schedule {
        private(set) var range: ClosedRange<CFTimeInterval>?
        private(set) var done: CFTimeInterval?

        func reset() {
            range = nil
            done = nil
        }
        func record(start: CFTimeInterval, end: CFTimeInterval) {
            range = start...end
        }
        func recordDone(at time: CFTimeInterval) {
            done = time
        }
    }

    let schedule = Schedule()
    let name = "local-long-chat"
    let baseURL = "local://long-chat"
    let apiKey = ""
    let apiProtocol: APIProtocol = .anthropicMessages
    let customHeaders: [String: String] = [:]
    let models = [ModelSpec(id: "replay", contextWindow: 2_000_000)]
    let requestTimeout: TimeInterval = 20

    private static let chunkCount = 360
    let expectedText: String
    private let chunks: [String]

    init(fixture: Fixture) {
        expectedText = fixture.text
        let characters = Array(expectedText)
        chunks = (0..<Self.chunkCount).map { index in
            let start = index * characters.count / Self.chunkCount
            let end = (index + 1) * characters.count / Self.chunkCount
            return String(characters[start..<end])
        }
    }

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await Task.sleep(nanoseconds: 500_000_000)
                    // 使用绝对截止时刻，避免相对 sleep 的误差累计，令回放速率随负载漂移。
                    let start = CACurrentMediaTime()
                    for index in 0..<Self.chunkCount {
                        let target = start + Double(index) / 90
                        let remaining = target - CACurrentMediaTime()
                        if remaining > 0 {
                            try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                        }
                        try Task.checkCancellation()
                        continuation.yield(.textDelta(chunks[index]))
                    }
                    await schedule.record(start: start, end: CACurrentMediaTime())
                    try await Task.sleep(nanoseconds: 100_000_000)
                    await schedule.recordDone(at: CACurrentMediaTime())
                    continuation.yield(.done(stopReason: .endTurn))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
#endif
