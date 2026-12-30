# Architecture

The [package manifest](../Package.swift) defines the main `AppAgent` product and the optional `AppAgentLifeTools` product for calendar and reminder access. Hosts that only need the agent and its UIKit interface can link `AppAgent` alone.

The main target groups implementation files by responsibility.

```text
Sources/
  Core/   Agent loop, sessions, providers, tools, memory, skills
  UI/     AgentUI / AgentWorkspaceUI facades and internal UIKit rendering
```

Those directories are organizational boundaries inside the same target, not separate importable modules.

## Package Layout

```text
Package.swift
  product: AppAgent
  target:  AppAgent
  path:    Sources
  product: AppAgentLifeTools (optional)
  target:  AppAgentLifeTools (LifeTools/)
  target:  AppAgentObjCSupport (ObjCSupport/; Objective-C exception bridge)
```

Use:

```swift
import AppAgent
```

Do not import `AppAgentCore` or `AppAgentUI`; those products do not exist in the current package.

## SDK and host responsibilities

The SDK owns the agent loop, sessions, tool dispatch and the workspace. The host implements domain actions and registers them through [HostToolSet](../Sources/Core/Tool/HostTools.swift). Business rules and clients for specific services stay in the host.

An `AISession` owns the workspace data even without a visible UI. `AgentUI` manages the canvas and slot lifecycle. A host can implement [AppAgentWorkspaceHost](../Sources/UI/Workspace/AppAgentWorkspaceHost.swift) to supply native views and allowed actions. The host interprets its slot data. See [Workspace](Workspace.md) for binding and restoration.

## Runtime Layers

```text
AIAgent.default (the host-facing Agent named main)
AIAgentCentral (SDK-internal registry reserved for multi-Agent management)

AIAgent
  AIAgentProfile
  HostAppProfile
  context: AIAgentContext
  ModelPolicy
  ToolCentral
  ModelProviderCentral
  MemoryStore
  SkillsManager
  AISessionManager
    AISession
      context: AISessionContext
      workspace: SessionWorkspace (durable data)
      uiState: SessionUIState (transient UI data)
      LLMExecutor
        ModelProvider
        ToolProtocol

AgentUI (@MainActor; start returns hidden)
  agent: AIAgent
  session: AISession? (read-only; setSession validates exact active top-level instance)
  workspace: AgentWorkspaceUI (read-only; optional host extensions)
  internal passthrough window/controller (not host APIs)
```

## Agent Layer

`AIAgent` is the facade used by host apps. It owns:

- `AIAgentProfile`: identity, prompt builders, tool prompts, memory config, tool timeout, max iterations
- `HostAppProfile` / `AIAgentContext`: fixed host definition and shared runtime inputs, respectively
- `ModelPolicy`: primary and fallback model references in `"provider/model"` format
- `ToolCentral`: shared tool registry and per-session tool factories
- `ModelProviderCentral`: provider registry and model resolution
- `MemoryStore`: long-term and hot memory
- `SkillsManager`: markdown skill discovery and lifecycle
- `AISessionManager`: session creation, lookup, persistence, deletion

Core exposes one host-facing `AIAgent.default`, whose stable identity is `main`. Reading it does not start a session or consume the host's opportunity to configure it.
`AIAgentCentral` remains in Core as the registry for future multi-Agent creation and lifecycle management. Its managed creation entry is currently closed to host modules.
Configure it once before preparing sessions or starting UI; duplicate or late configuration throws.
Agent and host definitions are both captured in the session mask; runtime inputs stay in Context.
`agent.prepareInitialSession()` restores and chooses the last selected/activated
valid top-level session, then the most recently updated valid one, otherwise prepares the first. `SessionSelectionStore` belongs
to Core and is keyed by agent ID; background creation does not replace the selection.

Configure the default Agent in the app's integration entry point:

```swift
let agent = AIAgent.default
try agent.configure(
    profile: AIAgentProfile(identity: "You are helpful."),
    providerCentral: providerCentral,
    modelPolicy: ModelPolicy(primary: "anthropic/claude-sonnet-4-6")
)
```

## Session Layer

`AISession` represents one conversation. It stores:

- `messages: [AIAgentMessage]`
- resolved `provider` and `modelId`
- installed per-session tools
- `context: AISessionContext`: session runtime inputs and independent reporting baseline (see [Context](Context.md))
- session-level tool policy
- `SessionUIState`
- `workspace: SessionWorkspace`: durable H5 files/state and native-slot content/state; independent of UI existence or visibility
- `uiBinding: SessionUIBinding?`: in-memory UI binding written by the UI layer (UI visible, chat panel expanded, workspace expanded,
  app active); never gates data writes
- mounted `LLMExecutor`

`sendMessage(_:)` returns `AsyncStream<AIAgentEvent>` and starts the executor.

## Provider Layer

Providers conform to `ModelProvider`:

```swift
public protocol ModelProvider: Sendable {
    var name: String { get }
    var baseURL: String { get }
    var apiKey: String { get }
    var apiProtocol: APIProtocol { get }
    var customHeaders: [String: String] { get }
    var models: [ModelSpec] { get }
    var requestTimeout: TimeInterval { get }

    func streamCompletion(
        messages: [AIAgentMessage],
        system: [ContentOrCacheControl<SystemPrompt>],
        tools: [ContentOrCacheControl<any ToolProtocol>],
        modelId: String
    ) -> AsyncThrowingStream<ProviderStreamEvent, Error>
}
```

The built-in provider is `AnthropicProvider`; it dispatches Anthropic Messages,
OpenAI Chat Completions and OpenAI Responses wire formats. These are protocol
mappers inside one provider, not separate provider classes.

## Tool Layer

Tools conform to `ToolProtocol` (abbreviated below; the full protocol in
`Sources/Core/Tool/ToolTypes.swift:275` also declares `usageGuide`, `operationGuides`,
`deferredGroup`, `safetyLevel(for:)`, `outputMaxBytes`, `preflightRejection(for:session:)`,
`waitsForUser`, `chatAction(for:)` and other optional/defaulted members):

```swift
public protocol ToolProtocol: Sendable {
    var name: String { get }
    var description: String { get }
    var parameters: Tool.Schema { get }
    var enabled: Bool { get }
    var group: String { get }
    var deferredGroup: String? { get }
    var safetyLevel: Tool.SafetyLevel { get }
    func safetyLevel(for arguments: [String: JSONValue]) -> Tool.SafetyLevel

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output
}
```

`ToolCentral` stores shared tools and factories. When a session is created, the session receives a filtered snapshot of available tools.

## UI Layer

UIKit files live in `Sources/UI` and are compiled when UIKit is available.

Native UI entry points:

- `@MainActor AgentUI`: starts hidden, binds Core's agent/session, and directly exposes quick actions, delegate and host navigation accessory. Session creation remains in Core; no UI `newSession`
- `AgentWorkspaceUI`: read-only `ui.workspace`, enabled by default with pure H5; optional `configure(host:)` adds lazy native slots and approved page actions. Its `isEnabled` controls UI, not Session data

The passthrough `AppAgentWindow` (`.normal + 1`) and `AppAgentViewController` are internal. The session container holds workspace
below chat; the collapsed input bar is the ball. Collapsing to the ball hides both session surfaces. Expanding restores their saved settings. `show/hide` control the entire UI non-destructively, while `setDisplayState` changes
collapsed/expanded mode without revealing a hidden UI. Workspace and host navigation accessories have separate state and callbacks.
Nothing enters the host's view hierarchy. Integration details live in [UI Customization](UICustomization.md) and [Workspace](Workspace.md).

The UI layer is optional at runtime. Apps can ignore it and build directly against `AISession`.

## Persistence

`SessionStorage` abstracts session persistence. The SDK includes:

- `InMemorySessionStorage`
- `FileSessionStorage`

Memory storage is separate and uses `MemoryStorage`, with in-memory and file-backed implementations.

## Data Flows

### A turn, from input to UI

```text
AISession.sendMessage / sendAppRequest
  -> AISessionManager.startRunIfAdmitted (RunGovernor concurrency limit)
  -> LLMExecutor.run
       -> assembleSystemPrompt + tool offer
       -> HostStateReporter.prepare (read host, diff against modelSeenFields)
       -> insert Host State message + context observation into request
       -> ModelProvider.streamCompletion (protocol mapper)
       -> Tool calls: preflight -> permission decision -> ToolExecutionGate
                       -> execute -> Tool.Output -> next request
       -> completion: commit PreparedHostContext, append assistant message
  -> AsyncStream<AIAgentEvent> (text deltas, tool status, turn end, errors)
  -> AgentUI / ChatMessageAssembler renders from AIAgentMessage metadata
```

- Host Context is prepared before every provider request and only committed after a fully
  successful stream; failure or cancellation discards the pending state.
- Tool permissions combine static `safetyLevel`/`MutationPolicy`, host
  `ToolPermissionPolicy`, and session/device grants; delegated sessions can only inherit,
  not request new grants.
- `LLMExecutor` also owns provider retries, tool loop detection, context compression,
  cancellation, and `SessionUIState` updates.

### Workspace and native slots

```text
Session workspace (durable, per session)
  ├─ H5 files + state (written by file tools / workspace tool)
  └─ Native slot content + state (written by host tools, e.g. map slot)
        │
        ▼
AgentWorkspaceUI (reads SessionWorkspace)
  ├─ pure H5 canvas
  └─ host slot views created by AppAgentWorkspaceHost
        ▲
        │ page actions / slot commands (permission checked)
        └─ host business implementation

UI visibility is independent from Session data: reads and writes work without a window;
only operations touching visible UI check the foreground binding.
```

### Host capability boundary

- Fixed host definition: `HostAppProfile` + `AIAgentProfile` (identity, tool prompts,
  file resources, permission store).
- Dynamic host state: `hostStateProvider` -> `HostStateReporter` -> Host State messages.
- Host tools: `HostToolSet` registered through `ToolCentral.registerHost`; SDK built-ins
  and host wrappers share `ToolProtocol`, and only `ToolProtocol` is model-visible.
- Inspection/hotfix: `HostToolset` composes runtime inspect, web inspect, hotfix and
  host inspection scope according to `HostDeploymentProfile`.

For host-specific extension points, see [HostContext](HostContext.md),
[Workspace](Workspace.md), [ToolSafety](ToolSafety.md) and [Providers](Providers.md).
