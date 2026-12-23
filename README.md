# AppAgent

[![Swift 6](https://img.shields.io/badge/Swift-6.0-orange.svg)](https://swift.org)
[![Platforms](https://img.shields.io/badge/Platforms-iOS%2015%20%7C%20macOS%2012%20%7C%20Mac%20Catalyst%2015-blue.svg)](https://developer.apple.com)
[![SPM Compatible](https://img.shields.io/badge/SPM-Compatible-brightgreen.svg)](https://swift.org/package-manager/)
[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)

AppAgent is an iOS/macOS AI agent SDK for embedding conversational agents into an app. It includes a provider abstraction, Anthropic streaming provider, tool loop, memory, skills, session persistence, built-in tools, and an optional UIKit overlay UI. The Core implementation has no third-party dependencies; the UIKit ChatPanel uses `BODragScroll` for panel and nested-list interaction.

## 用 AI 接入 AppAgent

在 AI 编程工具中打开**你的 App 工程**，复制第一段即可。工具需要能读取本仓库并修改你的工程。使用其他仓库时，替换括号里的地址。

**基础接入** · 使用内置界面和工具

```text
请阅读 AppAgent（https://github.com/chbo297/AppAgent）中的接入指南，以最小改动将其接入当前 App，使用内置能力即可，并验证接入效果。
```

**深度接入（可选）** · 追加下面这段，也可以改成你关心的功能，例如「只接入收藏搜索和详情查看」。

```text
在此基础上，请深入分析当前 App 的源码，挖掘可复用的原子化业务能力，将其封装为 AppAgent 可调用的工具，并结合 App 的业务特点进行深度定制。
```

**给 AI 编程工具**　先读取本仓库的[接入指南](docs/Integration.md)（`docs/Integration.md`）。只收到第一段时，完成基础验收即结束。用户要求业务扩展时，再按[深度接入指南](docs/DeepIntegration.md)分析和实现。以下章节供手动查阅。

## Package Shape

Use the `AppAgent` product for the core SDK and UIKit overlay.

```swift
.product(name: "AppAgent", package: "AppAgent")
```

Import the SDK in your Swift files.

```swift
import AppAgent
```

The `AppAgent` target includes both `Sources/Core` and `Sources/UI`. For calendar and reminder tools, also add the optional `AppAgentLifeTools` product and import `AppAgentLifeTools`.

## Requirements

| Integration | Minimum OS | Notes |
|---|---:|---|
| Swift Package Manager | iOS 15, macOS 12, Mac Catalyst 15 | `AppAgent` with optional `AppAgentLifeTools` |
| UIKit overlay UI | iOS 15, Mac Catalyst 15 | Shared UIKit implementation on mobile and desktop |

- Swift tools version: 6.0 (Swift 6 language mode)
- Core has no third-party package dependencies
- The iOS/Catalyst ChatPanel depends on `BODragScroll` 2.2.2 or later; `BOUIKit` 0.3.1 or later
  provides the hit-testing helpers on both platforms

## Installation

### Swift Package Manager

Add the package to your app and select the `AppAgent` product.

```swift
dependencies: [
    .package(url: "https://github.com/chbo297/AppAgent.git", from: "0.2.2")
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

In Xcode, use **File > Add Package Dependencies...** and select the `AppAgent` product.

### Local BODragScroll Development

The Demo project directly references the sibling checkout at `../BODragScroll`. The committed root manifest still keeps the released requirement; to make `swift build` and `swift test` use that editable checkout too, run:

```bash
Scripts/Dependencies/use-local-bodragscroll.sh
```

The default source path is `../BODragScroll`; set `BODRAGSCROLL_PATH` to use another checkout. Restore the released dependency with:

```bash
Scripts/Dependencies/use-released-bodragscroll.sh
```

## Quick Start

For the shortest iOS or Mac Catalyst setup, follow the [integration guide](docs/Integration.md). The built-in UI can configure a model in Settings. The example below is for hosts that supply their own provider and run a Core conversation. Supply `apiKey` from the host's credential store.

```swift
import AppAgent

let providerCentral = ModelProviderCentral()
await providerCentral.register(
    name: "anthropic",
    provider: AnthropicProvider(
        baseURL: "https://api.anthropic.com",
        apiKey: apiKey,
        models: [
            ModelSpec(id: "claude-sonnet-4-6")
        ]
    )
)

let agent = AIAgent.default
try agent.configure(
    profile: AIAgentProfile(identity: "You are a helpful assistant."),
    providerCentral: providerCentral,
    modelPolicy: ModelPolicy(primary: "anthropic/claude-sonnet-4-6")
)

let session = await agent.createSession(title: "Chat")
let stream = session.sendMessage("What is the capital of France?")

for await event in stream {
    switch event {
    case .streamingContent(let delta):
        print(delta, terminator: "")
    case .toolCallStarted(let call):
        print("\nCalling tool: \(call.name)")
    case .completed(let result):
        print("\nDone: \(result.text)")
    case .error(let error):
        print("Error: \(error.localizedDescription)")
    default:
        break
    }
}
```

Native macOS apps can use the complete Core API. The overlay UI is UIKit-based and is available on Mac through Mac Catalyst; AppAgent does not currently ship a separate AppKit overlay.

## UIKit Overlay

On iOS and Mac Catalyst, AppAgent can run as a passthrough overlay window above the host app:

```swift
import UIKit
import AppAgent

let ui = try await AgentUI.start(
    in: windowScene,
    displayState: .expanded
)

// start returns hidden; retain ui and reveal it explicitly.
ui.show()
```

`@MainActor AgentUI` is the native public entry point; its controller and window are internal, not host-embeddable APIs.
All scenes use the same `AIAgent.default` named `main`; configure it once before starting UI. The SDK keeps
`AIAgentCentral` as an internal registry for the future multi-Agent lifecycle, while host modules use the default Agent.
Startup prepares the last selected valid session,
then the most recent valid session, or the first session in Core. `ui.agent`, read-only `ui.session` and `ui.workspace` expose the binding.
`show()` / `hide()` affect the whole UI (including the ball), without deleting data or cancelling runs.
`setDisplayState(.collapsed/.expanded, animated: true)` while hidden only stores the next mode, never reveals it.
Pure H5 workspace needs no installation; optional host extensions use `ui.workspace.configure(host:)`.
See [UI Customization](docs/UICustomization.md) for direct quick actions/delegate/accessory APIs and [Workspace](docs/Workspace.md) for session data and host slots.
For UI inside a host screen, build against `AISession` directly.

## Documentation

| Guide | Description |
|---|---|
| [接入指南](docs/Integration.md) | 最小改动接入、模型设置和验收 |
| [深度接入](docs/DeepIntegration.md) | 分析宿主源码、注册业务工具、按需定制和验证 |
| [Getting Started](docs/GettingStarted.md) | Installation, provider registration, first session |
| [Architecture](docs/Architecture.md) | Default Agent architecture and runtime flow |
| [Providers](docs/Providers.md) | `ModelProvider`, `ModelSpec`, provider stream events |
| [Tools](docs/Tools.md) | `ToolProtocol`, schemas, outputs, tool registration |
| [UI Customization](docs/UICustomization.md) | Overlay UI and custom UI built on `AISession` |
| [Maintenance audit](docs/OptimizationPlan.md) | Verified fixes, validation results and remaining work |

## Example App

The shared UIKit demo lives in `Examples/iOS/AppAgentDemo.xcodeproj` and runs on iOS as well as Mac Catalyst.

```bash
cp Examples/iOS/Resources/config.json.example Examples/iOS/Resources/config.json
```

Fill in `Examples/iOS/Resources/config.json`, open the demo project, then choose an iOS destination or **My Mac (Mac Catalyst)** and run.

To verify the Mac build from the command line:

```bash
xcodebuild \
  -project Examples/iOS/AppAgentDemo.xcodeproj \
  -scheme AppAgentDemo \
  -configuration Debug \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

## License

AppAgent is released under the Apache 2.0 License. See [LICENSE](LICENSE) for details.
