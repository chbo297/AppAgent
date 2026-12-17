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
        case invalidCatalog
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
            case .emptyResult: return "该接口返回的模型列表为空"
            case .invalidCatalog: return "无法解析该接口返回的模型列表"
            case .transport(let msg): return "网络失败：\(msg)"
            case .timeout: return "超时"
            case .noContent: return "未收到完整文本回复"
            case .noToolCall: return "未收到指定的完整工具调用"
            }
        }
    }

    // MARK: - 接口声明支持的模型

    /// 并行探查候选协议，返回「探查成功（返回了非空模型列表）的协议 + 其声明支持的模型 id」。
    /// 没有可用模型时保留最后一次请求或解析错误，只有目录均为空时才报告空列表。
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
        if results.isEmpty {
            throw lastError ?? DiscoveryError.emptyResult
        }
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
        let endpoint = AppAgentEndpointSettings(
            baseURL: baseURL, apiKey: apiKey, customHeaders: customHeaders,
            contextWindow: contextWindow, maxTokens: maxTokens
        )
        guard let provider = probeProvider(for: candidate, endpoint: endpoint, timeout: timeout) else {
            return AppAgentModelAvailability(
                candidate: candidate,
                isAvailable: false,
                failureReason: "接口地址、API Key、模型 id 或 token 上限无效"
            )
        }
        return await measure(candidate: candidate, provider: provider, timeout: timeout)
    }

    private static func probeProvider(
        for candidate: AppAgentModelCandidate, endpoint: AppAgentEndpointSettings, timeout: TimeInterval
    ) -> AnthropicProvider? {
        var settings = endpoint
        settings.enabledModels = [AppAgentModelRef(modelId: candidate.modelId, apiProtocol: candidate.apiProtocol)]
        settings = settings.normalized
        guard settings.isUsable else {
            return nil
        }
        let spec = ModelSpec(
            id: settings.enabledModels[0].modelId, reasoning: false,
            contextWindow: settings.contextWindow, maxTokens: settings.maxTokens
        )
        return AnthropicProvider(
            baseURL: settings.baseURL, apiKey: settings.apiKey, apiProtocol: candidate.apiProtocol,
            customHeaders: settings.customHeaders, models: [spec], requestTimeout: timeout,
            defaultRequestMaxTokens: probeMaxTokens
        )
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
            let firstText = try await measureText(candidate, provider: provider, timeout: timeout)
            latency = firstText
            try Task.checkCancellation()
            try await verifyToolCall(candidate, provider: provider, timeout: timeout)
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

    private static func measureText(
        _ candidate: AppAgentModelCandidate, provider: any ModelProvider, timeout: TimeInterval
    ) async throws -> TimeInterval {
        try await withTimeout(timeout) {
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
    }

    private static func verifyToolCall(
        _ candidate: AppAgentModelCandidate, provider: any ModelProvider, timeout: TimeInterval
    ) async throws {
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
    }

    /// 自动选型的失败摘要，不携带原始请求、响应或凭据。
    public enum SelectionFailure: Error, Sendable, Hashable {
        case noText
        case noToolCall
        case request(FailoverReason)
    }

    /// 自动选型先测完整文本回复的首个文本耗时，再按速度逐个验证工具调用，命中即停。
    /// 并发数只约束本次文本测速。只有整组未选中时才回传一次失败原因。
    public static func fastestToolCapableModel(
        candidates: [AppAgentModelCandidate],
        settings: AppAgentEndpointSettings,
        maxConcurrent: Int = 3,
        timeout: TimeInterval = 20,
        onFailure: ((SelectionFailure) -> Void)? = nil
    ) async throws -> AppAgentModelCandidate? {
        try await selectFastest(candidates: candidates, maxConcurrent: maxConcurrent, onFailure: onFailure) { candidate in
            guard let provider = probeProvider(for: candidate, endpoint: settings, timeout: timeout) else {
                return nil
            }
            return try await measureText(candidate, provider: provider, timeout: timeout)
        } verify: { candidate in
            guard let provider = probeProvider(for: candidate, endpoint: settings, timeout: timeout) else {
                return false
            }
            try await verifyToolCall(candidate, provider: provider, timeout: timeout)
            return true
        }
    }

    private static func probeFailure(_ error: Error, fallback: SelectionFailure) -> SelectionFailure {
        if case DiscoveryError.timeout = error {
            return .request(.timeout)
        }
        let reason = ErrorClassifier.classify(error).reason
        return reason == .unknown ? fallback : .request(reason)
    }

    static func selectFastest(
        candidates: [AppAgentModelCandidate],
        maxConcurrent: Int,
        onFailure: ((SelectionFailure) -> Void)? = nil,
        measure: @escaping @Sendable (AppAgentModelCandidate) async throws -> TimeInterval?,
        verify: (AppAgentModelCandidate) async throws -> Bool
    ) async throws -> AppAgentModelCandidate? {
        try Task.checkCancellation()
        typealias Timing = (AppAgentModelCandidate, TimeInterval)
        let timings = await runProbes(candidates: candidates, maxConcurrent: maxConcurrent) { candidate in
            do {
                guard let latency = try await measure(candidate), latency.isFinite, latency >= 0 else {
                    return Result<Timing, SelectionFailure>.failure(.noText)
                }
                return .success((candidate, latency))
            } catch {
                return .failure(probeFailure(error, fallback: .noText))
            }
        }
        try Task.checkCancellation()
        var failures = Set<SelectionFailure>()
        let ranked = timings.compactMap { result -> Timing? in
            switch result {
            case .success(let timing):
                return timing
            case .failure(let failure):
                failures.insert(failure)
                return nil
            }
        }.sorted { lhs, rhs in
            lhs.1 < rhs.1
        }

        // 只看实际到达的最后一个阶段。不同候选失败原因不一致时，避免将单项错误归因给整个账号。
        if !ranked.isEmpty {
            failures.removeAll()
        }
        for (candidate, _) in ranked {
            try Task.checkCancellation()
            do {
                if try await verify(candidate) {
                    try Task.checkCancellation()
                    return candidate
                }
                failures.insert(.noToolCall)
            } catch {
                failures.insert(probeFailure(error, fallback: .noToolCall))
            }
        }
        try Task.checkCancellation()
        if failures.count == 1, let common = failures.first {
            onFailure?(common)
        } else {
            onFailure?(ranked.isEmpty ? .noText : .noToolCall)
        }
        return nil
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
        await runProbes(candidates: candidates, maxConcurrent: maxConcurrent, onResult: onResult) { candidate in
            await probeAvailability(
                candidate: candidate, baseURL: baseURL, apiKey: apiKey, customHeaders: customHeaders,
                contextWindow: contextWindow, maxTokens: maxTokens, timeout: timeout
            )
        }
    }

    // 只为当前可运行的候选创建任务，完成一个再从队首补一个。
    private static func runProbes<Result: Sendable>(
        candidates: [AppAgentModelCandidate],
        maxConcurrent: Int,
        onResult: (@Sendable (Result) -> Void)? = nil,
        probe: @escaping @Sendable (AppAgentModelCandidate) async -> Result
    ) async -> [Result] {
        await withTaskGroup(of: Result.self) { group in
            var results: [Result] = []
            var queue = candidates.makeIterator()
            let limit = max(1, maxConcurrent)
            var running = 0
            while !Task.isCancelled {
                while running < limit, let candidate = queue.next() {
                    guard !Task.isCancelled else {
                        return results
                    }
                    group.addTask {
                        await probe(candidate)
                    }
                    running += 1
                }
                guard let result = await group.next(), !Task.isCancelled else {
                    break
                }
                running -= 1
                results.append(result)
                onResult?(result)
            }
            return results
        }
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
        return try parseModelIDs(from: data)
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

    /// 兼容顶层数组和常见的模型列表字段。按原顺序保留有效项，单个异常条目不影响其他模型。
    static func parseModelIDs(from data: Data) throws -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw DiscoveryError.invalidCatalog
        }
        let object = root as? [String: Any]
        let nested = object?["data"] as? [String: Any]
        let sources: [Any?] = [root, object?["data"], object?["models"], nested?["models"]]
        let lists = sources.compactMap { value in
            value as? [Any]
        }
        for list in lists {
            let ids = list.compactMap(modelID)
            if !ids.isEmpty {
                return ids
            }
        }

        // 缺少列表、非空列表中没有可识别的模型，或服务返回错误时，不能推断账号没有模型。
        let error = object?["error"]
        guard !lists.isEmpty, lists.allSatisfy(\.isEmpty), error == nil || error is NSNull else {
            throw DiscoveryError.invalidCatalog
        }
        return []
    }

    private static func modelID(_ item: Any) -> String? {
        let fields = item as? [String: Any]
        let values: [Any?] = [item, fields?["id"], fields?["model_id"], fields?["modelId"], fields?["model"]]
        for value in values {
            if let id = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                return id
            }
        }
        return nil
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
