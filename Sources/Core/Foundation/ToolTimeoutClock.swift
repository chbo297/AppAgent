import Foundation

/// Measure work, excluding waits for a scene or background execution opportunity. The watchdog sleeps until
/// its original deadline, then waits for a resume event or the remaining budget.
final class ToolTimeoutClock: Sendable {
    @TaskLocal static var current: ToolTimeoutClock?

    private struct Budget: Sendable {
        var remaining: UInt64
        var started: UInt64? = DispatchTime.now().uptimeNanoseconds

        func left() -> UInt64 {
            guard let started else { return remaining }
            let elapsed = DispatchTime.now().uptimeNanoseconds - started
            return remaining - min(remaining, elapsed)
        }
    }

    private let budget: Locked<Budget>
    private let wake = AsyncStream<Void>.makePair(bufferingPolicy: .bufferingNewest(1))

    init(limit: UInt64) {
        budget = Locked(wrappedValue: Budget(remaining: limit))
    }

    func pause() {
        budget.mutate {
            $0.remaining = $0.left()
            $0.started = nil
        }
    }

    func resume() {
        budget.mutate { $0.started = DispatchTime.now().uptimeNanoseconds }
        wake.1.yield(())
    }

    func checkDeadline(_ name: String) throws {
        if budget.wrappedValue.left() == 0 {
            throw AIAgentError.toolExecutionTimedOut(toolName: name)
        }
    }

    func waitForTimeout() async throws {
        var events = wake.0.makeAsyncIterator()
        while true {
            try Task.checkCancellation()
            let snapshot = budget.wrappedValue
            let left = snapshot.left()
            if left == 0 { return }
            if snapshot.started == nil {
                if await events.next() == nil { throw CancellationError() }
            } else {
                try await Task.sleep(nanoseconds: left)
            }
        }
    }
}
