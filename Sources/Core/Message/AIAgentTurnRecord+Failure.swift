import Foundation

extension AIAgentTurnRecord {
    /// 只向展示层提供分类。原始诊断留在本轮记录中，不能直接拼进用户文案。
    var failure: TurnFailure? {
        failureMessage.map {
            TurnFailure.resolve($0, reason: failureReason.flatMap(FailoverReason.init(rawValue:)))
        }
    }
}

/// 模型请求沿用执行器分类。旧快照及未细分的运行时错误只识别首行的已知前缀。
enum TurnFailure: Equatable {
    case missingProvider, invalidEndpoint, sessionUnavailable, unsupportedProtocol, stepLimit
    case toolTimeout, toolDenied, toolFailed, invalidResponse, forbidden
    case model(FailoverReason)

    static func resolve(_ diagnostic: String, reason: FailoverReason? = nil) -> Self {
        if let reason, reason != .unknown, reason != .authError, reason != .formatError {
            return .model(reason)
        }
        let first = diagnostic.prefix(256).prefix {
            !$0.isNewline
        }
        let text = String(first).replacingOccurrences(
            of: #"^(?:(?:provider error|error)\s*[:：]\s*)+"#, with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespaces)
        let lower = text.lowercased()
        if lower == "no provider configured" {
            return .missingProvider
        }
        if lower == "invalid api url" {
            return .invalidEndpoint
        }
        if lower.hasPrefix("aisession ") || lower == "no agent attached" {
            return .sessionUnavailable
        }
        if lower.hasPrefix("api protocol ") {
            return .unsupportedProtocol
        }
        if lower.hasPrefix("aiagent loop exceeded maximum") {
            return .stepLimit
        }
        if lower.hasPrefix("tool '") || lower.hasPrefix("tool not found:") ||
            lower.hasPrefix("tool loop detected:") || lower.hasPrefix("user denied execution of tool") {
            if lower.hasSuffix("execution timed out") {
                return .toolTimeout
            }
            if lower.hasPrefix("user denied") {
                return .toolDenied
            }
            return .toolFailed
        }
        if lower.hasPrefix("decoding error:") || lower == "invalid http response" ||
            lower.hasPrefix("provider stream ended") || lower.hasPrefix("provider returned an unknown") ||
            text.hasPrefix("模型声明要调用工具") || text.hasPrefix("模型返回的工具调用不完整") {
            return .invalidResponse
        }

        var kind = reason ?? .unknown
        if let prefix = ["模型服务请求失败（HTTP ", "HTTP "].first(where: text.hasPrefix),
           let code = Int(text.dropFirst(prefix.count).prefix(3)) {
            if code == 403 {
                return .forbidden
            }
            if kind == .unknown {
                kind = ErrorClassifier.classify(ModelError.httpError(statusCode: code, body: "")).reason
            }
        }
        if kind == .unknown {
            if lower.hasPrefix("model '") && lower.contains("not found") {
                kind = .modelNotFound
            }
            if text.hasPrefix("请求超时") {
                kind = .timeout
            }
            if text.hasPrefix("设备离线") {
                kind = .offline
            }
            if text.hasPrefix("域名解析失败") {
                kind = .dns
            }
            if text.hasPrefix("无法建立连接") {
                kind = .connection
            }
            if text.hasPrefix("连接中断") || text.hasPrefix("模型响应中断") ||
                text.hasPrefix("模型响应流在结束事件前中断") {
                    kind = .transport
                }
        }
        return .model(kind)
    }
}
