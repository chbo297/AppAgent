import Foundation
import XCTest
@testable import AppAgent

final class PromptCachingConfigurationTests: XCTestCase {
    func testCapabilityDefaultsCodableAndPersistence() throws {
        let undeclaredJSON = Data(#"{"modelId":"undeclared","apiProtocol":"openai-responses"}"#.utf8)
        let undeclared = try JSONDecoder().decode(AppAgentModelRef.self, from: undeclaredJSON)
        XCTAssertFalse(undeclared.supportsExplicitPromptCaching)
        XCTAssertFalse(AppAgentModelRef(modelId: "undeclared", apiProtocol: .openaiResponses).supportsExplicitPromptCaching)
        XCTAssertFalse(ModelSpec(id: "undeclared").supportsExplicitPromptCaching)
        let undeclaredSpec = try JSONDecoder().decode(ModelSpec.self, from: Data(#"{"id":"undeclared"}"#.utf8))
        XCTAssertFalse(undeclaredSpec.supportsExplicitPromptCaching)

        let suite = "PromptCachingConfigurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        for enabled in [false, true] {
            let ref = AppAgentModelRef(
                modelId: " configured ", apiProtocol: .openaiResponses,
                supportsExplicitPromptCaching: enabled
            )
            let duplicate = AppAgentModelRef(
                modelId: "configured", apiProtocol: .openaiResponses,
                supportsExplicitPromptCaching: !enabled
            )
            let settings = AppAgentEndpointSettings(
                baseURL: " https://prompt-caching-config.invalid/v1 ",
                apiKey: "synthetic-cache-test-key", enabledModels: [ref, duplicate]
            )
            var credentials: [String: String] = [:]
            let storage = EndpointStorage(defaults: defaults, read: { account in
                credentials[account]
            }, write: { value, account in
                credentials[account] = value
                return true
            })
            XCTAssertTrue(storage.save(settings))
            let data = try XCTUnwrap(defaults.data(forKey: AppAgentSettingsStore.storageKey))
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(settings.apiKey))
            let decoded = try XCTUnwrap(storage.load().first)
            XCTAssertEqual(decoded.apiKey, settings.apiKey)
            XCTAssertEqual(decoded.enabledModels.count, 1)
            XCTAssertEqual(decoded.enabledModels.first?.modelId, "configured")
            XCTAssertEqual(decoded.enabledModels.first?.supportsExplicitPromptCaching, enabled)
            XCTAssertEqual(decoded.enabledModels, settings.normalized.enabledModels)
            let spec = ModelSpec(id: "configured", supportsExplicitPromptCaching: enabled)
            let decodedSpec = try JSONDecoder().decode(ModelSpec.self, from: JSONEncoder().encode(spec))
            XCTAssertEqual(decodedSpec.supportsExplicitPromptCaching, enabled)
        }
        XCTAssertNotEqual(
            AppAgentModelRef(modelId: "same", apiProtocol: .openaiResponses),
            AppAgentModelRef(modelId: "same", apiProtocol: .openaiResponses, supportsExplicitPromptCaching: true)
        )
    }

    func testSettingsPerModelCapabilityReachesResponsesRequestBody() async throws {
        let settings = AppAgentEndpointSettings(
            baseURL: " https://prompt-caching-config.invalid/v1 ",
            apiKey: "synthetic-cache-test-key",
            enabledModels: [
                AppAgentModelRef(modelId: " declared ", apiProtocol: .openaiResponses, supportsExplicitPromptCaching: true),
                AppAgentModelRef(modelId: "declared", apiProtocol: .openaiCompletions),
                AppAgentModelRef(modelId: "compatible", apiProtocol: .openaiResponses, supportsExplicitPromptCaching: false),
                AppAgentModelRef(modelId: "declared", apiProtocol: .openaiResponses),
                AppAgentModelRef(modelId: "undeclared", apiProtocol: .openaiResponses)
            ],
            contextWindow: 20_000, maxTokens: 777
        )
        let decoded = try JSONDecoder().decode(AppAgentEndpointSettings.self, from: JSONEncoder().encode(settings))
        let entries = decoded.makeProviders()
        XCTAssertEqual(entries.map(\.name), [
            "appagent-openai-responses", "appagent-openai-completions"
        ])
        XCTAssertEqual(decoded.modelPolicy?.primary, "appagent-openai-responses/declared")
        XCTAssertEqual(decoded.modelPolicy?.fallbacks, [
            "appagent-openai-completions/declared",
            "appagent-openai-responses/compatible",
            "appagent-openai-responses/undeclared"
        ])
        let responses = try XCTUnwrap(entries.first?.provider)
        XCTAssertEqual(responses.models.map(\.id), ["declared", "compatible", "undeclared"])
        XCTAssertEqual(responses.models.map(\.supportsExplicitPromptCaching), [true, false, false])
        for spec in responses.models {
            XCTAssertEqual(spec.contextWindow, 20_000)
            XCTAssertEqual(spec.maxTokens, 777)
            let body = try await requestBody(provider: responses, modelId: spec.id)
            try assertResponsesBody(body, modelId: spec.id, enabled: spec.supportsExplicitPromptCaching)
            XCTAssertEqual(body["max_output_tokens"] as? Int, 777)
        }
        let chat = try XCTUnwrap(entries.last?.provider)
        XCTAssertEqual(chat.modelSpec(for: "declared")?.supportsExplicitPromptCaching, false)
        let chatBody = try await requestBody(provider: chat, modelId: "declared")
        XCTAssertNil(chatBody["prompt_cache_options"])
        XCTAssertFalse(containsBreakpoint(chatBody))
    }

    func testBothFactoryEntrypointsPropagateExplicitOptInAndDefaultFalse() async throws {
        let baseURL = "https://prompt-caching-config.invalid/v1"
        let modelId = "same-model-no-name-inference"
        for enabled in [true, false] {
            let provider = EndpointProviderFactory.makeProvider(
                baseURL: baseURL, apiKey: "synthetic-cache-test-key",
                apiProtocol: .openaiResponses, model: modelId,
                supportsExplicitPromptCaching: enabled
            )
            let (policyProvider, policy) = EndpointProviderFactory.makeProviderAndPolicy(
                baseURL: baseURL, apiKey: "synthetic-cache-test-key",
                apiProtocol: .openaiResponses, model: modelId,
                supportsExplicitPromptCaching: enabled
            )
            XCTAssertEqual(policy.primary, "\(policyProvider.name)/\(modelId)")
            for assembled in [provider, policyProvider] {
                XCTAssertEqual(assembled.modelSpec(for: modelId)?.supportsExplicitPromptCaching, enabled)
                let body = try await requestBody(provider: assembled, modelId: modelId)
                try assertResponsesBody(body, modelId: modelId, enabled: enabled)
            }
        }
        let defaultProvider = EndpointProviderFactory.makeProvider(
            baseURL: baseURL, apiKey: "synthetic-cache-test-key",
            apiProtocol: .openaiResponses, model: modelId
        )
        let (defaultPolicyProvider, _) = EndpointProviderFactory.makeProviderAndPolicy(
            baseURL: baseURL, apiKey: "synthetic-cache-test-key",
            apiProtocol: .openaiResponses, model: modelId
        )
        for assembled in [defaultProvider, defaultPolicyProvider] {
            XCTAssertEqual(assembled.modelSpec(for: modelId)?.supportsExplicitPromptCaching, false)
            let body = try await requestBody(provider: assembled, modelId: modelId)
            try assertResponsesBody(body, modelId: modelId, enabled: false)
        }
    }

    func testChatCompletionsOutputLimitMatchesModelFamily() async throws {
        let cases = [
            ("gpt-5.6-sol", "max_completion_tokens"),
            ("openai/gpt-5-mini", "max_completion_tokens"),
            ("GLM-5.4", "max_tokens")
        ]
        for (model, expectedKey) in cases {
            let settings = AppAgentEndpointSettings(
                baseURL: "https://prompt-caching-config.invalid/v1",
                apiKey: "synthetic-test-key",
                enabledModels: [.init(modelId: model, apiProtocol: .openaiCompletions)],
                maxTokens: 777
            )
            let provider = try XCTUnwrap(settings.makeProviders().first?.provider)
            let body = try await requestBody(provider: provider, modelId: model)
            XCTAssertEqual(body[expectedKey] as? Int, 777, model)
            XCTAssertEqual(body.keys.filter { key in
                ["max_tokens", "max_completion_tokens"].contains(key)
            }.count, 1, model)
        }
    }

    func testCapabilityDoesNotChangeOtherProtocols() async throws {
        for apiProtocol: APIProtocol in [.anthropicMessages, .openaiCompletions] {
            let provider = EndpointProviderFactory.makeProvider(
                baseURL: "https://prompt-caching-config.invalid/v1",
                apiKey: "synthetic-cache-test-key", apiProtocol: apiProtocol,
                model: "declared", supportsExplicitPromptCaching: true
            )
            let body = try await requestBody(provider: provider, modelId: "declared")
            XCTAssertNil(body["prompt_cache_options"])
            XCTAssertFalse(containsBreakpoint(body))
            if apiProtocol == .anthropicMessages {
                let system = try XCTUnwrap(body["system"] as? [[String: Any]])
                XCTAssertEqual(system.compactMap { block in
                    block["text"] as? String
                }, ["fixed", "changing"])
                XCTAssertNotNil(system.first?["cache_control"])
                XCTAssertNil(system.last?["cache_control"])
            } else {
                let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
                XCTAssertEqual(messages.first?["role"] as? String, "system")
                XCTAssertEqual(messages.first?["content"] as? String, "fixed\n\nchanging")
            }
        }
    }

    func testAnthropicMessagesApplyBreakpointsOnlyWithExplicitOptIn() async throws {
        let baseURL = "https://prompt-caching-config.invalid/v1"
        for enabled in [true, false] {
            let provider = EndpointProviderFactory.makeProvider(
                baseURL: baseURL, apiKey: "synthetic-cache-test-key",
                apiProtocol: .anthropicMessages, model: "declared",
                supportsExplicitPromptCaching: enabled
            )
            let body = try await requestBody(provider: provider, modelId: "declared")
            // 调用方显式放的 system 标记两种情况下都在；最后一条消息的自动断点只随开关走。
            let system = try XCTUnwrap(body["system"] as? [[String: Any]])
            XCTAssertNotNil(system.first?["cache_control"])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            if enabled {
                let blocks = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
                XCTAssertNotNil(blocks.last?["cache_control"])
            } else {
                XCTAssertEqual(messages.last?["content"] as? String, "current")
            }
        }
    }

    private func requestBody(provider: any ModelProvider, modelId: String) async throws -> [String: Any] {
        let assembled = try XCTUnwrap(provider as? AnthropicProvider)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PromptCachingRequestEchoProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer {
            transport.invalidateAndCancel()
        }

        // Preserve standard assembly verbatim; only replace transport via the existing internal initializer.
        // Do not reconstruct ModelSpec here, so a missing capability in Settings/Factory remains observable.
        let requestProvider = AnthropicProvider(
            baseURL: assembled.baseURL, apiKey: assembled.apiKey,
            apiProtocol: assembled.apiProtocol, customHeaders: assembled.customHeaders,
            models: assembled.models, requestTimeout: 2,
            defaultRequestMaxTokens: assembled.defaultRequestMaxTokens, session: transport
        )
        let parts: [ContentOrCacheControl<SystemPrompt>] = [
            .content(.init("fixed", kind: .sharedRules)), .cacheControl, .content(.init("changing"))
        ]
        let activity = StreamIdleGuard.Activity()
        do {
            let stream = StreamIdleGuard.Activity.$current.withValue(activity) {
                requestProvider.streamCompletion(
                    messages: [.user("current")], system: parts, tools: [], modelId: modelId
                )
            }
            for try await _ in stream {
            }
            XCTFail("Expected the offline request-body echo")
            return [:]
        } catch ModelError.httpError(let status, let body, _) {
            XCTAssertEqual(status, 400)
            let capability = provider.modelSpec(for: modelId)?.supportsExplicitPromptCaching == true
            print("CACHE_REQUEST_BODY protocol=\(provider.apiProtocol.rawValue) model=\(modelId) supportsExplicitPromptCaching=\(capability) body=\(body)")
            let metrics = activity.state.wrappedValue.metrics
            XCTAssertEqual(metrics.requestBytes, body.utf8.count)
            XCTAssertNotNil(metrics.headersReceived)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            XCTAssertEqual(Data(body.utf8), try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            return object
        }
    }

    private func assertResponsesBody(_ body: [String: Any], modelId: String, enabled: Bool) throws {
        XCTAssertEqual(body["model"] as? String, modelId)
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        let user = try XCTUnwrap(input.last)
        XCTAssertEqual(user["role"] as? String, "user")
        let userContent = try XCTUnwrap(user["content"] as? [[String: Any]])
        XCTAssertEqual(userContent.first?["text"] as? String, "current")
        if enabled {
            XCTAssertEqual((body["prompt_cache_options"] as? [String: String])?["mode"], "explicit")
            XCTAssertNil(body["instructions"])
            XCTAssertEqual(input.count, 2)
            XCTAssertEqual(input.first?["role"] as? String, "developer")
            let blocks = try XCTUnwrap(input.first?["content"] as? [[String: Any]])
            XCTAssertEqual(blocks.compactMap { block in
                block["text"] as? String
            }, ["fixed", "changing"])
            XCTAssertEqual((blocks.first?["prompt_cache_breakpoint"] as? [String: String])?["mode"], "explicit")
            XCTAssertNil(blocks.last?["prompt_cache_breakpoint"])
            XCTAssertFalse(containsBreakpoint(user))
        } else {
            XCTAssertNil(body["prompt_cache_options"])
            XCTAssertFalse(containsBreakpoint(body))
            XCTAssertEqual(body["instructions"] as? String, "changing")
            XCTAssertEqual(input.count, 2)
            XCTAssertEqual(input.first?["role"] as? String, "developer")
            XCTAssertEqual(input.first?["content"] as? String, "fixed")
        }
    }

    private func containsBreakpoint(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            return object["prompt_cache_breakpoint"] != nil || object.values.contains { child in
                containsBreakpoint(child)
            }
        }
        if let array = value as? [Any] {
            return array.contains { child in
                containsBreakpoint(child)
            }
        }
        return false
    }
}

/// Session-scoped, stateless echo transport. Intercept every request, rejecting unexpected URLs locally.
private final class PromptCachingRequestEchoProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard request.url?.host == "prompt-caching-config.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer {
                stream.close()
            }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count < 0 {
                    client?.urlProtocol(self, didFailWithError: stream.streamError ?? URLError(.cannotDecodeRawData))
                    return
                }
                if count == 0 {
                    break
                }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        guard !data.isEmpty, let url = request.url,
              let response = HTTPURLResponse(
                url: url, statusCode: 400, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeRawData))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
    }
}
