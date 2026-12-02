# UI Customization

AppAgent currently exposes UIKit UI types from the single `AppAgent` module on iOS and Mac Catalyst. The UI source lives under `Sources/UI`, but there is no separate `AppAgentUI` product. Native AppKit targets can use AppAgent Core but do not compile these UIKit overlay types.

## AgentUI — the only native UI entry point

`@MainActor AgentUI` owns one passthrough UI above the host app. Retain the returned instance; its controller and window are internal implementation details, not native public APIs.

```swift
import UIKit
import AppAgent

let ui = try await AgentUI.start(
    in: windowScene,
    showMode: .expanded
)

// start returns HIDDEN, even with showMode: .expanded.
ui.show()
```

The signature is `static start(in: UIWindowScene, showMode: ShowMode = .expanded) async throws -> AgentUI`.
Every scene uses `AIAgent.default`. Apply host configuration before starting UI; `ui.agent` is that same object.

`show()` / `hide()` control the **whole UI, including the floating ball**. Hiding neither deletes session/workspace data nor cancels a run.
`ui.setShowMode(.collapsed, animated: true)` and `.expanded` select the ball or expanded UI; `animated` defaults to true.
While hidden, this only stores the next mode: it never reveals UI. `ui.isVisible` and `ui.showMode` expose the two independent states.
Showing another `AgentUI` hides the previous foreground UI. Empty areas pass touches to the host.

**Hosts do not push, present or embed the internal controller.** Geometry, keyboard tracking and decision-card placement assume a dedicated window.
For chat inside a host screen, build against `AISession` instead.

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

Three visibility flags are independent: `isWindowVisible` (whole UI incl. the ball), `isInputBarCollapsed` (chat panel collapsed
into the ball) and `isWorkspaceExpanded` (the bound session's workspace). The workspace stays on screen while the chat panel is
collapsed, until the user taps its collapse button. The bound session carries the same states plus app activity as
`session.uiBinding: SessionUIBinding?` (nil = not bound); `isForeground` is true when either the chat panel or the workspace is
actually visible. See [Workspace](Workspace.md) «会话与界面的状态».

## Host navigation accessory and bottom reservation

Set `ui.navigationAccessory: AppAgentNavigationAccessory?` directly (`isActive`, `accessibilityName`); nil hides the host button.
`ui.onNavigationAccessoryTapped` is the host's tap callback. The host maintains its own page state.
The SDK workspace has a separate button/state/callback; it never overwrites these host properties.

The SDK pulls extra bottom space from `ui.delegate` via `appAgentHostReservedBottomHeight()` (default 0, in addition to the safe area).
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
