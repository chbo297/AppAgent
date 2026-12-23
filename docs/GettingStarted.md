# Getting Started

**接入当前 App** 请先读[接入指南](Integration.md)。默认使用内置能力。仅在用户要求业务扩展时继续[深度接入](DeepIntegration.md)。

On iOS and Mac Catalyst you can go straight from installation to the [built-in UI](UICustomization.md). It prepares the session and lets users configure a model in Settings. The provider and message examples below cover hosts that manage their own model connection or conversation UI.

This guide uses the `AppAgent` product. Add `AppAgentLifeTools` separately if you need calendar and reminder tools.

## Prerequisites

- Xcode 16 or later
- Swift 6.0 or later
- iOS 15+, native macOS 12+, or Mac Catalyst 15+
- An LLM API key if you use the built-in `AnthropicProvider`

## Installation

### Swift Package Manager

Add the package and depend on the `AppAgent` product:

```swift
dependencies: [
    .package(url: "https://github.com/chbo297/AppAgent.git", from: "0.2.3")
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "AppAgent", package: "AppAgent")
        ]
    )
]
```

Then import:

```swift
import AppAgent
```

## Register a Provider

`ModelProviderCentral` stores providers by name. Model references use the `"providerName/modelId"` format.

```swift
import AppAgent

let providerCentral = ModelProviderCentral()

await providerCentral.register(
    name: "anthropic",
    provider: AnthropicProvider(
        baseURL: "https://api.anthropic.com",
        apiKey: apiKey, // supplied by the host's credential store
        models: [
            ModelSpec(
                id: "claude-sonnet-4-6",
                contextWindow: 200_000,
                maxTokens: 64_000
            )
        ]
    )
)
```

Never hard-code production API keys in source. Load them from Keychain, your server, or a local config file excluded from Git.

## Configure the Default Agent and Create a Session

`AIAgent.default` is the host-facing Agent in the app process, with the stable name `main`. It owns provider selection, tool registration, memory, skills, and session lifecycle.
The SDK keeps `AIAgentCentral` internally for the future multi-Agent lifecycle. Host modules use `AIAgent.default`.

```swift
let agent = AIAgent.default
try agent.configure(
    profile: AIAgentProfile(
        identity: "You are a helpful assistant.",
        additionalPromptBuilders: [
            PromptBuilder("Be concise and honest when uncertain.")
        ]
    ),
    providerCentral: providerCentral,
    modelPolicy: ModelPolicy(primary: "anthropic/claude-sonnet-4-6"),
    sessionStorage: InMemorySessionStorage()
)

let session = await agent.createSession(title: "First chat")
```

For reusable startup rather than an intentional new conversation, use `try await agent.prepareInitialSession()` in Core.
It restores and selects the last selected/activated valid top-level session, then the most recent valid one, otherwise prepares the first.
Ordinary `createSession` does not change that selection. Reading `.default` alone does not prevent later configuration.
Call `configure` once before accessing agent resources such as `agent.toolCentral`, creating sessions or starting the UI. If the SDK defaults are sufficient, omit `configure`.

For built-in UIKit UI, `try await AgentUI.start(in:displayState:)` prepares a session and returns hidden.
Retain it and call `ui.show()` explicitly. See [UI Customization](UICustomization.md) for binding and direct customization APIs.

## Send a Message

```swift
let events = session.sendMessage("Explain Swift actors in one paragraph.")

for await event in events {
    switch event {
    case .started(let turn):
        print("Turn \(turn) started")

    case .streamingContent(let delta):
        print(delta, terminator: "")

    case .reasoningContent:
        // 模型的思考过程，按需展示。
        break

    case .notice(let text):
        print("\nNotice: \(text)")

    case .toolCallStarted(let call):
        print("\nTool call: \(call.name)")

    case .toolCallCompleted(let toolCallId, _):
        print("\nTool completed: \(toolCallId)")

    case .toolCallFailed(_, let name, let error):
        print("\nTool failed: \(name): \(error.localizedDescription)")

    case .usage(let inputTokens, let outputTokens):
        print("\nUsage: \(inputTokens) in, \(outputTokens) out")

    case .completed(let result):
        print("\nFinal text: \(result.text)")

    case .error(let error):
        print("\nError: \(error.localizedDescription)")
    }
}
```

The same state is also reflected on `session.uiState`, including `isStreaming`, `streamingText`, and `lastError`.

### Attach an explicit result selection

Use a result reference when a host list offers **Continue with this item** or **Reply to this list**. The host captures the item key at selection time or resolves the ordinal against the explicitly selected list version.

```swift
let reference = AIAgentResultReference(
    sessionID: session.id,
    listID: "saved-places",
    version: displayedVersion,
    itemKey: selectedItemKey,
    expiresAt: versionExpiration,
    ordinal: 2
)
let events = session.sendMessage("Show details for the second result", resultReference: reference)
```

| Owner | Responsibility |
| --- | --- |
| AppAgent | Validate session, expiration and reference format at admission. Store the reference with the original message, send its compact form during this turn, and expose it to the executing tool while the turn and reference remain active. |
| Host and SDK contract | Use an opaque, non-secret item key that will never be reused for a different object. Supply a list identifier, a version, an expiration and, when relevant, a 1-based ordinal. Use an identifier of at most 128 UTF-8 bytes for the list and item key. |
| Host | Render and retain list versions as needed. Decide what the user referred to and how to handle ambiguity, filters and expiration. Recheck current object identity, visibility as applicable and permissions at the point of execution. |

If the referenced version is unclear or unavailable, ask the user to choose again. A tool acting on the selection should obtain the key from `session.activeResultReference` inside `execute`. Treat the value as a target and apply the host's normal authorization and confirmation process. The iOS Demo's **Browse** tab exercises the flow with an isolated local provider and a harmless mark operation. Choose a version, swap the two parks, then tap **标记第二个**.

## Cancellation

The session owns the run. Cancel the consumer to stop observing, or call the session to stop execution:

```swift
let task = Task {
    for await event in session.sendMessage("Tell me a long story.") {
        // Update UI.
    }
}

task.cancel()       // Detach the observer.
session.cancel()    // Stop the session’s current run.
```

## Local reminder notifications on iOS and Mac Catalyst

Keep one `AppReminderNotificationHandler(store: .shared)` on the main actor for the app and its scenes. The host keeps its notification delegate and owns presentation.

1. Configure `AppReminderStore.shared.notificationSummary` to describe host-specific fields. Call `refresh()` when the app becomes active to reconcile the local schedule.
2. Forward foreground local deliveries to `receive(_:opened:showReminder:)` with `opened` set to `false`. Return true from the closure only when the host is showing this reminder. Suppress the system banner only if the handler returns true.
3. Forward default taps from both the notification delegate and scene connection options with `opened` set to `true`. Leave unrelated identifiers to the existing delegate. When the UI is ready, call `deliverPendingOpen` after a tap and on activation. Handle a missing plan as a changed or cancelled reminder.
4. Choose the destination screen and any automatic display rules in the host integration. Track one-time display by `plan.id` after the screen opens. The notification revision changes on edit and serves a separate purpose, invalidating older notifications.

## Running the iOS and Mac Demo

The shared UIKit demo is an Xcode project at `Examples/iOS/AppAgentDemo.xcodeproj`.

```bash
cp Examples/iOS/Resources/config.json.example Examples/iOS/Resources/config.json
```

Fill in `Examples/iOS/Resources/config.json`, open the Xcode project, then choose an iOS Simulator/device or **My Mac (Mac Catalyst)** and run.

AppAgent Core also compiles for native macOS 12+. The complete overlay UI uses UIKit, so desktop apps that need the built-in AppAgent interface should use Mac Catalyst rather than an AppKit target.

## Next Steps

- [Architecture](Architecture.md)
- [Providers](Providers.md)
- [Tools](Tools.md)
- [UI Customization](UICustomization.md)
