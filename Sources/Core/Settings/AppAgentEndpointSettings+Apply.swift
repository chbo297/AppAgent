//
//  AppAgentEndpointSettings+Apply.swift
//  AppAgent
//
//  把一份接口设置落到运行时：按协议把启用模型拆成多个 Provider 注册进 ModelProviderCentral，
//  并按用户排序设置 ModelPolicy（primary + 有序 fallbacks）。
//

import Foundation

public extension AppAgentEndpointSettings {
    /// 按「协议 → 该协议下的启用模型」构造 Provider 列表。
    /// 同一接口若混用多种协议，会生成多个 Provider 实例（共享 baseURL/apiKey）。
    func makeProviders() -> [(name: String, provider: any ModelProvider)] {
        guard isUsable else {
            return []
        }
        return normalized.providersForEnabledModels()
    }

    fileprivate func providersForEnabledModels() -> [(name: String, provider: any ModelProvider)] {
        // 保序分组：protocol -> [模型引用及其能力声明]
        var order: [APIProtocol] = []
        var grouped: [APIProtocol: [AppAgentModelRef]] = [:]
        for ref in enabledModels {
            if grouped[ref.apiProtocol] == nil {
                grouped[ref.apiProtocol] = []
                order.append(ref.apiProtocol)
            }
            grouped[ref.apiProtocol]?.append(ref)
        }

        return order.compactMap { proto in
            guard let refs = grouped[proto], !refs.isEmpty else {
                return nil
            }
            let specs = refs.map { ref in
                ModelSpec(
                    id: ref.modelId,
                    reasoning: false,
                    inputModalities: ref.inputModalities,
                    contextWindow: contextWindow,
                    maxTokens: maxTokens,
                    supportsExplicitPromptCaching: ref.supportsExplicitPromptCaching
                )
            }
            let provider = AnthropicProvider(
                baseURL: baseURL,
                apiKey: apiKey,
                apiProtocol: proto,
                customHeaders: customHeaders,
                models: specs,
                defaultRequestMaxTokens: maxTokens
            )
            return (name: providerName(for: proto), provider: provider)
        }
    }

    /// 由启用模型顺序构造 ModelPolicy（`[0]` primary，其余 fallbacks）。
    var modelPolicy: ModelPolicy? {
        guard isUsable else {
            return nil
        }
        return normalized.policyForEnabledModels
    }

    fileprivate var policyForEnabledModels: ModelPolicy? {
        let refs = referencesForEnabledModels
        guard let primary = refs.first else {
            return nil
        }
        return ModelPolicy(primary: primary, fallbacks: Array(refs.dropFirst()))
    }
}

public extension AIAgent {
    /// 应用一份接口设置：刷新本接口的 Provider 注册项，并把 `modelPolicy` 指向启用模型。
    /// 空配置或无效配置取消所有会话的运行并清除模型选择，保留聊天历史和宿主注册项。
    func applyEndpointSettings(_ settings: AppAgentEndpointSettings) async {
        await ensureReady()
        await providerCentral.applyEndpointSettings(settings, to: self)
    }
}

extension AIAgent {
    func applyInitialEndpointSettings(_ settings: AppAgentEndpointSettings, whileCurrent current: Locked<Bool>) async {
        await providerCentral.applyInitialEndpointSettings(settings, to: self, whileCurrent: current)
    }
}

// A nil policy normally permits host defaults. Keep explicit endpoint ownership,
// without retaining agents or credentials, and revoke leases captured by running loops.
private struct EndpointRuntimeState: Sendable {
    let agent: WeakLocked<AIAgent>
    let revoked: Locked<Bool>
}

private let endpointRuntimeStates = Locked<[ObjectIdentifier: EndpointRuntimeState]>(wrappedValue: [:])

extension AIAgent {
    var isEndpointConfigurationCleared: Bool {
        endpointRuntimeStates.mutate {
            guard let state = $0[ObjectIdentifier(self)], state.agent.wrappedValue === self else {
                return false
            }
            return state.revoked.wrappedValue
        }
    }

    func endpointProviderForRun(_ provider: any ModelProvider) -> any ModelProvider {
        endpointRuntimeStates.mutate {
            guard let state = $0[ObjectIdentifier(self)], state.agent.wrappedValue === self else {
                return provider
            }
            return EndpointRunProvider(base: provider, revoked: state.revoked)
        }
    }

    fileprivate func setEndpointConfigurationCleared(_ cleared: Bool) {
        endpointRuntimeStates.mutate { states in
            states = states.filter {
                $0.value.agent.wrappedValue != nil
            }
            let id = ObjectIdentifier(self)
            if let state = states[id], state.agent.wrappedValue === self {
                if cleared {
                    state.revoked.wrappedValue = true
                    return
                }
                if !state.revoked.wrappedValue {
                    return
                }
            }
            states[id] = EndpointRuntimeState(
                agent: WeakLocked(wrappedValue: self),
                revoked: Locked(wrappedValue: cleared)
            )
        }
    }
}

/// A loop may suspend after capturing its provider. Clearing revokes that captured lease,
/// including after a subsequent valid save. Ordinary valid updates keep running leases alive.
private struct EndpointRunProvider: ModelProvider, NativeWebSearching {
    func webCompletion(prompt: String, limit: Int, modelId: String, automatic: Bool) async throws -> NativeSearchResult? {
        guard !Task.isCancelled, !revoked.wrappedValue else {
            throw AIAgentError.cancelled
        }
        guard let provider = base as? NativeWebSearching else {
            return nil
        }
        return try await provider.webCompletion(prompt: prompt, limit: limit, modelId: modelId, automatic: automatic)
    }

    let base: any ModelProvider
    let revoked: Locked<Bool>

    var name: String {
        base.name
    }
    var baseURL: String {
        base.baseURL
    }
    var apiKey: String {
        base.apiKey
    }
    var apiProtocol: APIProtocol {
        base.apiProtocol
    }
    var customHeaders: [String: String] {
        base.customHeaders
    }
    var models: [ModelSpec] {
        base.models
    }
    var requestTimeout: TimeInterval {
        base.requestTimeout
    }

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        guard !Task.isCancelled, !revoked.wrappedValue else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: AIAgentError.cancelled)
            }
        }
        return base.streamCompletion(messages: messages, system: system, tools: tools, modelId: modelId)
    }
}

extension ModelProviderCentral {
    fileprivate func applyInitialEndpointSettings(
        _ settings: AppAgentEndpointSettings, to agent: AIAgent, whileCurrent current: Locked<Bool>
    ) {
        // Invalidation and the complete synchronous provider commit share one boundary.
        current.mutate { isCurrent in
            guard isCurrent else {
                return
            }
            applyEndpointSettings(settings, to: agent)
        }
    }

    // Registration, resolution and publication share one actor turn with no suspension.
    // An earlier valid apply cannot resume after a clear and republish its provider.
    func applyEndpointSettings(_ settings: AppAgentEndpointSettings, to agent: AIAgent) {
        let settings = settings.normalized
        let usable = settings.isUsable
        let providers = usable ? settings.providersForEnabledModels() : []
        let policy = usable ? settings.policyForEnabledModels : nil
        replaceEndpointProviders(providers, for: settings)
        agent.setEndpointConfigurationCleared(!usable)
        agent.modelPolicy = policy
        guard let policy else {
            for session in agent.sessionManager.allSessions {
                session.resetModelSelection()
                session.cancel()
            }
            Logger.info("AIAgent", "applyEndpointSettings: model configuration cleared")
            return
        }
        if let resolved = resolve(modelReference: policy.primary) {
            _ = agent.applyProviderUpdate(resolved, modelPolicy: policy)
        }
        Logger.info(
            "AIAgent",
            "applyEndpointSettings: providers=\(providers.count), primary=\(policy.primary)"
        )
    }
}

public extension ModelProviderCentral {
    /// 替换 Settings 管理的 Provider；无效配置移除旧项，保留宿主自行注册的 Provider。
    func register(settings: AppAgentEndpointSettings) async {
        replaceEndpointProviders(settings.makeProviders(), for: settings)
    }
}

private extension ModelProviderCentral {
    func replaceEndpointProviders(
        _ entries: [(name: String, provider: any ModelProvider)], for settings: AppAgentEndpointSettings
    ) {
        let desiredNames = Set(entries.map(\.name))
        let managedNames = Set(APIProtocol.allCases.map {
            settings.providerName(for: $0)
        })
        for name in registeredNames where managedNames.contains(name) && !desiredNames.contains(name) {
            unregister(name: name)
        }
        for entry in entries {
            register(name: entry.name, provider: entry.provider)
        }
    }
}
