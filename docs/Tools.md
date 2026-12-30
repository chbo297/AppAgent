# Tools

AppAgent tools conform to `ToolProtocol`. Tools are registered in `ToolCentral` and copied into each `AISession` when the session is created.

## Compact tool definitions

Expose the canonical parameters and the constraints needed for a first call. Use `offset` and `limit` for `session read`. For custom Workspace pages, request the relevant guide before writing unfamiliar bindings.

Count function definitions after provider mapping. Cache markers in the internal segment list are not callable tools.

## Choosing operations

- `memory`, `clipboard` and `todo` take `op`. For a session checklist use `list`, `upsert` by id, or `replace` with a complete list. Invalid items reject the batch.
- `session` uses `archive`, `list_archived` and `restore_archived`. Permanent deletion is available only in the UI.
- `workspace` uses `show_layer` and `hide_layer` for visibility, `switch_view` for navigation, `delete_files` for selected paths and `clear_h5` for all H5 content and the title.
- `device_info` describes hardware and the OS. Use `host_info` for app identity and build information.
- Use `app_ui` to inspect views. When the current request offers `app_runtime_inspect`, `includeClasses=true` selects implementation names under the same scope rules. For example, `view_info` adds `class` and `superclass` and names the parent view by class. Loading a group affects subsequent requests only. Use `app_runtime_inspect` for `get_object_property`, `set_object_property`, `set_view_property`, `invoke_view_method` and `invoke_method`.
- `app_hotfix set_enabled` requires the slot name and a boolean `enabled`.

## Host inspection boundary

Hosts can opt into on-demand patch management with
`HotfixTool(provider: provider, deferredGroup: "maintenance")`. Register a
summary for the group in the same tool central. Omitting the group keeps the
tool available immediately. Loading a group does not grant runtime permissions.

Hosts that save patches through their own tool pass `persistenceHint`. For a
process-only provider the hint replaces the generic persistence sentence in the
tool description and is returned as `persistence` after `apply` or enabling
`set_enabled`. The SDK does not name host tools; the host supplies the whole sentence.

`app_runtime_inspect`, `app_hotfix`, `app_user_defaults` and host
resources accessed through `file` default to `scope: "host"`. Omit the parameter
for normal work.
`detail: "full"` expands detail, not scope.

- `host`: inspect and operate on the host, excluding AppAgent-owned UI/runtime
  targets and internal settings/storage.
- `appagent`: inspect the SDK itself, only when explicitly requested and approved.
- `all`: both ownership domains, also requiring explicit approval.

An SDK-scope request uses `AISession.requestDecision(.appAgentInspection(...))`.
No responder means denial. Approvals and denials are coalesced within the current
turn and discarded when it ends or is cancelled; they are never persisted.
Read approval does not authorize writes or replace sensitive/dangerous operation
approval. `toolMutationPolicy = .readOnly` still rejects mutations.
Hosts can set `session.allowsAppAgentInspection = false` to disable SDK access.
No new model call, injected rule list, or confirmation is needed for host scope.

The overlay binds `session.inspectionSceneIdentifier` automatically. Headless or
custom UI integrations can bind a `UIWindowScene.session.persistentIdentifier`
themselves. Window paths are scoped to that scene; they do not follow the SDK
input window when it becomes key. Use the returned `W<n>:` handles rather than
assuming `n` is an index into a filtered window array. Subview indices retain their
actual UIKit positions, so paths must be refreshed after hierarchy changes.
For embedded/custom SDK UI, use `HostInspectionUIKit.markAppAgentOwned(_:)`
on its root; ordinary UIKit descendants inherit that ownership. Shared helper
libraries such as BOUIKit are not excluded wholesale.

Screenshots are exempt from SDK inspection approval for every target and scope.
`target: "app"` selects one window/view using `scope` (host by default) and `path`;
scope is not a pixel boundary. Mixed App/SDK views, blur and backdrop pixels are
allowed, with UIKit hierarchy rendering used to preserve their appearance.
`target: "workspace"` captures this session's visible workspace; `target: "screen"`
composes the active scene's visible windows. These composite targets do not save
files. Cancellation, scene binding, image limits and screenshot storage boundaries
remain enforced; saving still respects readOnly. Special host restrictions use the
existing explicit `toolExecutionGate`, not a default screenshot approval gate.
Hotfix slots retain their original scope
and scene constraints when re-enabled, but never retain approval from an old turn.

Default storage filtering protects SDK preferences, raw sessions, memory/skills
storage, logs and diagnostic exports. The normal
`agent://workspace` resource and screenshot artifacts remain available.
Dedicated `memory`, `todo`, `skill` and `session` tools retain their intended
functionality. Mixed `Library/Preferences` files require `all`; use
`app_user_defaults` for host-only key access.
The pathname checks cover the standard SDK locations and their resolved aliases.
Custom storage locations and deliberately broad host-configured workspaces remain
the host's responsibility. These checks do not track copied data/hard links or
prevent another thread replacing a file between validation and I/O.

`RuntimeInspectProvider` and `HotfixProvider` receive an immutable
`HostInspectionContext` on every call. Custom providers must enforce it before
enumeration, target resolution, mutation and patch re-enabling. Do not store a
mutable global scope on a shared provider. `HostStateProvider`,
`AppActionProvider` and `AppEntryOpeningProvider` are host-only contracts; the SDK
cannot safely infer ownership from opaque host strings.

This is an inspection boundary, **not an in-process security sandbox**. Arbitrary
host getters, selectors or custom providers may have global effects; avoid
exposing them to untrusted callers. The whole-process memory footprint reported
by `device_info` still includes AppAgent and other SDKs—there is no fabricated
“SDK-subtracted” value. Public native provider APIs are trusted integration APIs,
not substitutes for the tool authorization path.

## Local values in tool results

For a long, opaque value, call `Tool.localValueReference(value)` inside the tool. Return the resulting token alongside the field name. Tell the model to copy that exact token into its reply or a subsequent tool argument in this run. If registration returns `nil` (for example in a standalone call), provide a direct field lookup. Use ordinary output when the model needs to inspect the content.

The executor inserts the original value on the device. A token occupying an entire argument value preserves its JSON type. Inline insertion uses text, including in streamed answers. Inserted text is never interpreted as another token. The display history saves the rendered answer and the provider receives its compact template. Argument resolution precedes validation and permissions. A missing or expired reference fails the call and requires a fresh lookup. Tokens represent a snapshot and expire at the end of the run.

## Files in assistant replies

Use `file.list` to page through a resource directory. It returns 20 entries by
default, accepts a one-based `offset` and a `limit`, and returns `next_offset`
when another page exists. For timestamp-prefixed names, `order: "name_desc"`
lists the newest first. `file.search` accepts either a directory or a single file.

On iOS, `host://sandbox/` addresses the app data container, including Documents,
Library and tmp. To deliver generated text, write it using `file.write` first.
Then call `file` with `op="export"` and `uri="agent://workspace/report.text"`.
For a ZIP of that file, keep the same verified `uri` and add `archive: true`.
Use `uris` only when the user explicitly requests multiple items, listing only
the verified selections. Directories and batches always produce a ZIP.
Use `name` to choose the delivered file name.

Export copies original bytes into session storage. Each source and directory entry
must resolve within the resource and the iOS data container. The file system must
permit the read. There is currently no additional sensitive-file filter for export.
Normal file operations retain their existing scope rules.

A host tool can return `try session.exportFile(data: encoded, named: "state.json")`
or `try session.exportFile(at: temporaryURL)`. Its tool result records an attachment
with the current turn and sends a short receipt to the model. The chat displays a
file card or an image thumbnail. File taps open the system share sheet. Image taps
open the full-screen image viewer, with pinch to zoom and an action to share the original file. Archives and restored sessions retain these
files. Merged sessions own independent copies.

## Opening a product entry

Call `open_entry` with `{}` to discover entries. `available_entries` lists each
entry's `key`, `name` and `description`. When present, `parameters` lists accepted
parameter names and `required` lists the required subset. Discovery submits no request.

To open an entry, pass `entryKey` and an optional `parameters` object. The host's
`AppEntryOpeningProvider.prepareEntry(entryKey:parameters:session:)` receives the originating
session and an empty dictionary when parameters are omitted. It can prepare data asynchronously
and returns a synchronous `AppEntryNavigation` closure that submits all UI changes on the main actor.
Call UIKit navigation APIs directly inside that closure.

The SDK checks the original session binding and cancellation immediately before submitting navigation.
A collapsed chat panel or floating ball keeps the binding. When another session takes over,
the tool returns `submitted: false` and `code: "not_foreground"`. The original session keeps its
prepared data. Switching back displays that data without replaying the navigation.

On acceptance the tool returns `success: true`, `submitted: true` and
`completion: "unconfirmed"`. Check host state before retrying. The provider throws
if it cannot accept the request. Wait for the screen to appear before deciding whether to retry.

## Business actions that update the UI

`AppActionProvider.prepareAction(action:parameters:session:)` returns `.completed(output)` for
data-only work. It can run while the originating session is in the background. Return
`.updateUI` for a visible effect and submit it synchronously inside the closure. The SDK
validates the original binding before running that closure. A `not_foreground` response
means the UI step was skipped. Any completed data work still belongs to the originating session.

## Actions in a chat reply

A tool can implement `chatAction(for:)` to offer a native button for specific repeatable arguments. An `AppEntryOpeningProvider` can opt in through `chatAction(for:parameters:)`. Use a short verb and object for the title. A subtitle or optional thumbnail asset in the host application adds a summary. Return nil for discovery, intermediate work, one-time mutations, and calls that may require the user to choose a different target.

When the executable target becomes known only after the call, implement `chatActionArguments(for:result:)` to save the resolved target or return nil for an intermediate result. Pass `isPrimary: true` to `ChatActionContent` for a result that should remain accessible after subsequent ordinary operations. Each turn keeps the last eligible successful action at the highest priority, including its namespaced tool name and executable arguments. Restoring history only renders it. A tap rechecks the installed tool, host declaration, permissions and execution policy before running it without a model request. The host decides whether a parameter refers to a fixed object or a value such as the current location.

## ToolProtocol

```swift
public protocol ToolProtocol: Sendable {
    var name: String { get }
    var description: String { get }
    var parameters: Tool.Schema { get }
    var enabled: Bool { get }
    var group: String { get }
    var safetyLevel: Tool.SafetyLevel { get }

    func execute(
        arguments: [String: JSONValue],
        session: AISession
    ) async throws -> Tool.Output
}
```

The SDK provides defaults for `enabled`, `group`, and `safetyLevel`.

## Schemas

Tool input is described with `Tool.Schema` and `JSONSchema`:

```swift
let schema = Tool.Schema(
    properties: [
        "city": .string(description: "City name, for example San Francisco"),
        "unit": .string(
            description: "Temperature unit",
            enumValues: ["celsius", "fahrenheit"],
            defaultValue: .string("celsius")
        )
    ],
    required: ["city"]
)
```

Supported schema cases include string, number, integer, boolean, array, and object.

## Outputs

```swift
public enum Tool.Output: Sendable {
    case text(String)
    case json(JSONValue)
    /// Explicit failure. The executor does not infer failure from empty text or JSON.
    case error(String)
    case image(ImageOutput)
    case file(ChatFile)
}
```

The executor records the tool result beside its call and normally returns it to the model.

### Follow-up instructions

Keep first-call requirements, permissions and side effects in the tool definition. A tool can supply a common `usageGuide` and an `operationGuides` dictionary keyed by explicit `op` values. Use these for result interpretation, pagination or later actions. Both sections can accompany the first matching result, including a failure. The name and operation are tracked separately per session and reset after context compression. Unknown or omitted operations receive only the common guide. Host tools keep their namespace. These sections add no extra model requests.

### Ordering calls

The model can group independent reads or prepare work early when the order of a list has no effect on the result. Respect dependencies, requested timing, visible stages and approval pauses. For a sequence of calls in one response, only consecutive safe, non-UI reads can run together. A mutation or UI action separates those groups so that later reads see the updated state. The executor returns results in the original order.

### Confirmed actions

Prefer structured receipts and observed host state. Distinguish submission, arrival at a destination, and completion of the action. If the user requests a screenshot, or missing, conflicting or unreliable evidence leaves an important visual question open, inspect the relevant layer. Prefer a cheaper state check when it answers the question. A display receipt alone cannot establish visual quality.

An automatic retry after an empty response consumes the normal request budget but preserves the position in a single or paired tool sequence. A discarded partial reply or tool call does not qualify for this exception.

A tool opts in by providing a synchronous `directCompletion` handler. For actions, `modelParameters` exposes the optional SDK field `_completesTask`. The model sets it to true when the action alone covers the entire request, without further work or explanation. The SDK strips this metadata before execution, authorization and replay.

By default, the executor considers an intact single action from a plain user request with no preceding answer text. A single successful SDK `load_tools` call may precede the action when it loads that exact group. Group loading still counts toward the request budget. Failed loads, mismatched groups and calls mixed with other work do not qualify. The handler checks the executed arguments and actual receipt without additional I/O. Return `.confirmed(reply:)` only for a verified outcome, otherwise `.continueWithModel`. Missing or invalid metadata, failed calls and empty replies continue normally. App triggers, delegated sessions, attachments and explicit skills are excluded. Authorization, history and final delivery retain their usual paths.

For values only, opt in with `Tool.Schema(valueReply: true)` and a `directCompletion` handler. Validate the operation and fields against the receipt, then pass the selected values in order to `Tool.confirmValues`. The SDK exposes `_reply` for these reads and removes it before executing the tool. Each `#` stands for one value. For example, `device_info(section: system_version)` with `_reply="#/#"` joins the system name and version with a slash. Use `# #` for spaces and `#°` for degrees. Missing fields, an unsupported format or a placeholder count mismatch return control to the model. Omit `_reply` for labels, calculations, prose and additional work. A tool that also supports two-step actions retains `_completesTask` for those actions.

During execution, `Tool.canCompleteDirectly` indicates whether this call is eligible for the single-action handler and the model opted in. Use it to skip optional receipt collection when the model will continue anyway. The flag does not prove success or grant permission. The handler must still verify the result.

For two-step requests, the final tool can separately implement `completionAfterResult`. Both steps must be single intact calls in a plain request. The first must return successful JSON and omit the flag or set it to false. The second must explicitly set it to true. The executor passes the first call’s local tool name, stripped arguments and typed receipt only within the same tool origin. Verify the operation, identity and final state across both receipts. For images, optional `ImageOutput.receipt` carries local evidence separately from the caption. Fail closed when any check, requested review or further work remains. Tools must explicitly opt in to any additional completion path.

### Confirming one action after inspection

Tools can opt in per operation through `inspectionRole(for:)`. The default is `.none`. For an ordinary user request the executor accepts successful batches of safe `.setup` and `.read` operations, including parallel reads. At least one read is required. A skipped or failed call, incomplete response, prior answer text, unrelated operation or previous write disqualifies the sequence. The last batch must contain one `.finalAction` explicitly marked `_completesTask=true`. The tool's `directCompletion` must verify its own evidence. Permissions, tool budgets, history and terminal events follow their normal paths.

For a temporary native view edit the SDK accepts tool and skill loading, native UI reads and inline app screenshots as preparation. A `ViewPropertyReceiptProvider` can return a JSON object with the path, canonical key (`hidden` or `text`), previous and readback strings, `lifetime=current_view` and boolean fields `verified`, `navigationChanged` and `needsReview`. Check the same instance after the write. Only a changed, matching, verified host value with unchanged navigation and no review required qualifies. Use normal model continuation for visual confirmation, persistence, further work or explanations.

### Definition audit

Run `swift test --filter ToolDefinitionAuditTests`. The test reports the current SDK tool offer, instruction bytes, per-tool JSON bytes and exact repeated sentences across instructions, descriptions and nested fields. To compare with a previous run, save just the JSON following `ToolDefinitionAudit ` and pass its path in `APPAGENT_TOOL_BASELINE`. A size change is informational. Missing or duplicate names and tools remaining visible after policy exclusion are test failures. The test helper can also inspect a host’s Responses definitions in a test build. Reports omit request text and schema content.

## Registering Tools

Register host business tools before creating sessions. Implement `ToolProtocol` in the host and pass a [HostToolSet](../Sources/Core/Tool/HostTools.swift) to [ToolCentral.registerHost(_:)](../Sources/Core/Tool/ToolCentral.swift). The SDK exposes the local name `weather_lookup` as `demo_weather_lookup` in this example. Use the exposed name for name filters. Check `origin` and `localName` when applying host-specific rules.

A successful registration replaces the previous set in the same namespace. An invalid namespace, a conflicting name or an unknown deferred group rejects the whole update. The SDK uses `register(_:)` for its own tools.

```swift
let toolCentral = ToolCentral()
let weather = HostToolSet(
    namespace: "demo",
    displayName: "Weather",
    summary: "Local weather reports",
    tools: [WeatherLookupTool()]
)
try await toolCentral.registerHost(weather)

let agent = AIAgent.default
try agent.configure(
    profile: AIAgentProfile(identity: "You are helpful."),
    toolCentral: toolCentral,
    providerCentral: providerCentral,
    modelPolicy: ModelPolicy(primary: "anthropic/claude-sonnet-4-6")
)

let session = await agent.createSession()
```

The default `AIAgentProfile` registers built-in tools automatically. Pass `registerBuiltInTools: false` if you want only the tools you register.

## Deferred tool groups

Standard installation defers device and host details (`environment`), speech and
haptics (`feedback`), fetching a known URL and delegation (`research`), web
inspection (`web_page`) and native inspection (`debug`). Explicit registrations
of the six environment, feedback and research tools default to immediate use.

Keep ordinary calls self-contained. Put fixed defaults and validation in code.
Use operation guides for interpreting results and a targeted read for longer
contracts. For example, `workspace(op: "read", guide: "h5")` returns the page
contract. A registered slot name requests only that slot's commands and events.
A guide read accepts no path and does not change the workspace.

Assign a tool's `deferredGroup` and register a summary with `registerDeferredGroup`.
AppAgent shows the model the groups it can still load. Once all available groups
are loaded, subsequent requests omit `load_tools` and the group summaries.
The entry returns if another eligible group becomes available.

A host that opens a dedicated diagnostic session can explicitly prepare its tools
before sending the first message.

```swift
let session = await AIAgent.default.createSession(title: "Diagnostics")
let prepared = await session.preloadToolGroups([ToolGroups.debug])
```

`prepared` contains the requested groups that are registered and have an
enabled tool allowed by this session's policy. Preloading changes which tool
definitions the model sees. Tool execution still uses the usual permissions.
Preloading applies to this live session. Hosts can call it again after restoration.
Successful tool calls recorded in history continue to restore their groups.

## Per-Session Tool Factories

Use a factory when every session needs a fresh tool instance:

```swift
await toolCentral.registerFactory(
    name: "scratchpad",
    description: "Store short notes for this session.",
    parameters: Tool.Schema()
) {
    ScratchpadTool()
}
```

Factory-created tools and shared tools are both resolved through `ToolCentral`.

## Tool Policies

Tool policies narrow the set of tools available to an agent or session:

```swift
let profile = AIAgentProfile(
    identity: "You are helpful.",
    disabledBuiltInTools: ["clipboard", "text_to_speech"]
)

let session = await agent.createSession(
    toolPolicy: ToolCentral.ToolPolicy(
        allowedNames: ["demo_weather_lookup", "todo"],
        excludedNames: nil
    )
)
```

Agent-level and session-level policies are applied together.

## Safety Levels

```swift
public enum Tool.SafetyLevel: String, Sendable {
    case safe
    case moderate
    case sensitive
    case dangerous
}
```

Sensitive and dangerous tools call `AIAgentDelegate` before execution:

```swift
func aiAgent(
    _ aiAgent: AIAgent,
    session: AISession,
    shouldExecuteTool name: String,
    safetyLevel: Tool.SafetyLevel,
    arguments: [String: JSONValue]
) async -> Bool {
    // Show host app confirmation UI here.
    true
}
```

## Complete Example

```swift
import Foundation
import AppAgent

public struct WeatherLookupTool: ToolProtocol {
    public let name = "weather_lookup"
    public let description = "Look up current weather for a city."
    public let parameters = Tool.Schema(
        properties: [
            "city": .string(description: "City name"),
            "unit": .string(
                description: "Temperature unit",
                enumValues: ["celsius", "fahrenheit"],
                defaultValue: .string("celsius")
            )
        ],
        required: ["city"]
    )
    public let group = "web"
    public let safetyLevel: Tool.SafetyLevel = .safe

    public init() {}

    public func execute(
        arguments: [String: JSONValue],
        session: AISession
    ) async throws -> Tool.Output {
        guard let city = arguments["city"]?.stringValue else {
            return .error("Missing required parameter: city")
        }

        let unit = arguments["unit"]?.stringValue ?? "celsius"

        return .json(.object([
            "city": .string(city),
            "unit": .string(unit),
            "temperature": .number(22),
            "condition": .string("clear")
        ]))
    }
}
```

Use it:

```swift
let toolCentral = ToolCentral()
let weather = HostToolSet(
    namespace: "demo",
    displayName: "Weather",
    summary: "Local weather reports",
    tools: [WeatherLookupTool()]
)
try await toolCentral.registerHost(weather)

let agent = AIAgent.default
try agent.configure(
    profile: AIAgentProfile(identity: "You can answer weather questions."),
    toolCentral: toolCentral,
    providerCentral: providerCentral,
    modelPolicy: ModelPolicy(primary: "anthropic/claude-sonnet-4-6")
)

let session = await agent.createSession()

for await event in session.sendMessage("What is the weather in Tokyo?") {
    switch event {
    case .streamingContent(let delta):
        print(delta, terminator: "")
    case .toolCallStarted(let call):
        print("\nCalling \(call.name)")
    case .completed(let result):
        print("\n\(result.text)")
    case .error(let error):
        print(error.localizedDescription)
    default:
        break
    }
}
```

## Life tools: Calendar and Reminders

`AppAgentLifeTools` is a separate SwiftPM product. It adds the `calendar` and `reminders` tools backed by
EventKit. It is separate because App Store review scans linked frameworks: linking EventKit requires the
calendar / reminders purpose strings even if the app never asks. Hosts that do not need these tools are not
affected.

```swift
.product(name: "AppAgentLifeTools", package: "AppAgent")
```

```swift
import AppAgentLifeTools

// Registers only domains whose Info.plist purpose string exists; returns what was registered.
let enabled = await LifeTools.register(in: .default, domains: [.calendar, .reminders])

// Ask once before the agent reads calendar / reminder content (it is sent to the model provider).
let profile = AIAgentProfile(
    identity: "...",
    toolPermissionPolicy: LifeToolsPermissionPolicy()
)
```

Info.plist keys (iOS 17+, plus the old ones for iOS 15–16):

- Calendar: `NSCalendarsFullAccessUsageDescription`, `NSCalendarsUsageDescription`
- Reminders: `NSRemindersFullAccessUsageDescription`, `NSRemindersUsageDescription`

Behavior:

- Both tools join the on-demand group `life`: one line in the system prompt until the model calls `load_tools`.
- System permission is requested on first use, never at launch. Full access is required; write-only calendar
  access cannot read back the app's own events, so it is not used. Denied access fails fast with a "go to
  Settings" message and is not re-requested.
- Safety per op: list / search / get / free_slots are `.safe`, create / update / complete are `.moderate`,
  delete and a missing / unknown op are `.sensitive`. `toolMutationPolicy = .readOnly` blocks every write.
- `LifeToolsPermissionPolicy` puts read ops behind the `appagent.life.read` permission card (once / session /
  always). If the host already has a policy, call `LifeTools.requiredPermission(toolName:arguments:)` from it.
- Recurring events: search returns each occurrence with `occurrence_start`; update / delete require
  `span: this | future`, so a one-off change cannot silently rewrite the series.
- Results start with the current time and time zone; times are ISO 8601 with offset, plus the weekday.
  Search is capped at one year and 200 items. Delete results carry the old fields so the model can recreate.
- Location reminders use WGS84 coordinates. Map hosts convert from their own coordinate system first.

## Built-In Tools

The SDK includes tools for clarification, memory, todos, logical file resources, progressive skills, text-to-speech, delegation, unified session discovery, clipboard, haptics, screenshots, app actions/navigation/state, and web search.

Host app tools such as app actions and app state require provider implementations supplied by the host app.

### Web search

The built-in `web_search(query:limit:)` uses the turn’s current model and endpoint.
A host can register `WebSearchTool(provider:)` to replace it or put `web_search`
in `disabledBuiltInTools` to disable it. This is independent of `web_fetch`, which
reads a known public URL. No search library or separate API key is required.

A tool call makes a separate, billable streaming request with the public query
and a short search instruction. It omits the host state, conversation history
and local tools. Only send public terms. The selected model and endpoint must
support the corresponding hosted feature.

| API protocol | Hosted search | Evidence |
| --- | --- | --- |
| OpenAI Responses | `web_search`, low search context | Completed search and URL citations from the stream or final output |
| Claude Messages | `web_search_20250305`, one use | Search result block and web citations |
| Chat Completions | `web_search_options` on search-capable models | URL citations on the selected answer |

Native output includes an untrusted `summary`, up to `limit` public sources in
`results` (title and URL), `count`, `query` and optional search token `usage`.
Link the supporting sources in the answer. Verify validity dates separately.
A host-supplied backend keeps its original title, URL and snippet format.
An unsupported endpoint, missing evidence, incomplete stream or server tool error
returns a tool error. No request is forwarded to a different endpoint.
Normal model requests do not opt into hosted search implicitly.

### Local skills

Provide a directory of `SKILL.md` packages through `try AIAgent.default.configure(skillsManager: manager)`.
The `description` in frontmatter describes when a skill applies. A normal request
carries a compact index of model-invocable skills (up to 4 KiB). The model can
load a matching name directly or use `catalog` and `list` to browse further.
Read a single reference with `skill(op: "load", name: ..., file_path: ...)`.

A skill with `listed-in-request-index: false` skips the automatic index. Its
invocation settings and access checks stay in effect. It remains discoverable via
`catalog` and `list` when model-invocable. A short host prompt can point to its
name when the task calls for it.

By default the next turn keeps the full linked files and a reload hint for
the skill body. Set `profile.executionPolicy.defersHistoricalSkillReferences = true`
before starting the session to also replace earlier successful `references/`
loads with short reload hints in the model input. The current turn, saved history,
other linked resources, errors and tool availability are unchanged.

Repeated loads still check permissions and current resource contents. When the same successful skill result is already present in the active turn's model context, the next provider request can replace a duplicate body with a short reference. Full results remain in history. A changed resource, a failed read, or removal of the original during context compression requires a fresh result.

The UIKit composer sends the draft and attachments directly. The model chooses
whether to load a skill for the request.

Hosts that provide their own skill picker can list choices with
`await session.userInvocableSkills()` and pass the selected name to
`session.sendMessage("Summarize these notes", skillName: "summarize")`.
The first request and any tool continuations in that turn receive the instructions
as user-role context. An unavailable selection ends the turn with an error before
the model request.

Both invocation modes default to enabled. Set `disable-model-invocation: true`
for manual workflows or `user-invocable: false` for automatically selected
background knowledge. Tool calls made while following a skill use session permissions.
