import Foundation

/// Runtime inputs and host-reporting baseline owned by a single conversation.
/// Default rules and factual sources are shared; session additions and reporter baselines are independent.
/// Mutable input arrays use Locked; the default context and actor reporter are immutable references.
public final class AISessionContext: @unchecked Sendable {
    @Locked
    public var promptParts: [ContentOrCacheControl<SystemPrompt>]

    @Locked
    public var messageContextProviders: [any MessageContextProvider]

    /// Shared agent inputs retained by reference, never copied into session configuration.
    public let defaultContext: AIAgentContext?

    public let hostStateReporter: HostStateReporter

    public init(
        promptParts: [ContentOrCacheControl<SystemPrompt>] = [],
        messageContextProviders: [any MessageContextProvider] = [],
        defaultContext: AIAgentContext? = nil
    ) {
        self._promptParts = Locked(wrappedValue: promptParts)
        self._messageContextProviders = Locked(wrappedValue: messageContextProviders)
        self.defaultContext = defaultContext
        self.hostStateReporter = HostStateReporter(defaultProvider: {
            defaultContext?.hostStateProviderBinding
        })
    }

    @discardableResult
    public func installHostStateProvider(_ provider: any HostStateProvider) async throws -> Bool {
        try await hostStateReporter.installProvider(provider)
    }

    public func removeHostStateProvider() async {
        await hostStateReporter.removeProvider()
    }
}
