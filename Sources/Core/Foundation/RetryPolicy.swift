//
//  RetryPolicy.swift
//  AppAgent
//

import Foundation

/// Configuration for automatic retry with exponential backoff and jitter.
///
/// Used by `LLMExecutor` to retry transient API errors (rate limits, server errors, etc.).
/// Reference: hermes-agent `retry_utils.py`.
public struct RetryPolicy: Sendable {
    /// Maximum consecutive retries for the current model, excluding the initial request. Default: 3.
    /// Resets after a successful stream or model fallback. Transport retries stay in the current round.
    public var maxRetries: Int
    /// Base delay in seconds for the first retry. Default: 1.0.
    public var baseDelay: TimeInterval
    /// Maximum delay cap in seconds. Default: 30.0.
    public var maxDelay: TimeInterval
    /// Jitter factor (±percentage). Default: 0.25 (±25%).
    public var jitterFactor: Double

    public init(
        maxRetries: Int = 3,
        baseDelay: TimeInterval = 1.0,
        maxDelay: TimeInterval = 30.0,
        jitterFactor: Double = 0.25
    ) {
        self.maxRetries = maxRetries
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.jitterFactor = jitterFactor
    }

    // 同一请求尚未发出时只补试一次。已发出的请求、HTTP 响应和流中断仍用原有预算。
    func limit(for failure: ClassifiedError, waitingForConnection: Bool) -> Int {
        if waitingForConnection && failure.isTransportFailure {
            return min(1, maxRetries)
        }
        return maxRetries
    }

    /// Calculate the delay for a given attempt number (0-based).
    ///
    /// Uses exponential backoff: `baseDelay * 2^attempt`, capped at `maxDelay`,
    /// with random jitter applied.
    public func delay(for attempt: Int) -> TimeInterval {
        let exponential = baseDelay * pow(2.0, Double(attempt))
        let capped = min(exponential, maxDelay)
        let jitter = capped * Double.random(in: -jitterFactor...jitterFactor)
        return max(0, capped + jitter)
    }
}


/// Server retry instructions carried alongside the status and error body.
public struct HTTPRetryAdvice: Sendable {
    let delay: TimeInterval?
    let shouldRetry: Bool?

    init(_ response: HTTPURLResponse, now: Date = Date()) {
        delay = Self.serverDelay(from: response, now: now)
        shouldRetry = response.value(forHTTPHeaderField: "x-should-retry").flatMap { value in
            Bool(value.lowercased())
        }
    }

    /// Retry-After may be seconds or an HTTP date. Some gateways return milliseconds.
    private static func serverDelay(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        if let raw = response.value(forHTTPHeaderField: "retry-after-ms"), let ms = Double(raw),
           ms.isFinite, ms > 0 {
            return ms / 1000
        }
        guard let raw = response.value(forHTTPHeaderField: "Retry-After") else {
            return nil
        }
        let seconds: TimeInterval?
        if let value = Double(raw) {
            seconds = value
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
            seconds = formatter.date(from: raw)?.timeIntervalSince(now)
        }
        guard let seconds, seconds.isFinite, seconds > 0 else {
            return nil
        }
        return seconds
    }
}

extension ClassifiedError {
    var isTransportFailure: Bool {
        switch reason {
        case .connection, .dns, .transport, .timeout, .offline:
            return statusCode == nil
        default:
            return false
        }
    }
}
