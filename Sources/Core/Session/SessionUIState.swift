//
//  SessionUIState.swift
//  AppAgent
//

import Foundation

/// Session-owned per-turn content, independent of UI visibility; never replaces turnRecord.
public struct SessionRunActivity: Sendable {
    public enum Payload: Sendable {
        case reasoning(String)
        case toolStarted(AIAgentMessage.ToolCall)
        case toolCompleted(id: String, result: Tool.Output)
        case toolFailed(id: String, name: String, message: String)
    }

    public struct Event: Sendable {
        public let value: Payload
        public let date: Date
    }

    public let runID: UUID
    public let turnID: Int
    public let startedAt: Date
    // Only the current attempt needs transport progress. It is never written to the conversation.
    struct RequestProgress: Sendable, Equatable {
        let id: String
        let retry: Int
        var phase: StreamIdleGuard.Activity.Phase = .requesting
    }

    fileprivate(set) var requestProgress: RequestProgress?
    public fileprivate(set) var events: [Event] = []
}

/// UI state intermediary layer that decouples AISession from the UI.
///
/// AISession internals and tools update this object's data.
/// The UI layer observes changes via the `onChange` callback.
///
/// Built-in state covers streaming lifecycle. The generic `customState`
/// dictionary allows HostApp-defined tools to store arbitrary UI-relevant
/// data without coupling to any specific UI framework.
///
/// Thread-safe: all mutable state is protected by a `ReadersWriterLock`.
/// The `onChange` callback is always dispatched to the main queue.
public final class SessionUIState: @unchecked Sendable {

    /// 自定义状态键：当前实际使用的模型引用（运行期回退后会更新）。
    public static let activeModelKey = "activeModelRef"

    /// `onChange` 在「等用户决定」状态变化时带的 key。
    public static let pendingDecisionKey = "pendingDecision"

    /// `onChange` 在「本轮走到哪一步 / 哪一步失败了」变化时带的 key。
    public static let runStageKey = "runStage"

    static let runEndedKey = "runEnded"

    func notifyChange(_ key: String) {
        dispatchCallback(onChange, key: key)
    }

    public static let runActivityKey = "runActivity"

    private let lock = ReadersWriterLock()

    // MARK: - Built-in State (backing)

    private var _chatContentRevision: UInt64 = 0

    var chatContentRevision: UInt64 {
        lock.read {
            _chatContentRevision
        }
    }

    private var _isStreaming: Bool = false
    private var _streamingText: String = ""
    private var _reasoningText: String = ""
    private var _activityRunID: UUID?
    private var _activityTurnID: Int?
    private var _runActivities: [Int: SessionRunActivity] = [:]
    private var _attemptEventCount = 0
    private var _attemptTextLength = 0
    private var _lastError: Error?
    /// 本轮走到了哪一步（`nil` = 没有正在跑的轮次）。
    private var _runStage: AIAgentRunStage?
    /// 失败发生在哪一步。和 `lastError` 配对：有错就一定有失败阶段。
    private var _failedStage: AIAgentRunStage?
    /// 还在等用户拍板的请求**栈**。
    ///
    /// 不是单槽：safe 级工具并发跑，两个 `clarify` / 两次授权可以同时在等。单槽的话
    /// 先答完的那个会把「还有人在等」这个阻塞态直接清掉，宿主据此判断就错了。
    private var _pendingDecisions: [DecisionRequest] = []

    // MARK: - Custom State (backing)

    private var _customState: [String: Any] = [:]

    // MARK: - Observer (backing)

    /// 变更观察者。
    ///
    /// **类型里就写明「总在主线程」**：这个回调一直是 `DispatchQueue.main.async` 投递的（见类型
    /// 头部注释），以前只是注释里这么说。标成 `@MainActor @Sendable` 之后，UI 侧闭包捕获
    /// UIViewController 这类主线程对象才是编译器认可的，而不是靠约定。
    public typealias ChangeHandler = @MainActor @Sendable (_ key: String) -> Void

    private var _onChange: ChangeHandler?

    // MARK: - Public Read Access

    /// Whether the session is currently streaming a response.
    public var isStreaming: Bool { lock.read { _isStreaming } }

    /// The text being accumulated during the current streaming response.
    public var streamingText: String { lock.read { _streamingText } }

    func currentAttemptTextExcerpt(runID: UUID) -> String {
        lock.read {
            guard _activityRunID == runID else {
                return ""
            }
            return String(_streamingText.dropFirst(_attemptTextLength).suffix(96))
        }
    }

    /// 本轮累计的「思考过程」文本（推理模型才有；仅用于展示）。
    public var reasoningText: String { lock.read { _reasoningText } }

    /// The last error encountered, if any.
    public var lastError: Error? { lock.read { _lastError } }

    // MARK: - Run Stage（本轮走到哪一步）

    /// 本轮所处的执行阶段。UI 据此点亮阶段指示条。
    public var runStage: AIAgentRunStage? { lock.read { _runStage } }

    /// 失败发生在哪一步（没失败时为 nil）。UI 据此把那一格标红。
    public var failedStage: AIAgentRunStage? { lock.read { _failedStage } }

    // MARK: - Pending Decision (awaiting user)

    /// 会话里的「等用户决定」状态：正在被问的那一个（入栈顺序里最早、还没被答复的）。
    ///
    /// 与 UI 一致：面板贴的也是队首那张卡。非 nil 时执行流正 await 用户拍板。
    public var pendingDecision: DecisionRequest? { lock.read { _pendingDecisions.first } }

    /// 当前有多少个请求在等用户拍板。
    public var pendingDecisionCount: Int { lock.read { _pendingDecisions.count } }

    /// UI layer sets this callback to respond to state changes.
    /// The key parameter indicates which state changed.
    ///
    /// Built-in keys: "isStreaming", "streamingText", "lastError"
    /// Custom keys: whatever the tools set via `set(_:value:)`
    public var onChange: ChangeHandler? {
        get { lock.read { _onChange } }
        set { lock.writeSync { _onChange = newValue } }
    }

    public init() {}

    public var runActivity: SessionRunActivity? {
        lock.read {
            _activityTurnID.flatMap { turnID in
                _runActivities[turnID]
            }
        }
    }

    public var runActivities: [Int: SessionRunActivity] {
        lock.read {
            _runActivities
        }
    }

    /// 由 executor 同步登记身份，旧任务即使随后才 openTurn 也不能占用新 run 的过程槽。
    func beginRunActivity(runID: UUID) {
        lock.writeSync {
            _activityRunID = runID
            _activityTurnID = nil
            _attemptEventCount = 0
        }
    }

    func openRunActivity(runID: UUID, turnID: Int, startedAt: Date) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            guard _activityRunID == runID else {
                return nil
            }
            _activityTurnID = turnID
            _chatContentRevision &+= 1
            _runActivities[turnID] = SessionRunActivity(runID: runID, turnID: turnID, startedAt: startedAt)
            return _onChange
        }
        dispatchCallback(callback, key: Self.runActivityKey)
    }

    func beginRequest(_ request: SessionRunActivity.RequestProgress, runID: UUID, turnID: Int) {
        lock.writeSync {
            guard _activityRunID == runID, _activityTurnID == turnID else {
                return
            }
            _runActivities[turnID]?.requestProgress = request
        }
    }

    func advanceRequest(_ phase: StreamIdleGuard.Activity.Phase, requestID: String) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            guard _activityRunID != nil, let turnID = _activityTurnID,
                  let current = _runActivities[turnID]?.requestProgress,
                  current.id == requestID, current.phase.rawValue < phase.rawValue else {
                return nil
            }
            _runActivities[turnID]?.requestProgress?.phase = phase
            _chatContentRevision &+= 1
            return _onChange
        }
        dispatchCallback(callback, key: Self.runActivityKey)
    }

    func beginActivityAttempt(runID: UUID, turnID: Int) {
        lock.writeSync {
            guard _activityRunID == runID, _activityTurnID == turnID else {
                return
            }
            _attemptEventCount = _runActivities[turnID]?.events.count ?? 0
            _attemptTextLength = _streamingText.count
        }
    }

    func appendRunActivity(_ event: SessionRunActivity.Payload, runID: UUID, turnID: Int) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            guard _activityRunID == runID, _activityTurnID == turnID, var activity = _runActivities[turnID] else {
                return nil
            }
            // reasoning 每 token 合并，避免保存一个逐 token 的事件列表；不能跨尝试边界合并。
            if case .reasoning(let delta) = event,
               activity.events.count > _attemptEventCount,
               let previous = activity.events.last, case .reasoning(let text) = previous.value {
                activity.events[activity.events.count - 1] = .init(value: .reasoning(text + delta), date: previous.date)
            } else {
                activity.events.append(.init(value: event, date: Date()))
            }
            _chatContentRevision &+= 1
            _runActivities[turnID] = activity
            return _onChange
        }
        dispatchCallback(callback, key: Self.runActivityKey)
    }

    func discardActivityAttempt(runID: UUID, turnID: Int) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            guard _activityRunID == runID, _activityTurnID == turnID else {
                return nil
            }
            _chatContentRevision &+= 1
            _runActivities[turnID]?.events.removeSubrange(_attemptEventCount...)
            return _onChange
        }
        dispatchCallback(callback, key: Self.runActivityKey)
    }

    func finishRunActivity(runID: UUID) {
        lock.writeSync {
            guard _activityRunID == runID else {
                return
            }
            if let turnID = _activityTurnID {
                _runActivities[turnID]?.requestProgress = nil
            }
            _activityRunID = nil
        }
    }

    // MARK: - Built-in State Updates (internal, called by AISession)

    func clearRunActivities() {
        lock.writeSync {
            _activityRunID = nil
            _activityTurnID = nil
            if !_runActivities.isEmpty {
                _chatContentRevision &+= 1
            }
            _runActivities = [:]
            _attemptEventCount = 0
        }
    }

    func setStreaming(_ value: Bool) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            _isStreaming = value
            return _onChange
        }
        dispatchCallback(callback, key: "isStreaming")
    }

    func appendStreamingText(_ delta: String) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            _chatContentRevision &+= 1
            _streamingText += delta
            return _onChange
        }
        dispatchCallback(callback, key: "streamingText")
    }

    func resetStreamingText() {
        lock.writeSync {
            if !_streamingText.isEmpty {
                _streamingText = ""
                _attemptTextLength = 0
                _chatContentRevision &+= 1
            }
        }
    }

    func appendReasoningText(_ delta: String) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            _reasoningText += delta
            return _onChange
        }
        dispatchCallback(callback, key: "reasoningText")
    }

    func resetReasoningText() {
        lock.writeSync { _reasoningText = "" }
    }

    func setError(_ error: Error?) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            _lastError = error
            return _onChange
        }
        if error != nil {
            dispatchCallback(callback, key: "lastError")
        }
    }

    // MARK: - Run Stage Updates（internal，由 LLMExecutor 打点）

    /// 推进到某一阶段。开新一轮（`.preparing`）时顺手清掉上一轮的失败阶段。
    func setRunStage(_ stage: AIAgentRunStage?, newRequest: Bool = false) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            guard _runStage != stage || newRequest else {
                return nil
            }
            _runStage = stage
            if stage == .preparing { _failedStage = nil }
            return _onChange
        }
        dispatchCallback(callback, key: Self.runStageKey)
    }

    /// 标记「失败发生在这一步」。阶段本身保持在失败点，不往前走。
    func setFailedStage(_ stage: AIAgentRunStage?) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            guard _failedStage != stage else { return nil }
            _failedStage = stage
            return _onChange
        }
        dispatchCallback(callback, key: Self.runStageKey)
    }

    // MARK: - Pending Decision Updates (public — tools set these while awaiting the user)

    /// 进入「等用户决定」态。`AISession.requestDecision` 在问人之前调用。
    public func setPendingDecision(_ decision: DecisionRequest) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            _pendingDecisions.append(decision)
            return _onChange
        }
        dispatchCallback(callback, key: Self.pendingDecisionKey)
    }

    /// 用户已决定（或工具放弃等待），退出阻塞态。
    ///
    /// 传上原来的 request，多个请求并发在等时才摘得准；**显式传了但没命中就什么都不做**
    /// （宁可漏摘也不能把别人还在等的那一条摘掉）。缺省（nil）时摘最后入栈的那个。
    public func clearPendingDecision(_ decision: DecisionRequest? = nil) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            guard !_pendingDecisions.isEmpty else { return nil }
            if let decision = decision {
                guard let index = _pendingDecisions.lastIndex(of: decision) else { return nil }
                _pendingDecisions.remove(at: index)
            } else {
                _pendingDecisions.removeLast()
            }
            return _onChange
        }
        dispatchCallback(callback, key: Self.pendingDecisionKey)
    }

    // MARK: - Custom State (public, tools can read/write)

    /// Set a custom state value.
    ///
    /// **`T` 必须是 `Sendable`**：这个字典被工具（executor 的 Task 里）和 UI（主线程，经 `onChange`）
    /// 同时访问，`lock` 保住的只是**容器**，保不住装进去的东西。无约束的泛型等于允许塞一个可变 class
    /// 进来，两边各拿同一个引用读写，锁完全不起作用 —— 而本类是 `@unchecked Sendable`，编译器不会拦。
    public func set<T: Sendable>(_ key: String, value: T) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            _customState[key] = value
            return _onChange
        }
        dispatchCallback(callback, key: key)
    }

    /// Get a custom state value. 约束同 `set(_:value:)`。
    public func get<T: Sendable>(_ key: String) -> T? {
        lock.read { _customState[key] as? T }
    }

    /// Remove a custom state value.
    public func remove(_ key: String) {
        let callback = lock.writeSync { () -> ChangeHandler? in
            _customState.removeValue(forKey: key)
            return _onChange
        }
        dispatchCallback(callback, key: key)
    }

    /// 往「字符串数组」型的自定义状态里原子地补一项（已存在则不动），返回补完之后的全量。
    ///
    /// 为什么要单独一个方法：`get` 出来 + 追加 + `set` 回去这三步之间不是临界区。
    /// safe 级工具是并发执行的，两次授权「本会话都允许」互相覆盖，其中一次就白点了
    /// （下一次同样的操作还会再问一遍）。授权名单只增不减，所以合并即可。
    @discardableResult
    public func appendUnique(_ value: String, forKey key: String) -> [String] {
        let (callback, merged) = lock.writeSync { () -> (ChangeHandler?, [String]) in
            var list = _customState[key] as? [String] ?? []
            if !list.contains(value) { list.append(value) }
            _customState[key] = list
            return (_onChange, list)
        }
        dispatchCallback(callback, key: key)
        return merged
    }

    // MARK: - Private

    private func dispatchCallback(_ callback: ChangeHandler?, key: String) {
        guard let callback else { return }
        // 已经在往主队列投了，`assumeIsolated` 只是把这个事实告诉编译器，不改变行为。
        DispatchQueue.main.async { MainActor.assumeIsolated { callback(key) } }
    }
}
