import Foundation

/// Shared runtime inputs for one agent instance, independent of fixed profiles.
/// Does not own conversation history, workspace data, or permissions.
/// All mutable storage is protected by Locked; no provider calls occur under its lock.
public final class AIAgentContext: @unchecked Sendable {
    @Locked
    public var promptBuilders: [PromptBuilder]

    @Locked
    public var messageContextProviders: [any MessageContextProvider]

    @Locked
    private var providerBinding: HostStateProviderBinding?

    /// Every assignment establishes a new source, even when assigning the same provider.
    /// The source token and provider are published together in one critical section.
    public var hostStateProvider: (any HostStateProvider)? {
        get {
            providerBinding?.provider
        }
        set {
            $providerBinding.mutate { binding in
                if let provider = newValue {
                    binding = HostStateProviderBinding(id: UUID(), provider: provider)
                } else {
                    binding = nil
                }
            }
        }
    }

    var hostStateProviderBinding: HostStateProviderBinding? {
        providerBinding
    }

    public init(
        promptBuilders: [PromptBuilder] = [],
        messageContextProviders: [any MessageContextProvider] = [],
        hostStateProvider: (any HostStateProvider)? = nil
    ) {
        self._promptBuilders = Locked(wrappedValue: promptBuilders)
        self._messageContextProviders = Locked(wrappedValue: messageContextProviders)
        self._providerBinding = Locked(wrappedValue: hostStateProvider.map { provider in
            HostStateProviderBinding(id: UUID(), provider: provider)
        })
    }
}
