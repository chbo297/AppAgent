# UI Customization

AppAgent currently exposes UIKit UI types from the single `AppAgent` module on iOS and Mac Catalyst. The UI source lives under `Sources/UI`, but there is no separate `AppAgentUI` product. Native AppKit targets can use AppAgent Core but do not compile these UIKit overlay types.

## AgentUI — the only native UI entry point

`@MainActor AgentUI` owns one passthrough UI above the host app. Retain the returned instance; its controller and window are internal implementation details, not native public APIs.

```swift
import UIKit
import AppAgent

let ui = try await AgentUI.start(
    in: windowScene,
    displayState: .expanded
)

// start returns HIDDEN, even with displayState: .expanded.
ui.show()
```

The signature is `static start(in: UIWindowScene, displayState: DisplayState = .expanded) async throws -> AgentUI`.
Every scene uses `AIAgent.default`. Apply host configuration before starting UI; `ui.agent` is that same object.

`show()` / `hide()` control the **whole UI, including the floating ball**. Hiding neither deletes session/workspace data nor cancels a run.
`ui.setDisplayState(.collapsed, animated: true)` and `.expanded` select the ball or expanded UI; `animated` defaults to true.
Expanding restores the current session’s chat detent and workspace visibility without focusing the input.

While hidden, this only stores the next mode: it never reveals UI. `ui.isVisible` and `ui.displayState` expose the two independent states.
Showing another `AgentUI` hides the previous foreground UI. Empty areas pass touches to the host.

**Hosts do not push, present or embed the internal controller.** Geometry, keyboard tracking and decision-card placement assume a dedicated window.
For chat inside a host screen, build against `AISession` instead.

## Model settings and response details

`AgentUI.presentSettings()` opens model configuration directly in the overlay. To present it from a host controller, use `AgentUI.settingsNavigationController(agent:onSave:)` and apply the returned settings to the agent. Clearing the configuration passes empty settings to the same callback. When multiple voice recognition engines are registered, the microphone button opens engine selection.

To enter the standard editor on the Custom tab after authorization, provide an endpoint with its credentials, headers and any prior model choices for the same account. The SDK selects Custom, displays a masked read-only credential and loads the catalog on first appearance when there is no matching snapshot. Users can switch services while testing. Only the original endpoint uses the authorized credential. The `onSave` callback can run more than once and can report a different service, so check the endpoint before updating account-specific state.

```swift
let page = AppAgentSettingsViewController(authorizedCustomEndpoint: authorizedEndpoint, displayName: serviceName)
page.useModelProbes(of: agent)
page.onSave = { [weak agent] settings in
    Task {
        await agent?.applyEndpointSettings(settings)
    }
}
present(UINavigationController(rootViewController: page), animated: true)
```

### Model probe lifetime

Each `AIAgent` lazily owns an `AppAgentModelProbeManager`. The overlay and the navigation factory bind the editor automatically. The overload without an agent uses `AIAgent.default`. For a directly constructed editor, call `useModelProbes(of:)` before loading its view. An unbound editor keeps its tests local.

The editor owns credential entry and catalog discovery. Once a catalog loads, the manager schedules up to eight probes. Closing the editor detaches its observer. Reopening it on the same agent shows the current results and progress. Switching tabs leaves the batch running. Starting a batch for another endpoint pauses the first one. Stopping a batch preserves completed measurements for a manual resume.

During a test, the editor updates status and timing in place. Users can select and reorder models immediately. Once the full batch finishes and the user releases the list, selected models stay first in their current priority order and the remaining models are ranked by first-token latency. Pausing a batch leaves the order unchanged.

Saved endpoints retain their catalog and measurements across launches. Restoring an interrupted batch waits for user action before sending more requests. Changing credentials invalidates results, and clearing settings removes the cache. A setup with no saved selection stays in memory. Agent release cancels active work. Hosts retaining a long-lived agent can call `agent.stopModelProbes()` on the main actor when shutting down. Hiding the overlay leaves the agent active. iOS may suspend execution in the background.

For a dedicated import screen with manual confirmation, use the following initializer. Supply model hints only for the same account and endpoint.

```swift
let page = AppAgentSettingsViewController(
    importing: authorizedEndpoint,
    preferredModelID: recommendedID,
    previousModel: previousCandidate
)
page.onSave = { settings in
    Task {
        await agent.applyEndpointSettings(settings)
    }
}
present(UINavigationController(rootViewController: page), animated: true)
```

The first appearance fetches the catalog. With no explicit enabled models, the editor tests the previous model and protocol if listed. Otherwise it tests only the recommended ID across its listed protocols. The first candidate to pass both text and tool checks is preselected. Without a match the user chooses manually. Selecting a model takes precedence over late results. Users can stop testing, retry discovery, add a model or reorder their choices. Saving persists the draft and invokes `onSave`. Dismissing cancels in-flight checks and discards the draft.

To open a host setup flow from the missing-provider message, implement `AppAgentUIDelegate.appAgentRequestModelSetup()` and return `true` after presenting it. Returning `false` opens the built-in settings.

Successful answers hide processing details by default. Set `AppAgentSettingsStore.alwaysShowThinkingProcess = true` to keep the details available after an answer. This persisted host preference updates the chat display without changing model requests, live progress or error details.

## Host commands and H5

A visible workspace document can call `await appAgent.ui.setDisplayState("expanded")` or pass `"collapsed"`. The result includes `ok` and the applied `state`, or an error `code`. The workspace stops accepting UI commands when it is hidden.

Native integrations register supported operations at startup with `AgentUICommandChannel.shared.register(_:handler:)`. Use the process-local default notification center on the main thread. Observe `AppAgent.Command.Result` before posting `AppAgent.Command.Request`. Version 1 uses these user-info fields:

```json
{"version":"1","requestID":"<unique ID>","command":"ui.setDisplayState","arguments":{"state":"expanded"}}
```

The synchronous result notification carries the same `requestID`, `version` and a `result` dictionary. A missing receiver produces no notification. A sender requiring a receipt should report `unavailable` when posting returns without a matching result. Receivers reject unsupported versions and unknown commands. Each handler validates its own arguments and foreground requirements.

## Session binding stays in Core

Startup awaits Core's `agent.prepareInitialSession()`: restore, use the last explicitly selected/activated valid session,
otherwise the most recent valid session (`updatedAt`), otherwise prepare the first session. Valid means an active top-level session of this agent.
Selection is stored by agent identity in Core (`SessionSelectionStore`), not in a UI namespace; ordinary background session creation does not replace it.

`ui.session: AISession?` is read-only. Bind an existing session or create one through Core:

```swift
try ui.setSession(session)

let fresh = await ui.agent.createSession(title: "Chat")
try ui.setSession(fresh)
```

`setSession` requires the **exact active instance** in `ui.agent.sessionManager`, with `delegationDepth == 0`.
Foreign, archived, purged, delegated or replaced same-ID instances throw `AgentUIError`; matching an ID is not enough.
Switching only changes the binding and records selection; it does not reveal hidden UI or stop the old run.
There is no UI `newSession` API. If the bound session is removed, UI asks Core to prepare a valid replacement without automatically revealing itself.

## Quick actions

Configure the floating button's menu directly through `ui.quickActions: [AppAgentQuickAction]`. Registration stores only titles
and closures; it does not construct the menu or call image providers.

```swift
ui.quickActions = [
    AppAgentQuickAction(
        title: "需求列表",
        imageProvider: {
            UIImage(named: "requirement_list")
        },
        handler: { [weak self] selectedAt in
            self?.openRequirementList()
        }
    )
]
```

Array order is nearest-to-finger first. The complete menu is `[expand/collapse, your entries…, AppAgent settings]`.
Only expand/collapse is fixed. Set `ui.includesSettingsQuickAction = false` (default `true`) to drop the built-in
settings row and lay out the rest yourself; call `ui.presentSettings()` to open AppAgent settings inside AppAgent's
own window (it shows hidden UI first), e.g. from a row in your own settings page.
All rows are 56pt. Near the top edge, the menu opens downward while preserving nearest-first order. A long list
has a height-limited viewport; hold near its top/bottom edge to scroll without releasing the original press.

`imageProvider` runs synchronously on the main actor the first time its row becomes visible, once per menu opening.
Images retain their original/template rendering mode and are fitted into a 24pt slot. The menu releases its images
on dismissal; it does not cache them across openings. Create the image **inside** the provider rather than capturing
an already-created image. UIKit's own image cache is independent. Providers should not download or do heavy I/O.

`handler` runs on the main actor after the menu closes and the button state is restored. `selectedAt` is the time
the finger releases over that entry. Cancellation or release outside the menu does not invoke it. Use weak captures
if the owner also retains `ui`. Changing the array only affects the next opening; assigning `[]` clears entries.
These are UI configuration, not persisted agent/session state.
The initializer is `AppAgentQuickAction(title:imageProvider:handler:)`: `imageProvider` is a lazy `@MainActor () -> UIImage?`,
and `handler` is `@MainActor (Date) -> Void`.

The press needed to open the menu defaults to `AppAgentInputBar.defaultQuickActionsPressDuration` (0.7s). Only the host
app changes it, through `ui.quickActionsPressDuration` (seconds, negative values clamp to 0); it applies from the next press.

## Observing AppAgent UI State

Adopt `AppAgentUIDelegate` to learn where AppAgent currently sits and what of the host it covers:

```swift
ui.delegate = self

func appAgentUIStateDidChange(_ state: AppAgentUIState) {
    // 输入栏（收起态就是悬浮球）位置、对话面板可见区的位置与高度
    let ball = state.inputBarFrame
    let panel = state.chatPanelFrame          // nil = 面板不可见
    // 所有盖住宿主的区域；opacity 低于阈值说明正在淡出、其实不再遮挡
    let blocking = state.areas.filter {
        $0.opacity > 0.5
    }
    // 想跟着一起动就用同一份动画参数；duration == 0 表示手势跟手帧
    if state.animation.isAnimated {
        UIView.animate(withDuration: state.animation.duration,
                       delay: 0,
                       options: state.animation.options) {
            relayout(around: blocking)
        }
    } else {
        relayout(around: blocking)
    }
}
```

All rects are in host **window** coordinates. State is de-duplicated by geometry, so the same picture is never reported twice. `ui.state` gives the same snapshot on demand.

The visibility flags report window visibility, the ball state and effective workspace visibility. Calling `ui.setDisplayState(.collapsed)` keeps any visible workspace open. To open a workspace with only the floating ball, use `try ui.switchView(to: .workspace, for: session, fullscreen: true)`. Tapping the ball restores the saved chat height. The bound session exposes app and window scene activity through
`session.uiBinding: SessionUIBinding?` (nil = unbound). `isForeground` reports whether the chat panel or workspace is actually visible.
Host preflight can check `ui.workspace.hasHostUIBinding(sessionId:)` while the scene is inactive. A host committing UI directly can check `canAffectHostUI(sessionId:)` in the same main-actor segment. For tools with asynchronous preparation use [SessionUIBoundTool](ToolSafety.md) to retain the original binding through submission.

## Interface orientation

Implement `appAgentSupportedInterfaceOrientations()` on `AppAgentUIDelegate` to return the orientations the current host page allows, such as `.portrait` or `.landscape`. The default implementation returns `nil` and preserves UIKit’s defaults. On iOS 15, hosts may also implement `appAgentShouldAutorotate()`. When the host changes its policy, call `ui.invalidateHostInterfaceOrientations()`.

The long-press voice panel keeps the interface orientation it opened in, including while editing the transcript. When the panel closes, AppAgent asks UIKit to re-evaluate the current host policy.

## Host navigation accessory and bottom reservation

Set `ui.navigationAccessory: AppAgentNavigationAccessory?` directly (`isActive`, `accessibilityName`); nil hides the host button.
`ui.onNavigationAccessoryTapped` is the host's tap callback. The host maintains its own page state.
The SDK workspace has a separate button/state/callback; it never overwrites these host properties.

The SDK pulls extra bottom space from `ui.delegate` via `appAgentHostReservedBottomHeight()` (default 0, in addition to the safe area).
This space lifts the resting expanded input bar and the default floating button. Users can drag the button into the reserved area and keep their chosen position.
After host page or bottom-control changes, call `ui.invalidateHostReservedBottomHeight()`.
Either active companion page (host or workspace) suspends this reservation; see `UILayer.md` for the geometry rules.

## Workspace UI versus session data

`ui.workspace` is a read-only `AgentWorkspaceUI`. Pure H5 works by default, with no host or mandatory installation.
Optionally call `ui.workspace.configure(host: myHost)` for lazy native slots and approved page actions; nil removes those extensions.
`ui.workspace.isEnabled` controls display/resources, not data access. Durable content remains `session.workspace: SessionWorkspace`.
Host protocols and the unchanged page JS contract (`hostApp.invoke` / `send`) are defined in [Workspace](Workspace.md).

## Custom UI with AISession

For a fully custom UI, use `AISession` directly:

```swift
let stream = session.sendMessage("Hello")

for await event in stream {
    switch event {
    case .streamingContent(let delta):
        await MainActor.run {
            appendAssistantText(delta)
        }

    case .toolCallStarted(let call):
        await MainActor.run {
            showToolStatus(call.name)
        }

    case .toolCallCompleted:
        await MainActor.run {
            hideToolStatus()
        }

    case .completed(let result):
        await MainActor.run {
            finalizeAssistantMessage(result.text)
        }

    case .error(let error):
        await MainActor.run {
            showError(error.localizedDescription)
        }

    default:
        break
    }
}
```

You can also observe `session.uiState`:

```swift
session.uiState.onChange = { key in
    Task { @MainActor in
        switch key {
        case "streamingText":
            renderStreamingText(session.uiState.streamingText)
        case "isStreaming":
            setSendButtonEnabled(!session.uiState.isStreaming)
        case "lastError":
            if let error = session.uiState.lastError {
                showError(error.localizedDescription)
            }
        default:
            break
        }
    }
}
```

## Input Bar and Message Types

The UIKit layer is intentionally small:

- `AgentUI` / `AgentWorkspaceUI`: public UI facades; controller/window access stays internal
- `AppAgentInputBar`: multi-line input, send button, collapsed menu behavior
- `AppAgentTextView`: multi-line text input used by the input bar (grows up to 3 lines, then scrolls)
- `AppAgentMenuButton`: compact menu button
- `ChatMessage`: UI-facing message model
- `ChatMessageCell`: table cell for user, assistant, streaming, error, and tool-info display

For deeper customization, build your own UI against `AISession` and `AIAgentEvent`.
