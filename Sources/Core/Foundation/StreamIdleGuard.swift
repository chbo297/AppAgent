//
//  StreamIdleGuard.swift
//  AppAgent
//

import Foundation

/// 给一条流套上「相邻两个元素之间的时间上界」。
///
/// ## 为什么需要它
///
/// SSE 流的失败模式不是抛错，而是**静默**：App 被切到后台，iOS 几秒后冻结进程，
/// socket 往往已经被系统或对端撕掉；回到前台时 `URLSession.bytes` 既不再吐字节、
/// 也不抛错，只能等 CFNetwork 的空闲超时（本工程默认 300s）兜底。用户看到的就是
/// 「一直转圈」。执行循环必须自己有一个上界，才能把「静默」翻译成一个可重试的错误。
///
/// ## 为什么用墙钟而不是单调时钟
///
/// 判据是 `Date()` 之差，**挂起时长要算进「没有进展」**：进程被冻结期间连接基本已经死了，
/// 回前台后越早判死越好。墙钟天然把挂起那段计入，所以回到前台的第一次 tick 就能判出来 ——
/// 这也是为什么不需要再挂一个 `willEnterForeground` 观察者去催一脚。
///
/// ## 责任边界
///
/// 「多久没进展算卡死」是执行策略，不是传输细节，所以看门狗在 `LLMExecutor` 这一侧包，
/// `ModelProvider` 只管搬字节。取消沿流向上传播：下游终止 → 中继任务取消 →
/// provider 的 `onTermination` → URLSession 任务取消，不会留下白烧 token 的连接。
enum StreamIdleGuard {

    /// One instance per model request, inherited by the provider task.
    /// Wire activity is diagnostic. Late keepalives can extend the initial wait within its cap. Only output resets stream idle time.
    final class Activity: Sendable {
        @TaskLocal static var current: Activity?

        struct Snapshot: Sendable {
            let startedAt = Date()
            var metrics = RequestMetrics()
            var networkStarted = false
            var timeouts = ModelRequestTimeouts()
            var lastSignalAt: Date?
            var uploadPendingSince: Date?

            // 只对能够报告上传进度的请求启用短连接预算。收到任何响应即退出这个阶段。
            var waitingForConnection: Bool {
                uploadPendingSince != nil && metrics.firstUpload == nil && metrics.headersReceived == nil
                    && firstLineAt == nil && firstContentAt == nil
            }
            var firstContentAt: Date?
            var firstLineAt: Date?
            var lineCount = 0
            var argumentFragments = 0
            var lastLineAt: Date?
            var lastArgumentsAt: Date?
            var lastEventAt: Date?
            var isFinished = false

            func idle(at now: Date) -> TimeInterval {
                if waitingForConnection, let start = uploadPendingSince {
                    return now.timeIntervalSince(start)
                }
                return now.timeIntervalSince(max(lastEventAt ?? startedAt, lastArgumentsAt ?? startedAt))
            }

            func deadlineInterval(idleLimit: TimeInterval) -> TimeInterval {
                guard networkStarted else {
                    return idleLimit
                }
                if waitingForConnection {
                    return timeouts.connection
                }
                guard let firstContentAt else {

                    // Initial metadata cannot buy a second full wait. A late signal grants
                    // half the normal interval from that signal, bounded across the attempt.
                    let base = timeouts.firstContent
                    guard let lastSignalAt else {
                        return base
                    }
                    let extended = lastSignalAt.timeIntervalSince(startedAt) + base / 2
                    return min(timeouts.firstContentLimit, max(base, extended))
                }
                let streamingLimit = max(idleLimit, min(90, 4 * idleLimit))
                // A slow first content event can be followed by another buffered tool delta.
                let measuredLatency = firstContentAt.timeIntervalSince(startedAt)
                return min(streamingLimit, max(idleLimit, 2 * measuredLatency))
            }

            func stallDetails(idle: TimeInterval) -> (phase: String, reason: String) {
                let elapsed = String(format: "%.0f 秒", idle)
                if firstContentAt != nil {
                    return ("streaming", "模型已" + elapsed + "没有新内容")
                }
                if waitingForConnection {
                    return ("connecting", "尚未连上模型服务")
                }
                if metrics.headersReceived == nil && firstLineAt == nil {
                    if metrics.uploadFinished != nil {
                        return ("sent", elapsed + "未收到服务响应")
                    }
                    if metrics.firstUpload != nil {
                        return ("uploading", elapsed + "内未确认请求发送完成")
                    }
                }
                return ("firstContent", elapsed + "未收到模型内容")
            }

            var diagnostic: String {
                func timestamp(_ date: Date?) -> String {
                    guard let date else {
                        return "none"
                    }
                    return String(format: "%.3f", date.timeIntervalSince1970)
                }
                return "firstSSELine=\(timestamp(firstLineAt)) lines=\(lineCount) argumentFragments=\(argumentFragments) lastSSELine=\(timestamp(lastLineAt)) lastArguments=\(timestamp(lastArgumentsAt)) lastEvent=\(timestamp(lastEventAt))"
            }
        }

        let state = Locked(wrappedValue: Snapshot())

        // Each attempt advances monotonically. Delegate callbacks may arrive late.
        enum Phase: Int, Sendable {
            case requesting, connecting, uploading, sent, receiving, arguments, backoff
        }

        let onPhase: (@Sendable (Phase) -> Void)?

        init(onPhase: (@Sendable (Phase) -> Void)? = nil) {
            self.onPhase = onPhase
        }

        func uploaded(total: Int64, expected: Int64) {
            guard total > 0 else {
                return
            }
            let phase = state.mutate { snapshot -> Phase? in
                guard snapshot.metrics.uploadFinished == nil, snapshot.metrics.headersReceived == nil else {
                    return nil
                }
                let first = snapshot.metrics.firstUpload == nil
                let now = ProcessInfo.processInfo.systemUptime
                if first {
                    snapshot.metrics.firstUpload = now
                }
                if expected > 0 && total >= expected {
                    snapshot.metrics.uploadFinished = now
                    return .sent
                }
                return first ? .uploading : nil
            }
            if let phase {
                onPhase?(phase)
            }
        }

        func recordUsage(input: Int?, output: Int?, cached: Int? = nil, reasoning: Int? = nil,
                         cacheWrite: Int? = nil, longWrite: Int? = nil) {
            state.mutate { snapshot in
                if let input {
                    snapshot.metrics.inputTokens = input
                }
                if let output {
                    snapshot.metrics.outputTokens = output
                }
                if let cached {
                    snapshot.metrics.cachedTokens = cached
                }
                if let cacheWrite, cacheWrite >= 0 {
                    snapshot.metrics.cacheWriteTokens = cacheWrite
                }
                if let longWrite, longWrite >= 0 {
                    snapshot.metrics.longWriteTokens = longWrite
                }
                if let reasoning {
                    snapshot.metrics.reasoningTokens = reasoning
                }
            }
        }

        func receivedSignal(heartbeat: Bool) {
            state.mutate {
                if heartbeat {
                    $0.metrics.heartbeatCount += 1
                } else {
                    $0.metrics.progressCount += 1
                }
                if $0.firstContentAt == nil {
                    $0.lastSignalAt = Date()
                }
            }
        }

        func receivedLine() {
            state.mutate {
                let now = Date()
                $0.firstLineAt = $0.firstLineAt ?? now
                $0.lineCount += 1
                $0.lastLineAt = now
            }
        }

        func receivedArguments(_ fragment: String) {
            guard !fragment.isEmpty else {
                return
            }
            let first = state.mutate {
                if $0.argumentFragments == 0 {
                    $0.metrics.firstArguments = ProcessInfo.processInfo.systemUptime
                }
                $0.argumentFragments += 1
                let now = Date()
                $0.firstContentAt = $0.firstContentAt ?? now
                $0.lastArgumentsAt = now
                return $0.argumentFragments == 1
            }
            if first {
                onPhase?(.arguments)
            }
        }
    }

    /// 包一层空闲看门狗。
    ///
    /// - Parameters:
    ///   - upstream: 原始流。被包之后不应再有别处消费它。
    ///   - idleLimit: 相邻两个元素之间允许的最大间隔（秒）。`<= 0` 表示不设上界，原样返回。
    ///   - onStall: 判定卡死时回调，参数是实际空闲时长，用于落日志。
    /// - Returns: 行为与 `upstream` 一致的流；空闲超限时以 `ModelError.streamStalled` 结束。
    static func wrap<Element: Sendable>(
        _ upstream: AsyncThrowingStream<Element, Error>,
        idleLimit: TimeInterval,
        activity: Activity = Activity(),
        onStall: @escaping @Sendable (TimeInterval) -> Void = { _ in }
    ) -> AsyncThrowingStream<Element, Error> {
        guard idleLimit > 0 else { return upstream }

        let (downstream, continuation) = AsyncThrowingStream<Element, Error>.makePair()
        let state = activity.state

        let relay = Task {
            do {
                for try await element in upstream {
                    state.mutate {
                        let now = Date()
                        $0.firstContentAt = $0.firstContentAt ?? now
                        $0.lastEventAt = now
                        if $0.metrics.firstEvent == nil {
                            $0.metrics.firstEvent = ProcessInfo.processInfo.systemUptime
                        }
                    }
                    continuation.yield(element)
                }
                state.mutate { $0.isFinished = true }
                continuation.finish()
            } catch {
                state.mutate { $0.isFinished = true }
                continuation.finish(throwing: error)
            }
        }

        // 轮询间隔由上界推出，不再多一个旋钮：上界 25s → 1s 一次，测试给 0.3s → 0.075s 一次。
        // 正常调度时，在当前阶段的时限后一个 tick 内检查。
        let tick = max(0.05, min(1.0, idleLimit / 4))
        let watchdog = Task {
            while true {
                try await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                let snapshot = state.wrappedValue
                // 正常收尾与判定卡死可能同时发生；已收尾就闭嘴，别记一条假的卡死日志。
                guard !snapshot.isFinished else { return }
                let idle = snapshot.idle(at: Date())
                guard idle >= snapshot.deadlineInterval(idleLimit: idleLimit) else {
                    continue
                }
                onStall(idle)
                // 只 finish，不在这里 cancel：finish 会触发下面的 onTermination，
                // 由它统一收中继任务。反过来先 cancel 的话，中继抛出的 CancellationError
                // 会和这里的 streamStalled 抢着 finish，消费方看到的错误类型就不确定了。
                if snapshot.waitingForConnection {
                    continuation.finish(throwing: URLError(.timedOut))
                } else {
                    continuation.finish(throwing: ModelError.streamStalled(idleSeconds: idle))
                }
                return
            }
        }

        continuation.onTermination = { @Sendable _ in
            relay.cancel()
            watchdog.cancel()
        }
        return downstream
    }

}

/// One request attempt. Monotonic times only, separate from stream timeout and turn state.
struct RequestMetrics: Sendable {
    let started = ProcessInfo.processInfo.systemUptime
    var buildStarted: TimeInterval?
    var networkStarted: TimeInterval?
    var firstUpload: TimeInterval?
    var uploadFinished: TimeInterval?
    var firstEvent: TimeInterval?
    var headersReceived: TimeInterval?
    var firstBodyByte: TimeInterval?
    var firstSSE: TimeInterval?
    var heartbeatCount = 0
    var progressCount = 0
    var firstContentBudget: TimeInterval?
    var firstArguments: TimeInterval?
    var cacheWriteTokens: Int?
    var longWriteTokens: Int?
    var requestBytes: Int?
    var inputTokens: Int?
    var outputTokens: Int?
    var cachedTokens: Int?
    var reasoningTokens: Int?

    func summary(iterationStarted: TimeInterval, firstText: TimeInterval?,
                 streamEnded: TimeInterval?, toolBatchMs: Int?) -> String {
        var fields: [String] = []

        func add(_ key: String, _ value: Int?) {
            if let value {
                fields.append("\(key)=\(value)")
            }
        }

        func interval(_ key: String, _ from: TimeInterval?, _ to: TimeInterval?) {
            if let from, let to {
                add(key, Int((to - from) * 1000))
            }
        }

        add("iterationStartMs", Int(iterationStarted * 1000))
        interval("prepareMs", iterationStarted, started)
        interval("providerWaitMs", started, buildStarted)
        interval("buildMs", buildStarted, networkStarted)
        interval("firstUploadMs", networkStarted, firstUpload)
        interval("uploadedMs", networkStarted, uploadFinished)
        interval("firstEventMs", started, firstEvent)
        interval("headersMs", networkStarted, headersReceived)
        interval("firstBodyByteMs", networkStarted, firstBodyByte)
        interval("firstSSEMs", networkStarted, firstSSE)
        if let firstContentBudget {
            fields.append("firstContentBudgetSec=\(firstContentBudget)")
        }
        if heartbeatCount > 0 {
            add("heartbeatCount", heartbeatCount)
        }
        if progressCount > 0 {
            add("progressCount", progressCount)
        }
        interval("firstTextMs", started, firstText)
        interval("firstArgumentsMs", started, firstArguments)
        interval("providerMs", started, streamEnded)
        add("toolBatchMs", toolBatchMs)
        add("cacheWriteTokens", cacheWriteTokens)
        add("cacheWrite12hTokens", longWriteTokens)
        add("requestBytes", requestBytes)
        add("inputTokens", inputTokens)
        add("outputTokens", outputTokens)
        add("cachedTokens", cachedTokens)
        add("reasoningTokens", reasoningTokens)
        return fields.joined(separator: " ")
    }
}
