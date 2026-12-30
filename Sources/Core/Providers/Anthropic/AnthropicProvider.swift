//
//  AnthropicProvider.swift
//  AppAgent
//

import Foundation

/// ModelProvider implementation for the Anthropic Messages API.
public final class AnthropicProvider: ModelProvider, @unchecked Sendable {
    private struct Configuration: Sendable {
        var baseURL: String
        var apiKey: String
        var apiProtocol: APIProtocol
        var customHeaders: [String: String]
        var models: [ModelSpec]
        var requestTimeout: TimeInterval
        var defaultRequestMaxTokens: Int
    }

    public var name: String {
        apiProtocol.rawValue
    }
    @Locked
    private var configuration: Configuration
    public var baseURL: String {
        configuration.baseURL
    }

    public var apiKey: String {
        configuration.apiKey
    }

    public var apiProtocol: APIProtocol {
        configuration.apiProtocol
    }

    public var customHeaders: [String: String] {
        configuration.customHeaders
    }

    public var models: [ModelSpec] {
        configuration.models
    }

    public var requestTimeout: TimeInterval {
        configuration.requestTimeout
    }

    public var defaultRequestMaxTokens: Int {
        configuration.defaultRequestMaxTokens
    }
    private let concurrencyLimiter: ConcurrencyLimiter
    private let session: URLSession

    /// Anthropic API version, managed internally.
    private let apiVersion = "2023-06-01"

    public convenience init(
        baseURL: String,
        apiKey: String,
        apiProtocol: APIProtocol = .anthropicMessages,
        customHeaders: [String: String] = [:],
        models: [ModelSpec],
        requestTimeout: TimeInterval = 300,
        defaultRequestMaxTokens: Int = 4096,
        maxConcurrency: Int = 5
    ) {
        self.init(
            baseURL: baseURL, apiKey: apiKey, apiProtocol: apiProtocol,
            customHeaders: customHeaders, models: models, requestTimeout: requestTimeout,
            defaultRequestMaxTokens: defaultRequestMaxTokens, maxConcurrency: maxConcurrency,
            session: Self.makeSession(requestTimeout: requestTimeout)
        )
    }

    /// Internal transport injection for deterministic request tests.
    init(
        baseURL: String,
        apiKey: String,
        apiProtocol: APIProtocol = .anthropicMessages,
        customHeaders: [String: String] = [:],
        models: [ModelSpec],
        requestTimeout: TimeInterval = 300,
        defaultRequestMaxTokens: Int = 4096,
        maxConcurrency: Int = 5,
        session: URLSession
    ) {
        precondition(!models.isEmpty, "AnthropicProvider requires at least one model")
        precondition(defaultRequestMaxTokens > 0, "defaultRequestMaxTokens must be positive")
        self._configuration = Locked(
            wrappedValue: Configuration(
                baseURL: baseURL,
                apiKey: apiKey,
                apiProtocol: apiProtocol,
                customHeaders: customHeaders,
                models: models,
                requestTimeout: requestTimeout,
                defaultRequestMaxTokens: defaultRequestMaxTokens
            )
        )
        self.concurrencyLimiter = ConcurrencyLimiter(limit: maxConcurrency)
        self.session = session
    }

    /// Update the request configuration in place.
    ///
    /// Existing sessions may retain this provider instance. Updating the
    /// configuration in place lets those sessions use the new endpoint,
    /// credentials, protocol, headers, and model specs on their next run.
    /// A request already building or streaming keeps its captured snapshot.
    public func updateConfiguration(
        baseURL: String,
        apiKey: String,
        apiProtocol: APIProtocol,
        customHeaders: [String: String],
        models: [ModelSpec],
        requestTimeout: TimeInterval? = nil,
        defaultRequestMaxTokens: Int? = nil
    ) {
        precondition(!models.isEmpty, "AnthropicProvider requires at least one model")
        let current = configuration
        let next = Configuration(
            baseURL: baseURL,
            apiKey: apiKey,
            apiProtocol: apiProtocol,
            customHeaders: customHeaders,
            models: models,
            requestTimeout: requestTimeout ?? current.requestTimeout,
            defaultRequestMaxTokens: defaultRequestMaxTokens ?? current.defaultRequestMaxTokens
        )
        precondition(next.defaultRequestMaxTokens > 0, "defaultRequestMaxTokens must be positive")
        configuration = next
    }

    /// 每个 provider 自己一条 session，不用 `URLSession.shared`。
    ///
    /// 关键是 `shouldUseExtendedBackgroundIdleMode`：它只能在 configuration 上开，
    /// 作用是请求系统在 App 进入后台时**尽量保住已建立的 TCP 连接**。这是「切后台再回来」
    /// 这条路径上唯一能提高连接存活率的开关，`.shared` 拿不到。
    /// 连接活下来最好，没活下来也不再表现为无限期卡住 —— 由 `StreamIdleGuard` 判死重试。
    ///
    /// `timeoutIntervalForRequest` 与 `buildRequest` 里的 `request.timeoutInterval` 是同一个
    /// 语义（两次无数据之间的上限），两处都写是因为 `URLRequest` 自带 60s 默认值、不写就会
    /// 悄悄盖掉配置；两处取同一个 `requestTimeout`，不许各写一个数。
    private static func makeSession(requestTimeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.shouldUseExtendedBackgroundIdleMode = true
        configuration.timeoutIntervalForRequest = requestTimeout
        return URLSession(configuration: configuration)
    }

    /// Stream a completion from the model.
    ///
    /// Full lifecycle:
    /// 1. Acquire a concurrency slot (waits if at limit)
    /// 2. Build the HTTP request via `buildRequest`
    /// 3. Send the request and stream the SSE response
    /// 4. Parse SSE events into `ProviderStreamEvent`s
    /// 5. Release the concurrency slot
    public func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // 额度的取与放由 withPermit 配对，提前 return / 抛错都不会漏还。
                    try await self.concurrencyLimiter.withPermit {
                        let configuration = self.configuration
                        guard let spec = configuration.models.first(where: { model in
                            model.id == modelId
                        }) else {
                            throw ModelError.providerError("Model '\(modelId)' not found in provider '\(self.name)'")
                        }
                        try Task.checkCancellation()
                        let requestMaxTokens = min(spec.maxTokens, configuration.defaultRequestMaxTokens)
                        StreamIdleGuard.Activity.current?.state.mutate {
                            $0.metrics.buildStarted = ProcessInfo.processInfo.systemUptime
                        }
                        let request = try self.buildRequest(
                            messages: messages,
                            system: system,
                            tools: tools,
                            modelId: modelId,
                            maxTokens: requestMaxTokens,
                            configuration: configuration
                        )
                        let trace = ProviderWireTrace(
                            requestID: ModelRequestLogContext.requestID ?? UUID().uuidString,
                            apiProtocol: configuration.apiProtocol,
                            secrets: [configuration.apiKey] + Array(configuration.customHeaders.values)
                        )
                        if Logger.logsProviderPayloads {
                            trace.record(
                                phase: "request",
                                payload: String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                            )
                        } else {
                            trace.record(
                                phase: "request_size",
                                payload: "bytes=\(request.httpBody?.count ?? 0) messages=\(messages.count) tools=\(tools.count)"
                            )
                        }

                        // 最低支持 iOS 15 / macOS 12，`URLSession.bytes` 一定可用——
                        // 原来的 iOS 13/14 delegate 降级路径已随最低版本上调删除。
                        try await self.streamWithBytes(
                            request: request,
                            tools: tools,
                            trace: trace,
                            continuation: continuation
                        )
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    // MARK: - SSE streaming via URLSession.bytes

    private func streamWithBytes(
        request: URLRequest,
        tools: [ContentOrCacheControl<any ToolProtocol>],
        trace: ProviderWireTrace,
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        do {
            try await receiveResponse(
                request: request,
                tools: tools,
                trace: trace,
                continuation: continuation
            )
        } catch {
            if ErrorClassifier.isCancellation(error) {
                trace.record(phase: "cancelled", payload: "request cancelled")
            } else {
                let network = ModelNetworkError(error, baseURL: request.url?.absoluteString ?? "", secrets: trace.secrets)
                trace.record(phase: "stream_error", payload: network?.localizedDescription ?? error.localizedDescription)
            }
            throw error
        }
    }

    // URLSession 的委托不继承任务局部值。每次请求只关联自己的计时状态。
    private final class UploadObserver: NSObject, URLSessionTaskDelegate {
        let activity: StreamIdleGuard.Activity

        let requestID: String

        init(_ activity: StreamIdleGuard.Activity, requestID: String) {
            self.requestID = requestID
            self.activity = activity
        }

        // Skip empty cache probes. Each real transaction can include both server work and network time.
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            for (index, item) in metrics.transactionMetrics.enumerated() {
                guard item.countOfRequestBodyBytesSent > 0 || item.countOfResponseBodyBytesReceived > 0 else {
                    continue
                }
                var timing = ""
                for (name, start, end) in [
                    ("connectMs", item.connectStartDate, item.connectEndDate),
                    ("uploadMs", item.requestStartDate, item.requestEndDate),
                    ("waitMs", item.requestEndDate, item.responseStartDate)
                ] {
                    if let start, let end, end >= start {
                        timing += " \(name)=\(Int(end.timeIntervalSince(start) * 1000))"
                    }
                }
                Logger.debug("ModelHTTP", "transferMetrics request=\(requestID) transaction=\(index) "
                             + "sentBytes=\(item.countOfRequestBodyBytesSent) receivedBytes=\(item.countOfResponseBodyBytesReceived) "
                             + "reused=\(item.isReusedConnection ? 1 : 0)" + timing)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            activity.uploaded(total: totalBytesSent, expected: totalBytesExpectedToSend)
        }
    }

    private func receiveResponse(
        request: URLRequest,
        tools: [ContentOrCacheControl<any ToolProtocol>],
        trace: ProviderWireTrace,
        continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation
    ) async throws {
        let bytes = try await responseBytes(request: request, trace: trace)
        var decoder = ProviderSSEStreamDecoder(apiProtocol: trace.apiProtocol, trace: trace, tools: tools)
        defer {
            if trace.apiProtocol == .openaiResponses {
                Logger.debug("ModelHTTP", "streamMetrics request=\(trace.requestID) \(decoder.responseMetrics.summary)")
            }
        }
        try await decoder.consume(bytes) { event in
            continuation.yield(event)
        }
        trace.record(phase: "eof", payload: "lines=\(decoder.lineCount)")
        continuation.finish()
    }

    // 错误页可能是没有换行的长文本。按字节停止读取，不等待整行或影响成功的流式响应。
    static func errorBody<Bytes: AsyncSequence>(_ bytes: Bytes) async throws -> String where Bytes.Element == UInt8 {
        let limit = 64 * 1024
        var result: [UInt8] = []
        for try await byte in bytes {
            if result.count == limit {
                return String(decoding: result, as: UTF8.self) + "\n[truncated]"
            }
            result.append(byte)
        }
        return String(decoding: result, as: UTF8.self)
    }

    private func responseBytes(request: URLRequest, trace: ProviderWireTrace) async throws -> URLSession.AsyncBytes {
        let activity = StreamIdleGuard.Activity.current
        let observer = request.httpBody?.isEmpty == false ? activity.map {
            UploadObserver($0, requestID: trace.requestID)
        } : nil
        activity?.state.mutate {
            $0.networkStarted = true
            $0.uploadPendingSince = observer == nil ? nil : Date()
            $0.metrics.networkStarted = ProcessInfo.processInfo.systemUptime
            $0.metrics.requestBytes = request.httpBody?.count
        }
        activity?.onPhase?(.connecting)
        let (bytes, response) = try await session.bytes(for: request, delegate: observer)
        activity?.state.mutate {
            $0.metrics.headersReceived = ProcessInfo.processInfo.systemUptime
        }
        activity?.onPhase?(.receiving)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ModelError.invalidResponse
        }
        // 只记录用于排查的响应元信息，认证头、Cookie 和 URL query 不进入日志。
        trace.record(
            phase: "http_response",
            payload: "status=\(httpResponse.statusCode) contentType=\(httpResponse.mimeType ?? "-") requestID=\(httpResponse.value(forHTTPHeaderField: "x-request-id") ?? httpResponse.value(forHTTPHeaderField: "request-id") ?? "-")"
        )

        if !(200..<300).contains(httpResponse.statusCode) {
            let body = try await Self.errorBody(bytes)
            trace.record(phase: "http_error_body", sequence: 1, payload: body)
            throw ModelError.httpError(
                statusCode: httpResponse.statusCode, body: body, advice: HTTPRetryAdvice(httpResponse))
        }

        return bytes
    }

    // MARK: - Private

    /// Capture URLs and redaction inputs together so an update cannot mix configurations.
    /// These raw values are internal and must be sanitized before tool output.
    var endpointConfigurationForDiagnostics: (
        baseURL: String, requestURL: URL?, apiProtocol: APIProtocol, secrets: [String]
    ) {
        let snapshot = configuration
        return (
            snapshot.baseURL,
            try? Self.requestURL(baseURL: snapshot.baseURL, apiProtocol: snapshot.apiProtocol),
            snapshot.apiProtocol,
            [snapshot.apiKey] + Array(snapshot.customHeaders.values)
        )
    }

    private static func requestURL(baseURL: String, apiProtocol: APIProtocol) throws -> URL {
        let effectiveBase = baseURL.isEmpty
            ? (apiProtocol == .anthropicMessages ? "https://api.anthropic.com" : "https://api.openai.com/v1")
            : baseURL
        let base = effectiveBase.hasSuffix("/") ? String(effectiveBase.dropLast()) : effectiveBase
        let endpoint: String
        switch apiProtocol {
        case .anthropicMessages:
            endpoint = base.hasSuffix("/v1/messages")
                ? base
                : (base.hasSuffix("/v1") ? "\(base)/messages" : "\(base)/v1/messages")
        case .openaiCompletions:
            endpoint = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
        case .openaiResponses:
            endpoint = base.hasSuffix("/responses") ? base : "\(base)/responses"
        default:
            throw ModelError.providerError("API protocol '\(apiProtocol.rawValue)' is not implemented")
        }
        guard let url = URL(string: endpoint) else {
            throw ModelError.invalidURL
        }
        return url
    }

    /// Build the URLRequest for the Anthropic Messages API.
    ///
    /// Constructs the URL, sets HTTP headers (x-api-key, anthropic-version, Content-Type,
    /// custom headers), and serializes the JSON body using the provided `model` configuration
    /// for model ID and max tokens.
    private func buildRequest(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String,
        maxTokens: Int,
        configuration: Configuration
    ) throws -> URLRequest {
        switch configuration.apiProtocol {
        case .anthropicMessages:
            return try buildAnthropicMessagesRequest(
                messages: messages,
                system: system,
                tools: tools,
                modelId: modelId,
                maxTokens: maxTokens,
                configuration: configuration
            )
        case .openaiCompletions:
            return try buildOpenAIChatCompletionsRequest(
                messages: messages,
                system: system,
                tools: tools,
                modelId: modelId,
                maxTokens: maxTokens,
                configuration: configuration
            )
        case .openaiResponses:
            return try buildOpenAIResponsesRequest(
                messages: messages,
                system: system,
                tools: tools,
                modelId: modelId,
                maxTokens: maxTokens,
                configuration: configuration
            )
        default:
            throw ModelError.providerError("API protocol '\(configuration.apiProtocol.rawValue)' is not implemented")
        }
    }

    private func buildAnthropicMessagesRequest(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String,
        maxTokens: Int,
        configuration: Configuration
    ) throws -> URLRequest {
        let url = try Self.requestURL(baseURL: configuration.baseURL, apiProtocol: .anthropicMessages)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")

        for (key, value) in configuration.customHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        // Build request body manually to support cache_control in system/tools
        let anthropicMessages = AnthropicMapper.toAnthropicMessages(messages)
        var systemBlocks = AnthropicMapper.toAnthropicSystem(system)
        var toolsArray = AnthropicMapper.toAnthropicTools(tools)

        let messagesEncoder = JSONEncoder()
        let messagesData = try messagesEncoder.encode(anthropicMessages)
        var messagesJSON = try JSONSerialization.jsonObject(with: messagesData) as? [[String: Any]] ?? []
        // 自动断点只在模型声明支持显式缓存时下发（与 Responses 侧同一个开关、同一种语义）：
        // 不识别 cache_control 的兼容网关不会被字段打挂。调用方自己放的 .cacheControl
        // 标记是显式意图，不受开关影响，照常透传。
        let explicitCaching = configuration.models.first { model in
            model.id == modelId
        }?.supportsExplicitPromptCaching == true
        if explicitCaching {
            AnthropicMapper.applyCacheBreakpoints(system: &systemBlocks, tools: &toolsArray, messages: &messagesJSON)
        }

        var body: [String: Any] = [
            "model": modelId,
            "max_tokens": maxTokens,
            "stream": true,
            "messages": messagesJSON
        ]

        if !systemBlocks.isEmpty {
            body["system"] = systemBlocks
        }

        // Anthropic API rejects empty tools array
        if !toolsArray.isEmpty {
            body["tools"] = toolsArray
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        return request
    }

    private func buildOpenAIChatCompletionsRequest(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String,
        maxTokens: Int,
        configuration: Configuration
    ) throws -> URLRequest {
        let url = try Self.requestURL(baseURL: configuration.baseURL, apiProtocol: .openaiCompletions)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")

        for (key, value) in configuration.customHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let toolDefinitions = OpenAIChatCompletionsMapper.toTools(tools)
        let modelName = modelId.split(separator: "/").last?.lowercased() ?? ""
        let isGPT5 = modelName == "gpt-5" || modelName.hasPrefix("gpt-5.") || modelName.hasPrefix("gpt-5-")
        let outputLimitKey = isGPT5 ? "max_completion_tokens" : "max_tokens"
        var body: [String: Any] = [
            "model": modelId,
            outputLimitKey: maxTokens,
            "stream": true,
            "messages": OpenAIChatCompletionsMapper.toMessages(messages, system: system)
        ]

        if !toolDefinitions.isEmpty {
            body["tools"] = toolDefinitions
            body["tool_choice"] = "auto"
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        return request
    }

    private func buildOpenAIResponsesRequest(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String,
        maxTokens: Int,
        configuration: Configuration
    ) throws -> URLRequest {
        let url = try Self.requestURL(baseURL: configuration.baseURL, apiProtocol: .openaiResponses)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")

        for (key, value) in configuration.customHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let model = configuration.models.first { model in
            model.id == modelId
        }
        var body = OpenAIResponsesMapper.promptFields(
            system: system, messages: messages,
            explicitCaching: model?.supportsExplicitPromptCaching == true
        )
        body["model"] = modelId
        body["max_output_tokens"] = maxTokens
        body["stream"] = true

        let toolDefinitions = OpenAIResponsesMapper.toTools(tools)
        if !toolDefinitions.isEmpty {
            body["tools"] = toolDefinitions
            body["tool_choice"] = "auto"
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        return request
    }
}

extension AnthropicProvider: NativeWebSearching {
    func webCompletion(prompt: String, limit: Int, modelId: String, automatic: Bool) async throws -> NativeSearchResult? {
        try await concurrencyLimiter.withPermit {
            try Task.checkCancellation()
            let config = self.configuration
            guard let model = config.models.first(where: { spec in
                spec.id == modelId
            }) else {
                return nil
            }
            var request = try self.buildRequest(
                messages: [.user(prompt)], system: [], tools: [], modelId: modelId,
                maxTokens: min(1024, model.maxTokens, config.defaultRequestMaxTokens), configuration: config
            )
            guard let data = request.httpBody,
                  var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ModelError.invalidResponse
            }
            switch config.apiProtocol {
            case .openaiResponses:
                body["tools"] = [["type": "web_search", "search_context_size": "low"]]
                body["tool_choice"] = automatic ? "auto" : "required"
                if automatic {
                    body["max_tool_calls"] = 1
                }
                body["store"] = false
            case .openaiCompletions:
                guard !automatic else {
                    return nil
                }
                body["web_search_options"] = ["search_context_size": "low"]
            case .anthropicMessages:
                body["tools"] = [["type": "web_search_20250305", "name": "web_search", "max_uses": 1]]
            default:
                return nil
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let trace = ProviderWireTrace(requestID: UUID().uuidString, apiProtocol: config.apiProtocol,
                                          secrets: [config.apiKey] + Array(config.customHeaders.values))
            return try await ModelRequestLogContext.$origin.withValue(automatic ? "suggestion" : "web_search") {
                let bytes = try await self.responseBytes(request: request, trace: trace)
                var decoder = ProviderSSEStreamDecoder(apiProtocol: config.apiProtocol, trace: trace)
                decoder.search = NativeSearchResult(limit: limit)
                try await decoder.consume(bytes) { _ in
                    // The decoder aggregates the answer and its citations together.
                }
                try Task.checkCancellation()
                return decoder.search
            }
        }
    }
}

/// 记录应用层报文；不记录认证头。完整 payload 分块后仍走既有日志轮转与导出。
/// 请求体与逐行响应只在 `Logger.logsProviderPayloads` 打开时完整记录；其余阶段（状态、错误、结束路径）总是记录。
struct ProviderWireTrace: Sendable {
    let requestID: String
    let apiProtocol: APIProtocol
    let secrets: [String]

    /// 体积随对话增长或按 token 计数的阶段。
    static let payloadPhases: Set<String> = ["request", "response_line", "sse"]

    func record(phase: String, sequence: Int = 0, payload: @autoclosure () -> String) {
        guard Logger.isEnabled, Logger.minimumLevel <= .debug else {
            return
        }
        guard Logger.logsProviderPayloads || !Self.payloadPhases.contains(phase) else {
            return
        }
        Logger.diagnosticPayload(
            "ModelHTTP",
            metadata: "wire request=\(requestID) protocol=\(apiProtocol.rawValue) origin=\(ModelRequestLogContext.origin) phase=\(phase) seq=\(sequence) time=\(AppAgentRunLog.stamp(Date()))",
            payload: payload(),
            secrets: secrets
        )
    }
}

/// 先记录每条收到的文本，再解析；未知格式、解码失败和 EOF 尾帧也有原文可查。
struct ProviderSSEStreamDecoder {
    let apiProtocol: APIProtocol
    let trace: ProviderWireTrace
    private var parser = SSEParser()
    private var sawSSE = false
    private let tools: [ContentOrCacheControl<any ToolProtocol>]
    private var anthropic = AnthropicMapper.StreamState()
    private var chatToolCalls: [Int: OpenAIChatCompletionsMapper.ActiveToolCall] = [:]
    private var responsesToolCalls: [Int: OpenAIResponsesMapper.ActiveToolCall] = [:]
    private(set) var lineCount = 0
    private(set) var responseMetrics = ResponsesStreamMetrics()
    private var receivedTerminal = false
    var search: NativeSearchResult?

    init(apiProtocol: APIProtocol, trace: ProviderWireTrace, tools: [ContentOrCacheControl<any ToolProtocol>] = []) {
        self.tools = tools
        self.apiProtocol = apiProtocol
        self.trace = trace
    }

    mutating func consume<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        yield: (ProviderStreamEvent) -> Void
    ) async throws where Bytes.Element == UInt8 {
        var lines = SSELineBuffer()
        var awaitingFirstByte = true
        var iterator = bytes.makeAsyncIterator()
        var receiveError: Error?
        while true {
            let byte: UInt8?
            do {
                byte = try await iterator.next()
            } catch {
                // Cancellation must stop consumption without publishing any buffered output.
                if ErrorClassifier.isCancellation(error) { throw error }
                receiveError = error
                break
            }
            guard let byte else { break }

            // 只记录传输进度。首字节和事件元数据都不能延长首内容等待时间。
            if awaitingFirstByte {
                awaitingFirstByte = false
                StreamIdleGuard.Activity.current?.state.mutate {
                    $0.metrics.firstBodyByte = ProcessInfo.processInfo.systemUptime
                }
            }
            if let line = lines.append(byte) {
                try Task.checkCancellation()
                try processLine(line).forEach(yield)
            }
        }
        try Task.checkCancellation()
        if let line = lines.finish() {
            try processLine(line).forEach(yield)
        }
        try finish(receiveError: receiveError, yield: yield)
    }

    mutating func processLine(_ line: String) throws -> [ProviderStreamEvent] {
        StreamIdleGuard.Activity.current?.receivedLine()
        if line.hasPrefix(":") {
            StreamIdleGuard.Activity.current?.receivedSignal(heartbeat: true)
        }
        lineCount += 1
        trace.record(phase: "response_line", sequence: lineCount, payload: line)
        guard let event = parser.processLine(line) else {
            return []
        }
        return try decode(event, source: "sse")
    }

    mutating func finish(receiveError: Error? = nil, yield: (ProviderStreamEvent) -> Void) throws {
        var tail: [ProviderStreamEvent] = []
        if let event = parser.flush() {
            do {
                tail = try decode(event, source: "sse_flush")
            } catch {
                throw receiveError ?? error
            }
        }
        if receivedTerminal, receiveError == nil {
            tail.forEach(yield)
            return
        }
        // A complete text delta is useful even when the response itself is incomplete.
        for case .textDelta(let text) in tail {
            yield(.textDelta(text))
        }
        throw receiveError ?? ModelError.incompleteStream
    }

    private mutating func decode(_ event: SSEEvent, source: String) throws -> [ProviderStreamEvent] {
        if !sawSSE {
            sawSSE = true
            StreamIdleGuard.Activity.current?.state.mutate {
                $0.metrics.firstSSE = ProcessInfo.processInfo.systemUptime
            }
        }

        if event.event == "ping" || event.event == "heartbeat" {
            StreamIdleGuard.Activity.current?.receivedSignal(heartbeat: true)
        }

        // 原文已在 response_line 中；这里仅标明实际采用的解析路径。
        trace.record(phase: source, sequence: lineCount, payload: "event=\(event.event)")
        if apiProtocol == .openaiResponses {
            responseMetrics.record(event)
        }
        if let error = parseProviderErrorPayload(event.data, eventType: event.event) {
            trace.record(phase: "sse_error", sequence: lineCount, payload: error.localizedDescription)
            throw error
        }
        let events: [ProviderStreamEvent]
        do {
            events = try parse(event)
        } catch ModelError.malformedToolCall(let detail) where apiProtocol != .openaiResponses {
            Logger.warning("ModelHTTP", "\(detail)，chunk=\(event.data.prefix(500))")
            throw ModelError.malformedToolCall(detail)
        }
        if search != nil, !receivedTerminal {
            search?.record(event, events: events, api: apiProtocol)
        }
        return events.filter { event in
            if case .usage = event { return true }
            guard !receivedTerminal else { return false }
            if case .done = event {
                receivedTerminal = true
            }
            return true
        }
    }

    private mutating func parse(_ event: SSEEvent) throws -> [ProviderStreamEvent] {
        let events: [ProviderStreamEvent]
        switch apiProtocol {
        case .anthropicMessages:
            events = try AnthropicMapper.parseSSEEvent(event, state: &anthropic, usageOnly: receivedTerminal)
        case .openaiCompletions:
            events = try OpenAIChatCompletionsMapper.parseSSEEvent(
                event, activeToolCalls: &chatToolCalls, usageOnly: receivedTerminal
            )
        case .openaiResponses:
            events = try OpenAIResponsesMapper.parseSSEEvent(
                event, activeToolCalls: &responsesToolCalls, usageOnly: receivedTerminal
            )
        default:
            return []
        }

        // 网关可以用空串表示无参调用，但不能因此漏掉工具声明的必填参数。
        for case .toolCall(let call) in events {
            try validateRequiredArguments(call)
        }
        return events
    }

    private func validateRequiredArguments(_ call: AIAgentMessage.ToolCall) throws {
        for case .content(let tool) in tools where tool.name == call.name {
            for key in tool.parameters.required where call.arguments[key] == nil {
                throw ModelError.malformedToolCall("\(call.name) 缺少必填参数 \(key)")
            }
            return
        }
    }
}

func parseProviderErrorPayload(_ payload: String, eventType: String? = nil) -> ModelError? {
    guard let data = payload.data(using: .utf8),
          let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        if eventType == "error" || eventType == "response.failed" {
            return .upstreamError(type: eventType, message: payload)
        }
        return nil
    }
    let kind = envelope["type"] as? String ?? eventType
    let response = envelope["response"] as? [String: Any]
    let error = response?["error"] as? [String: Any] ?? envelope["error"] as? [String: Any]
    let isFailure = kind == "response.failed" || kind == "error" || response?["status"] as? String == "failed"
    guard error != nil || isFailure else {
        return nil
    }
    // Anthropic/Chat Completions 使用 error；Responses 还使用 response.error 或顶层 code/message。
    let details = error ?? envelope
    let type = error?["type"] as? String ?? (isFailure ? kind : nil)
    let code = details["code"] as? String
    let message = details["message"] as? String ?? "上游模型服务返回未命名错误"
    return .upstreamError(type: type, code: code, message: message)
}
