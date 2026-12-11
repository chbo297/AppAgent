//
//  ErrorClassifier.swift
//  AppAgent
//

import Foundation

/// Why an API call failed — determines recovery strategy.
/// Reference: hermes-agent `error_classifier.py` FailoverReason.
public enum FailoverReason: String, Sendable {
    /// 401/403 — authentication failed, not retryable
    case authError = "auth_error"
    /// 402 — billing/quota exhausted, not retryable
    case billing = "billing"
    /// 429 — rate limited, retryable with backoff
    case rateLimited = "rate_limited"
    /// 503/529 — provider overloaded, retryable with longer backoff
    case overloaded = "overloaded"
    /// 500/502 — server error, retryable
    case serverError = "server_error"
    /// 400 + context patterns, or 413 — context too large, needs compression
    case contextOverflow = "context_overflow"
    /// 404 — model not found, needs fallback
    case modelNotFound = "model_not_found"
    /// 400 other — format/request error, not retryable
    case formatError = "format_error"
    /// Network timeout — retryable
    case timeout = "timeout"
    /// 传输层中断：连接被撕掉、网络切换、或流静默到被看门狗判死。
    /// 与 `timeout` 分开是因为处理策略不同 —— 这类错误**换模型没用**，
    /// 重试同一个端点才是对的（见 `ErrorClassifier.classify` 里的 `shouldFallback: false`）。
    case transport = "transport"
    case dns
    case offline
    case connection
    case conflict
    /// Unclassifiable — retryable with backoff
    case unknown = "unknown"
}

/// Structured classification of an API error with recovery hints.
public struct ClassifiedError: Sendable {
    public let reason: FailoverReason
    public let statusCode: Int?
    public let message: String
    /// Whether the error can be retried (with backoff).
    public fileprivate(set) var retryable: Bool
    public fileprivate(set) var retryDelay: TimeInterval? = nil
    /// Whether context compression should be attempted.
    public let shouldCompress: Bool
    /// Whether fallback to another model should be attempted.
    public let shouldFallback: Bool
}

/// Classifies API errors into structured recovery recommendations.
///
/// Priority-ordered pipeline:
/// 1. HTTP status code + message-aware refinement
/// 2. Message pattern matching
/// 3. Transport error heuristics
/// 4. Fallback: unknown (retryable)
///
/// Reference: hermes-agent `error_classifier.py`
public enum ErrorClassifier {

    // MARK: - Public API

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if case .cancelled = error as? AIAgentError {
            return true
        }
        let underlying = error as NSError
        return underlying.domain == NSURLErrorDomain && underlying.code == NSURLErrorCancelled
    }

    /// Classify an error into a structured recovery recommendation.
    public static func classify(_ error: Error) -> ClassifiedError {
        if isCancellation(error) {
            return ClassifiedError(
                reason: .unknown, statusCode: nil, message: AIAgentError.cancelled.localizedDescription,
                retryable: false, shouldCompress: false, shouldFallback: false
            )
        }
        // ModelError.httpError — the primary classification target
        if let modelError = error as? ModelError {
            return classifyModelError(modelError)
        }

        // 同时接受原生 NSError 和已在模型请求边界脱敏的网络错误。
        let underlying = error as NSError
        if underlying.domain == NSURLErrorDomain || error is ModelNetworkError {
            let code = (error as? ModelNetworkError)?.code ?? underlying.code
            let reason: FailoverReason
            switch code {
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                reason = .dns
            case NSURLErrorNotConnectedToInternet:
                reason = .offline
            case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost:
                reason = .connection
            case NSURLErrorTimedOut:
                reason = .timeout
            default:
                reason = .transport
            }
            return ClassifiedError(
                reason: reason,
                statusCode: nil,
                message: error.localizedDescription,
                retryable: [.dns, .connection, .timeout].contains(reason),
                shouldCompress: false,
                shouldFallback: false
            )
        }

        // AIAgentError — internal errors (not retryable)
        if let agentError = error as? AIAgentError {
            return ClassifiedError(
                reason: .unknown,
                statusCode: nil,
                message: agentError.errorDescription ?? String(describing: agentError),
                retryable: false,
                shouldCompress: false,
                shouldFallback: false
            )
        }

        // Fallback: unknown, retryable
        return ClassifiedError(
            reason: .unknown,
            statusCode: nil,
            message: error.localizedDescription,
            retryable: true,
            shouldCompress: false,
            shouldFallback: false
        )
    }

    // MARK: - Private

    private static func classifyModelError(_ error: ModelError) -> ClassifiedError {
        switch error {
        case .httpError(let statusCode, let body, let advice):
            var result = classifyHTTPError(statusCode: statusCode, body: body)
            if let explicit = advice?.shouldRetry {
                result.retryable = explicit
            }
            result.retryDelay = advice?.delay
            // For interactive turns, surface long cooldowns instead of resending early.
            if let delay = result.retryDelay, delay > 60 {
                result.retryable = false
            }
            return result
        case .streamStalled, .incompleteStream:
            // 端点是好的，是连接断了 / 进程被冻结过。换模型解决不了，重试同一个才对。
            return ClassifiedError(
                reason: .transport,
                statusCode: nil,
                message: error.errorDescription ?? String(describing: error),
                retryable: true,
                shouldCompress: false,
                shouldFallback: false
            )
        case .invalidURL, .invalidResponse, .decodingError:
            return ClassifiedError(
                reason: .formatError,
                statusCode: nil,
                message: error.errorDescription ?? String(describing: error),
                retryable: false,
                shouldCompress: false,
                shouldFallback: false
            )
        case .malformedToolCall:
            // 残缺调用在 mapper 层被整体拒绝，没有工具执行过；重发同一请求是安全的。
            return ClassifiedError(
                reason: .formatError,
                statusCode: nil,
                message: error.errorDescription ?? String(describing: error),
                retryable: true,
                shouldCompress: false,
                shouldFallback: false
            )
        case .providerError(let msg):
            let lowered = msg.lowercased()
            if matchesAny(lowered, patterns: contextOverflowPatterns) {
                return ClassifiedError(reason: .contextOverflow, statusCode: nil, message: msg,
                                       retryable: true, shouldCompress: true, shouldFallback: false)
            }
            return ClassifiedError(reason: .unknown, statusCode: nil, message: msg,
                                   retryable: true, shouldCompress: false, shouldFallback: false)
        case .upstreamError(let type, let code, let msg):
            return classifyUpstreamError(type: type, code: code, message: msg)
        }
    }

    private static func classifyUpstreamError(type: String?, code: String?, message: String) -> ClassifiedError {
        // OpenAI 的具体 code 优先于宽泛 type（例如 insufficient_quota / rate_limit_error）。
        let identifiers = [code, type].compactMap {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var reason: FailoverReason = .unknown
        for identifier in identifiers {
            switch identifier {
            case "server_error", "internal_server_error", "api_error":
                reason = .serverError
            case "overloaded", "overloaded_error":
                reason = .overloaded
            case "upstream_error" where matchesAny(message.lowercased(), patterns: overloadedPatterns):
                reason = .overloaded
            case "rate_limit_error", "rate_limit_exceeded", "too_many_requests":
                reason = .rateLimited
            case "authentication_error", "invalid_api_key", "permission_error", "permission_denied":
                reason = .authError
            case "insufficient_quota", "billing_error":
                reason = .billing
            case "unsupported_parameter", "invalid_request_error", "invalid_request", "content_filter", "response.incomplete":
                reason = .formatError
            case "context_length_exceeded":
                reason = .contextOverflow
            case "model_not_found":
                reason = .modelNotFound
            case "timeout", "request_timeout":
                reason = .timeout
            default:
                continue
            }
            break
        }
        // 未知的流失败不能凭 HTTP 200 或错误文案默认重试；回退沿用现有 ModelPolicy。
        let retryable = [.serverError, .overloaded, .rateLimited, .timeout].contains(reason)
        return ClassifiedError(
            reason: reason,
            statusCode: nil,
            message: ModelError.upstreamError(type: type, code: code, message: message).localizedDescription,
            retryable: retryable,
            shouldCompress: reason == .contextOverflow,
            shouldFallback: true
        )
    }

    private static func classifyHTTPError(statusCode: Int, body: String) -> ClassifiedError {
        let loweredBody = body.lowercased()

        switch statusCode {
        case 401, 403:
            return ClassifiedError(reason: .authError, statusCode: statusCode, message: body,
                                   retryable: false, shouldCompress: false, shouldFallback: true)

        case 402:
            return ClassifiedError(reason: .billing, statusCode: statusCode, message: body,
                                   retryable: false, shouldCompress: false, shouldFallback: true)

        case 404:
            return ClassifiedError(reason: .modelNotFound, statusCode: statusCode, message: body,
                                   retryable: false, shouldCompress: false, shouldFallback: true)

        case 413:
            return ClassifiedError(reason: .contextOverflow, statusCode: statusCode, message: body,
                                   retryable: true, shouldCompress: true, shouldFallback: false)

        case 408, 409:
            return ClassifiedError(reason: statusCode == 408 ? .timeout : .conflict, statusCode: statusCode,
                                   message: body, retryable: true, shouldCompress: false, shouldFallback: false)

        case 429:
            if case .upstreamError(let type, let code, let message) = parseProviderErrorPayload(body),
               classifyUpstreamError(type: type, code: code, message: message).reason == .billing {
                return ClassifiedError(reason: .billing, statusCode: statusCode, message: message,
                                       retryable: false, shouldCompress: false, shouldFallback: true)
            }
            return ClassifiedError(reason: .rateLimited, statusCode: statusCode, message: body,
                                   retryable: true, shouldCompress: false, shouldFallback: true)

        case 400:
            // Prefer an explicit error code even when the message also mentions token limits.
            if case .upstreamError(_, let code, _) = parseProviderErrorPayload(body) {
                switch code {
                case "unsupported_parameter":
                    return ClassifiedError(reason: .formatError, statusCode: 400, message: body,
                                           retryable: false, shouldCompress: false, shouldFallback: true)
                case "context_length_exceeded":
                    return ClassifiedError(reason: .contextOverflow, statusCode: 400, message: body,
                                           retryable: true, shouldCompress: true, shouldFallback: false)
                default:
                    break
                }
            }

            // Context overflow patterns in 400 body
            if matchesAny(loweredBody, patterns: contextOverflowPatterns) {
                return ClassifiedError(reason: .contextOverflow, statusCode: 400, message: body,
                                       retryable: true, shouldCompress: true, shouldFallback: false)
            }
            // Model not found as 400 (some providers)
            if matchesAny(loweredBody, patterns: modelNotFoundPatterns) {
                return ClassifiedError(reason: .modelNotFound, statusCode: 400, message: body,
                                       retryable: false, shouldCompress: false, shouldFallback: true)
            }
            // Rate limit as 400 (some providers)
            if matchesAny(loweredBody, patterns: rateLimitPatterns) {
                return ClassifiedError(reason: .rateLimited, statusCode: 400, message: body,
                                       retryable: true, shouldCompress: false, shouldFallback: true)
            }
            return ClassifiedError(reason: .formatError, statusCode: 400, message: body,
                                   retryable: false, shouldCompress: false, shouldFallback: true)

        case 500, 502:
            return ClassifiedError(reason: .serverError, statusCode: statusCode, message: body,
                                   retryable: true, shouldCompress: false, shouldFallback: false)

        case 503, 529:
            return ClassifiedError(reason: .overloaded, statusCode: statusCode, message: body,
                                   retryable: true, shouldCompress: false, shouldFallback: false)

        default:
            if (400..<500).contains(statusCode) {
                return ClassifiedError(reason: .formatError, statusCode: statusCode, message: body,
                                       retryable: false, shouldCompress: false, shouldFallback: true)
            }
            if (500..<600).contains(statusCode) {
                return ClassifiedError(reason: .serverError, statusCode: statusCode, message: body,
                                       retryable: true, shouldCompress: false, shouldFallback: false)
            }
            return ClassifiedError(reason: .unknown, statusCode: statusCode, message: body,
                                   retryable: true, shouldCompress: false, shouldFallback: false)
        }
    }

    // MARK: - Pattern Matching

    private static func matchesAny(_ text: String, patterns: [String]) -> Bool {
        patterns.contains { text.contains($0) }
    }

    /// Patterns indicating context/token limit exceeded.
    private static let contextOverflowPatterns = [
        "context length", "context size", "maximum context",
        "token limit", "too many tokens", "reduce the length",
        "exceeds the limit", "context window", "prompt is too long",
        "prompt exceeds max length",
        "maximum number of tokens",
    ]

    /// Patterns indicating rate limiting.
    private static let rateLimitPatterns = [
        "rate limit", "rate_limit", "too many requests",
        "throttled", "requests per minute", "tokens per minute",
    ]

    /// Patterns indicating model not found.
    private static let modelNotFoundPatterns = [
        "model not found", "model_not_found", "invalid model",
        "does not exist", "unknown model", "unsupported model",
    ]

    /// Patterns used by providers and compatibility gateways for overload responses.
    private static let overloadedPatterns = [
        "overload", "temporarily unavailable", "too busy", "capacity",
        "upstream error",
    ]
}
