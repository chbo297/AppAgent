# Host inspection examples

Normal host inspection needs no `scope` parameter or additional model call:

```json
{"op":"ui_hierarchy"}
{"op":"ui_hierarchy","detail":"full"}
{"op":"class_list","filter":"Checkout"}
```

These `app_runtime_inspect` calls exclude AppAgent-owned targets. `full` only
increases detail. Use the returned `W<n>:` handles for subsequent view calls;
the handle is not a filtered-window index.

Only when the user asks to inspect the SDK, request a wider scope:

```json
{"op":"ui_hierarchy","scope":"appagent"}
{"op":"ui_hierarchy","scope":"all"}
```

The tool asks for approval through `.appAgentInspection`. Permission lasts for
the current turn, with separate read and mutation decisions. No responder means
denial. SDK approval does not override read-only mode or operation authorization.

## Screenshot artifacts

`screenshot` returns an inline JPEG by default, with no SDK approval for any scope.
For `target: "app"` (default), scope selects a window/view, not a pixel boundary.
Mixed App/SDK views, blur and backdrop pixels are allowed. With `save_as_file: true`,
the PNG is saved in the existing target-based directory:

| Scope | Directory under the app's Documents |
|---|---|
| `host` (default) | `AppAgentScreenshots` |
| `appagent` or `all` | `AppAgent/diagnostics/screenshots` |

SDK/all artifacts remain protected from later host-only `file` calls on
`host://` resources. The normal `AppAgent/files` workspace and host screenshots remain usable.
Saving a screenshot is a mutation; an inline screenshot is a read.

`target: "workspace"` captures this session's visible workspace; `target: "screen"`
composes visible windows in the bound active scene. Neither composite target saves
files. Screenshot cancellation, scene selection, dimensions/encoding and storage
checks remain; special restrictions use the host's explicit `toolExecutionGate`.
This exception does not widen runtime inspection, hotfix or file permissions.

See [Tools](Tools.md#host-inspection-boundary) for scene binding, custom provider
responsibilities, storage restrictions and the in-process boundary limitations.
