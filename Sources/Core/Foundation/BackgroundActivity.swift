//
//  BackgroundActivity.swift
//  AppAgent
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Process-wide background execution integration. A grant is revocable at any time.
/// The system's remaining-time estimate is not a scheduling guarantee.
public enum BackgroundActivity {
    public typealias Begin = @Sendable (_ reason: String) -> @Sendable () -> Void
    public typealias ExpiringBegin = @Sendable (
        _ reason: String, _ unavailable: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void

    private static let installed = Locked<ExpiringBegin?>(wrappedValue: nil)

    /// Legacy integrations own their expiration handling. Prefer installExpiring for runs.
    public static func install(_ begin: Begin?) {
        if let begin {
            installed.wrappedValue = { reason, _ in begin(reason) }
        } else {
            installed.wrappedValue = nil
        }
    }

    /// The host must signal denial or expiration immediately and release its own system
    /// resources on expiration. The returned cleanup must tolerate a prior expiration.
    public static func installExpiring(_ begin: ExpiringBegin?) {
        installed.wrappedValue = begin
    }

    public static func begin(_ reason: String) -> @Sendable () -> Void {
        (installed.wrappedValue ?? defaultBegin)(reason, {})
    }

    /// Long-running tools can cooperate between independent steps. When a run has
    /// lost its background grant, wait for foreground or throw on cancellation.
    public static func checkpoint() async throws {
        try Task.checkCancellation()
        if let current, !current.hasGrant {
            let clock = ToolTimeoutClock.current
            clock?.pause()
            defer { clock?.resume() }
            await current.checkpoint()
            try Task.checkCancellation()
        }
    }

    @TaskLocal static var current: Run?

    /// Each grant owns its own expiry flag. A late callback cannot revoke a new grant.
    private final class Grant: Sendable {
        let unavailable = Locked(wrappedValue: false)
        let end: @Sendable () -> Void

        init() {
            end = (installed.wrappedValue ?? defaultBegin)("AppAgent run") { [unavailable] in
                unavailable.wrappedValue = true
            }
        }
    }

    final class Run: Sendable {
        private let grant = Locked<Grant?>(wrappedValue: Grant())
        private let onPause: @Sendable () -> Void

        init(onPause: @escaping @Sendable () -> Void) {
            self.onPause = onPause
        }

        func release() {
            takeGrant()?.end()
        }

        private func takeGrant() -> Grant? {
            grant.mutate { value in
                defer { value = nil }
                return value
            }
        }

        func pause() {
            guard let previous = takeGrant() else { return }
            previous.end()
            onPause()
        }

        var hasGrant: Bool {
            grant.wrappedValue?.unavailable.wrappedValue == false
        }

        func checkpoint() async {
            #if canImport(UIKit)
            await waitIfNeeded(while: { UIApplication.shared.applicationState == .background },
                               wakeOn: UIApplication.didBecomeActiveNotification)
            #endif
        }

        @MainActor func waitIfNeeded(
            while inBackground: @MainActor () -> Bool, wakeOn notification: Notification.Name
        ) async {
            guard !hasGrant, !Task.isCancelled else { return }
            if inBackground() {
                let (events, signal) = AsyncStream<Void>.makePair(bufferingPolicy: .bufferingNewest(1))
                let center = NotificationCenter.default
                let observation = center.addObserver(forName: notification, object: nil, queue: nil) { _ in
                    signal.yield(())
                }
                defer {
                    center.removeObserver(observation)
                    signal.finish()
                }
                pause()
                var iterator = events.makeAsyncIterator()
                while inBackground() {
                    guard await iterator.next() != nil else { return }
                }
            }
            if !Task.isCancelled, grant.wrappedValue == nil {
                grant.wrappedValue = Grant()
            }
        }
    }

    #if canImport(UIKit)
    /// 一次断言的生命周期。申请是异步的，「结束」可能比 token 先到，所以四个状态都要有名字。
    ///
    /// token 存 `Int` rawValue 而不是 `UIBackgroundTaskIdentifier`：后者的 Sendable 状态由 SDK
    /// 标注决定、不受我们控制，而 rawValue 是纯值类型，放进 `Locked` 不留悬念。
    private enum AssertionState: Sendable {
        /// 已经把申请投给主队列，token 还没回来。
        case pending
        /// 持有 token，等着被归还。
        case active(Int)
        /// token 还没回来就被要求结束了 —— token 到手那一刻必须立刻归还。
        case endRequested
        /// 已归还 / 已作废，任何后续动作都是 no-op。
        case ended
    }

    private static let defaultBegin: ExpiringBegin = { reason, unavailable in
        let state = Locked<AssertionState>(wrappedValue: .pending)

        // 已经在往主队列投了，`assumeIsolated` 只是把这个事实告诉编译器，不改变行为。
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let token = UIApplication.shared.beginBackgroundTask(withName: reason) {
                    // 过期回调由系统在主线程调用。时间用完还不 end，进程会被直接杀掉。
                    unavailable()
                    MainActor.assumeIsolated { endIfHeld(state) }
                }

                guard token.rawValue != UIBackgroundTaskIdentifier.invalid.rawValue else {
                    // 额度用尽时系统返回 .invalid：没有东西需要归还，直接作废。
                    unavailable()
                    state.wrappedValue = .ended
                    return
                }

                let adopted = state.mutate { current -> Bool in
                    switch current {
                    case .pending:
                        current = .active(token.rawValue)
                        return true
                    case .endRequested, .ended:
                        // 「end 先到、token 后到」：这个 token 已经没人会来认领，必须就地归还，
                        // 否则等于占着系统额度不放 —— 后续申请拿不到，进程也会被杀。
                        current = .ended
                        return false
                    case .active:
                        // 一个盒子只申请一次 token，正常到不了这里；真到了就把多出来的那个还掉。
                        return false
                    }
                }
                if !adopted {
                    UIApplication.shared.endBackgroundTask(token)
                }
            }
        }

        // 结束闭包可能在任意线程被调用（执行循环收尾的 defer），所以它只**记录结束意图**，
        // 真正的归还交给主线程。
        return { requestEnd(state) }
    }

    /// 记录「这一段跑完了」。可在任意线程调用。
    private static func requestEnd(_ state: Locked<AssertionState>) {
        let holdsToken = state.mutate { current -> Bool in
            switch current {
            case .pending:
                // token 还没回来，没什么可还的；到手那一刻由申请路径负责立刻归还。
                current = .endRequested
                return false
            case .active:
                // 状态**留在** `.active`：token 由 `endIfHeld` 在主线程原子取出，
                // 这样「正常结束」和「过期回调」抢着结束时，只有一方能取到。
                return true
            case .endRequested, .ended:
                return false
            }
        }
        guard holdsToken else { return }
        // 同上：已经在往主队列投了，`assumeIsolated` 只是把这个事实告诉编译器。
        DispatchQueue.main.async { MainActor.assumeIsolated { endIfHeld(state) } }
    }

    /// 归还 token。**只归还一次**靠「原子取出」保证：同一个 token 被 end 两次会崩，
    /// 而正常结束与过期回调是两条独立路径，随时可能并发到达。
    @MainActor
    private static func endIfHeld(_ state: Locked<AssertionState>) {
        let raw = state.mutate { current -> Int? in
            guard case .active(let raw) = current else { return nil }
            current = .ended
            return raw
        }
        guard let raw = raw else { return }
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: raw))
    }
    #else
    /// 原生 macOS 不会挂起前台进程，没有可申请的东西。
    private static let defaultBegin: ExpiringBegin = { _, _ in {} }
    #endif
}
