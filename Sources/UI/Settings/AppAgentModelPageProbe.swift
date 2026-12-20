#if canImport(UIKit)
import Foundation

/// 目录请求和草稿实测随页面取消。跨页面测速由 Agent 的 AppAgentModelProbeManager 管理。
struct AppAgentModelPageProbe: Sendable {
    var discover: @Sendable (AppAgentEndpointSettings, [APIProtocol]) async throws -> [AppAgentModelCandidate] = { settings, protocols in
        try await AppAgentModelDiscovery.discoverCandidates(
            baseURL: settings.baseURL, apiKey: settings.apiKey, candidateProtocols: protocols, customHeaders: settings.customHeaders
        )
    }

    var probe: @Sendable (
        [AppAgentModelCandidate], AppAgentEndpointSettings,
        @escaping @Sendable (AppAgentModelAvailability) -> Void
    ) async -> Void = { candidates, settings, onResult in
        _ = await AppAgentModelDiscovery.probeAvailability(
            candidates: candidates, baseURL: settings.baseURL, apiKey: settings.apiKey,
            customHeaders: settings.customHeaders, contextWindow: settings.contextWindow,
            maxTokens: settings.maxTokens, onResult: onResult
        )
    }

    func catalog(for settings: AppAgentEndpointSettings, protocols: [APIProtocol],
                 bypassCache: Bool) async throws -> [AppAgentModelCandidate] {
        var request = settings
        if bypassCache {
            request.customHeaders["Cache-Control"] = "no-cache"
        }
        return try await discover(request, protocols)
    }

    func results(for candidates: [AppAgentModelCandidate], settings: AppAgentEndpointSettings)
        -> AsyncStream<AppAgentModelAvailability> {
        AsyncStream { continuation in
            let work = Task.detached {
                await probe(candidates, settings) { result in
                    continuation.yield(result)
                }
                continuation.finish()
            }
            // 消费任务退出时立即关闭回调通道，迟到结果不能进入下一次编辑。
            continuation.onTermination = { _ in
                work.cancel()
            }
        }
    }
}
#endif
