//
//  AppAgentModelDiscovery.swift
//  AppAgent
//
//  获取接口模型目录；对指定候选分别验证文本回复与工具调用。
//  OpenAI 兼容：GET {base}/models   + POST {base}/chat/completions
//  Anthropic ：GET {base}/v1/models + POST {base}/v1/messages
//  base 已以 /v1 结尾时不再重复追加 /v1。
//

import Foundation

/// 「模型 × 协议」候选。同一模型 id 若两种协议都声明支持，则产生两个候选，各自独立勾选与排序。
public struct AppAgentModelCandidate: Sendable, Hashable {
    public var modelId: String
    public var apiProtocol: APIProtocol

    public init(modelId: String, apiProtocol: APIProtocol) {
        self.modelId = modelId
        self.apiProtocol = apiProtocol
    }
}

/// 单个候选的真实可用性探测结果。
public struct AppAgentModelAvailability: Sendable {
    public var candidate: AppAgentModelCandidate
    public var isAvailable: Bool
    /// 首 token 返回时长（秒）；不可用时为 nil。
    public var firstTokenLatency: TimeInterval?
    public enum ToolCheck: Sendable {
        case untested
        case verified
        case unconfirmed(String)
    }
    public var toolCheck: ToolCheck
    /// 不可用原因（面向用户的短文案）。
    public var failureReason: String?

    public init(
        candidate: AppAgentModelCandidate,
        isAvailable: Bool,
        firstTokenLatency: TimeInterval? = nil,
        failureReason: String? = nil,
        toolCheck: ToolCheck = .untested
    ) {
        self.candidate = candidate
        self.isAvailable = isAvailable
        self.firstTokenLatency = firstTokenLatency
        self.failureReason = failureReason
        self.toolCheck = toolCheck
    }
}

public enum AppAgentModelDiscovery {

    /// 自定义网关允许用户分别验证三个对话接口。
    public static let defaultCandidateProtocols: [APIProtocol] = [.openaiResponses, .openaiCompletions, .anthropicMessages]

    public enum DiscoveryError: LocalizedError {
        case noProtocols
        case invalidURL
        case missingAPIKey
        case http(status: Int, body: String)
        case emptyResult
        case transport(String)
        case timeout
        case noContent
        case noToolCall

        public var errorDescription: String? {
            switch self {
            case .noProtocols: return "没有可探查的协议"
            case .invalidURL: return "接口地址无效"
            case .missingAPIKey: return "请填写 API Key"
            case .http(let status, _): return "HTTP \(status)"
            case .emptyResult: return "未能从该接口获取到模型列表"
            case .transport(let msg): return "网络失败：\(msg)"
            case .timeout: return "超时"
            case .noContent: return "未收到完整文本回复"
            case .noToolCall: return "未收到指定的完整工具调用"
            }
        }
    }

    // MARK: - 接口声明支持的模型

    /// 并行探查候选协议，返回「探查成功（返回了非空模型列表）的协议 + 其声明支持的模型 id」。
    /// 全部协议都失败时抛出最后一个错误。
    public static func probeProtocols(
        baseURL: String,
        apiKey: String,
        candidateProtocols: [APIProtocol] = defaultCandidateProtocols,
        customHeaders: [String: String]
    ) async throws -> [(apiProtocol: APIProtocol, modelIDs: [String])] {
        guard !candidateProtocols.isEmpty else { throw DiscoveryError.noProtocols }

        // Responses 与 Chat Completions 共用 /models 和认证方式，目录只读取一次。
        func catalogProtocol(_ proto: APIProtocol) -> APIProtocol {
            proto == .openaiResponses ? .openaiCompletions : proto
        }

        var outcomes: [APIProtocol: Result<[String], Error>] = [:]
        await withTaskGroup(of: (APIProtocol, Result<[String], Error>).self) { group in
            for proto in Set(candidateProtocols.map(catalogProtocol)) {
                group.addTask {
                    do {
                        let ids = try await fetchModelIDs(
                            baseURL: baseURL, apiKey: apiKey, apiProtocol: proto, customHeaders: customHeaders
                        )
                        return (proto, .success(ids))
                    } catch {
                        return (proto, .failure(error))
                    }
                }
            }
            for await (proto, result) in group { outcomes[proto] = result }
        }

        var results: [(apiProtocol: APIProtocol, modelIDs: [String])] = []
        var lastError: Error?
        for proto in candidateProtocols {
            switch outcomes[catalogProtocol(proto)] {
            case .success(let ids) where !ids.isEmpty:
                results.append((apiProtocol: proto, modelIDs: ids))
            case .success:
                lastError = DiscoveryError.emptyResult
                Logger.warning("ModelDiscovery", "protocol \(proto.rawValue): empty model list")
            case .failure(let error):
                lastError = error
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                Logger.warning("ModelDiscovery", "protocol \(proto.rawValue) failed: \(reason)")
                AppAgentDebugLog.shared.record(
                    .info,
                    message: "拉取模型列表失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)",
                    apiProtocol: proto.rawValue
                )
            case nil:
                break
            }
        }
        if results.isEmpty { throw lastError ?? DiscoveryError.emptyResult }
        return results
    }

    /// 探查并展平为「模型 × 协议」候选列表（按协议顺序、组内保持接口返回顺序）。
    public static func discoverCandidates(
        baseURL: String,
        apiKey: String,
        candidateProtocols: [APIProtocol] = defaultCandidateProtocols,
        customHeaders: [String: String]
    ) async throws -> [AppAgentModelCandidate] {
        let groups = try await probeProtocols(
            baseURL: baseURL, apiKey: apiKey, candidateProtocols: candidateProtocols, customHeaders: customHeaders
        )
        return groups.flatMap { group in
            group.modelIDs.map { AppAgentModelCandidate(modelId: $0, apiProtocol: group.apiProtocol) }
        }
    }

    // MARK: - 真实可用性 + 首 token 时延

    /// 验证文本请求完整结束，另用独立请求检查工具调用。
    public static func probeAvailability(
        candidate: AppAgentModelCandidate,
        baseURL: String,
        apiKey: String,
        customHeaders: [String: String],
        contextWindow: Int,
        maxTokens: Int,
        timeout: TimeInterval = 20
    ) async -> AppAgentModelAvailability {
        let settings = AppAgentEndpointSettings(
            baseURL: baseURL,
            apiKey: apiKey,
            enabledModels: [AppAgentModelRef(modelId: candidate.modelId, apiProtocol: candidate.apiProtocol)],
            contextWindow: contextWindow,
            maxTokens: maxTokens
        ).normalized
        guard settings.isUsable else {
            return AppAgentModelAvailability(
                candidate: candidate,
                isAvailable: false,
                failureReason: "接口地址、API Key、模型 id 或 token 上限无效"
            )
        }
        let modelId = settings.enabledModels[0].modelId
        let spec = ModelSpec(
            id: modelId,
            reasoning: false,
            contextWindow: contextWindow,
            maxTokens: maxTokens
        )
        let provider = AnthropicProvider(
            baseURL: settings.baseURL,
            apiKey: settings.apiKey,
            apiProtocol: candidate.apiProtocol,
            customHeaders: customHeaders,
            models: [spec],
            requestTimeout: timeout,
            defaultRequestMaxTokens: probeMaxTokens
        )

        return await measure(candidate: candidate, provider: provider, timeout: timeout)
    }

    private struct ProbeTool: ToolProtocol {
        let name = "confirm_connection"
        let description = "Confirm that a tool call can be returned."
        let parameters = Tool.Schema()
        let safetyLevel = Tool.SafetyLevel.safe

        func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
            .text("OK")
        }
    }

    static func measure(candidate: AppAgentModelCandidate, provider: any ModelProvider,
                        timeout: TimeInterval) async -> AppAgentModelAvailability {
        var latency: TimeInterval?
        do {
            let firstText = try await withTimeout(timeout) {
                let start = ProcessInfo.processInfo.systemUptime
                var first: TimeInterval?
                var stop: ProviderStreamEvent.StopReason?
                let stream = ModelRequestLogContext.$origin.withValue("text_probe") {
                    provider.streamCompletion(messages: [.user("Reply OK.")], system: [], tools: [],
                                              modelId: candidate.modelId)
                }
                for try await event in stream {
                    switch event {
                    case .textDelta(let text) where first == nil && !text.isEmpty:
                        first = ProcessInfo.processInfo.systemUptime - start
                    case .done(let reason):
                        stop = reason
                    default:
                        continue
                    }
                }
                guard let first, stop == .endTurn || stop == .stopSequence else {
                    throw DiscoveryError.noContent
                }
                return first
            }
            latency = firstText
            try Task.checkCancellation()
            try await withTimeout(timeout) {
                let tool = ProbeTool()
                let stream = ModelRequestLogContext.$origin.withValue("tool_probe") {
                    provider.streamCompletion(messages: [.user("Call confirm_connection once with no arguments.")],
                                              system: [], tools: [.content(tool)], modelId: candidate.modelId)
                }
                var calls: [AIAgentMessage.ToolCall] = []
                var stop: ProviderStreamEvent.StopReason?
                for try await event in stream {
                    switch event {
                    case .toolCall(let call):
                        calls.append(call)
                    case .done(let reason):
                        stop = reason
                    default:
                        continue
                    }
                }
                guard stop == .toolUse, calls.count == 1, calls[0].name == tool.name, calls[0].arguments.isEmpty else {
                    throw DiscoveryError.noToolCall
                }
            }
            return AppAgentModelAvailability(candidate: candidate, isAvailable: true, firstTokenLatency: firstText,
                                             toolCheck: .verified)
        } catch {
            let secrets = [provider.apiKey] + Array(provider.customHeaders.values)
            let safeError = ModelNetworkError(error, baseURL: provider.baseURL, secrets: secrets)
            let reason = safeError?.localizedDescription ?? Logger.redactDiagnostic(error.localizedDescription, secrets: secrets)
            let stage = latency == nil ? "文本" : "工具"
            if !Task.isCancelled {
                AppAgentDebugLog.shared.record(.info, message: "\(stage)探测未通过：\(reason)",
                                               apiProtocol: candidate.apiProtocol.rawValue, modelId: candidate.modelId)
            }
            return AppAgentModelAvailability(candidate: candidate, isAvailable: latency != nil, firstTokenLatency: latency,
                                             failureReason: latency == nil ? reason : nil,
                                             toolCheck: latency == nil ? .untested : .unconfirmed(reason))
        }
    }

    /// 并行测试全部候选（默认最多 8 个在飞），每个候选一有结果就回调一次，便于 UI 逐个点亮。
    @discardableResult
    public static func probeAvailability(
        candidates: [AppAgentModelCandidate],
        baseURL: String,
        apiKey: String,
        customHeaders: [String: String],
        contextWindow: Int,
        maxTokens: Int,
        timeout: TimeInterval = 20,
        maxConcurrent: Int = 8,
        onResult: @escaping @Sendable (AppAgentModelAvailability) -> Void = { _ in }
    ) async -> [AppAgentModelAvailability] {
        guard !candidates.isEmpty else { return [] }
        var results: [AppAgentModelAvailability] = []
        await withTaskGroup(of: AppAgentModelAvailability.self) { group in
            var next = 0
            let limit = min(max(1, maxConcurrent), candidates.count)
            while next < limit {
                let candidate = candidates[next]
                group.addTask {
                    await probeAvailability(
                        candidate: candidate, baseURL: baseURL, apiKey: apiKey, customHeaders: customHeaders,
                        contextWindow: contextWindow, maxTokens: maxTokens, timeout: timeout
                    )
                }
                next += 1
            }
            while let result = await group.next() {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                results.append(result)
                onResult(result)
                guard next < candidates.count else { continue }
                let candidate = candidates[next]
                group.addTask {
                    await probeAvailability(
                        candidate: candidate, baseURL: baseURL, apiKey: apiKey, customHeaders: customHeaders,
                        contextWindow: contextWindow, maxTokens: maxTokens, timeout: timeout
                    )
                }
                next += 1
            }
        }
        return results
    }

    // MARK: - 内部实现

    /// 给最小文本回复和完整工具调用留出生成空间。
    private static let probeMaxTokens = 256

    private static func fetchModelIDs(
        baseURL: String,
        apiKey: String,
        apiProtocol: APIProtocol,
        customHeaders: [String: String]
    ) async throws -> [String] {
        guard let url = modelsURL(baseURL: baseURL, apiProtocol: apiProtocol) else {
            throw DiscoveryError.invalidURL
        }
        let settings = AppAgentEndpointSettings(baseURL: baseURL, apiKey: apiKey).normalized
        guard settings.hasUsableAPIKey else {
            throw DiscoveryError.missingAPIKey
        }
        let key = settings.apiKey

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if apiProtocol == .anthropicMessages {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            // 官方服务仅使用 x-api-key；自定义网关保留 Bearer 兼容。
            if url.host?.lowercased() != "api.anthropic.com" {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
        } else {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        for (key, value) in customHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else {
            throw DiscoveryError.transport("invalid response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DiscoveryError.http(status: http.statusCode, body: String(body.prefix(500)))
        }
        return parseModelIDs(from: data)
    }

    /// models 列表 URL：OpenAI 系 `{base}/models`；Anthropic `{base}/v1/models`，
    /// 但 base 已以 `/v1` 结尾时不再重复追加。
    static func modelsURL(baseURL: String, apiProtocol: APIProtocol) -> URL? {
        guard AppAgentEndpointSettings(baseURL: baseURL).hasUsableBaseURL else {
            return nil
        }
        let base = normalizedBase(baseURL)
        guard apiProtocol == .anthropicMessages else {
            return URL(string: base + "/models")
        }
        return URL(string: base.hasSuffix("/v1") ? base + "/models" : base + "/v1/models")
    }

    /// 去掉末尾斜杠与首尾空白。
    static func normalizedBase(_ baseURL: String) -> String {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    /// 解析模型 id：兼容 `{ "data": [ {"id": ...} ] }` 与顶层数组两种形态。
    private static func parseModelIDs(from data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let array: [Any]
        if let obj = root as? [String: Any], let dataArray = obj["data"] as? [Any] {
            array = dataArray
        } else if let topArray = root as? [Any] {
            array = topArray
        } else {
            return []
        }
        return array.compactMap { element in
            if let dict = element as? [String: Any], let id = dict["id"] as? String { return id }
            if let str = element as? String { return str }
            return nil
        }
    }

    /// URLSession 请求。用 `data(for:)` 而不是手写 dataTask + continuation：前者
    /// 响应 Task 取消，`withTimeout` 里输掉的那一路才能真的把请求带走。
    private static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await URLSession.shared.data(for: request)
        } catch {
            throw DiscoveryError.transport(error.localizedDescription)
        }
    }

    /// 给一段异步操作加超时：先完成者胜出，另一方取消。
    private static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard seconds.isFinite, seconds > 0,
              let nanoseconds = UInt64(exactly: (seconds * 1_000_000_000).rounded(.up)) else {
            throw DiscoveryError.timeout
        }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                throw DiscoveryError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw DiscoveryError.timeout }
            return result
        }
    }


}
