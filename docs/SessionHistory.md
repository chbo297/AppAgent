# Session history and recoverable Trash

AppAgent keeps conversation history separate from general-purpose file access.
`prepareInitialSession()` checks cancellation after waits and before first-session publication/selection; cancellation does not cancel other queued lifecycle work or roll back already committed storage/history changes.
`session` provides `search`, `list`, `read`, `create`, `switch`, `rename`, `archive`,
`list_archived`, `restore_archived` and `merge`, plus `models`, `set_model` and `chat_panel`.

## Chat panel（op='chat_panel'）

Each session stores how far its chat panel opens: `collapsed` (only the input bar), `half` or `full`
(`AISession.chatPanel`, persisted with the session). `op='chat_panel'` sets it (safety level: moderate);
the UI applies it when that session is on screen and writes back where the user leaves the panel.
The input bar itself (ball or expanded) belongs to `AgentUI.displayState`, not the session; hiding UI is independent of this mode. The workspace has its own
`workspace` tool (see `docs/Workspace.md`).

## Archive and restore

`archive` moves a session into recoverable Trash. Trash is not automatically emptied.

Example arguments to `session`:

```json
{"op": "archive", "session_id": "<idle-session-id>"}
```

```json
{
  "op": "list_archived"
}
```

```json
{
  "op": "restore_archived",
  "session_id": "<archived-session-id>"
}
```

Running, streaming and unfinished sessions cannot be archived. A tool cannot
archive the session executing it. `clear` is disabled; create a new session or
archive the old one instead.

The sidebar's “移入废纸篓” action follows the same recoverable lifecycle. The
“废纸篓” screen offers restore and permanent deletion. Permanent deletion is
human-only and requires a separate second confirmation; there is no model-facing
purge operation or parameter.

File storage commits a confirmed permanent deletion by renaming the snapshot to a
purge marker. The marker retains pending status until both the snapshot payload
and the independent files delivered in replies are removed. The next active or
Trash listing retries unfinished cleanup. The empty marker blocks stale saves.
Previously completed empty markers carry no pending-file status.

Restoring or permanently deleting one file-backed archive reads its JSON by ID.
File storage checks ownership and moves the file in the same transaction.
Listing Trash still enumerates the archive, and custom stores can use the full listing path.

Storage must succeed before the UI removes a session or switches away from it.
Failures leave the history available and show an error. Dismissed dialogs,
duplicate confirmations and stale callbacks cannot authorize another deletion.

## Revisit a saved image

Use `session(op: "read_image")` to list the current conversation’s image IDs, names and turns.
Pass `attachment_id` for an upload or `screenshot_id` for a historical screenshot.
Screenshots are listed with their capture time. For the current screen, run `screenshot` again.
The original message owns the bytes across model
switches and session restoration. Rereads store only the ID in history. The executor sends the
requested image to the current turn using the selected provider’s image format.

Set `profile.executionPolicy.defersHistoricalScreenshots = true` before creating a pilot session.
In the Demo, launch with `-historical-screenshot-pilot` and start a new session. The previous
behavior remains the default. The pilot sends references for earlier screenshot results and
includes captures from the active turn. Use “查看 <screenshot_id>” with the returned ID or
start a request with “上一张截图” to include the selected image in the first model request.
The current session tool and host policy must allow the read. Plain-text models receive a notice.

## Merge without a model call

```json
{
  "op": "merge",
  "source_session_ids": ["<first-id>", "<second-id>"],
  "title": "Combined discussion"
}
```

Merge requires at least two distinct owned, idle source sessions and creates a
new session in the requested source order. The source sessions remain unchanged.
The executing session cannot be a source.

Message, turn and tool-call identities are remapped while preserving tool-result
pairing, images, arguments, error flags, content blocks and turn records. This is
a history copy, not a summary: merging makes no model call. The new session uses
the current agent's identity and model policy.

`read` supports message pagination and UTF-8 byte fragments for an oversized
message. Follow the returned continuation fields rather than treating a partial
response as the complete history.

## Authorization and repository protection

Recoverable archive and restore are routine operations. They respect read-only
policy and host authorization. Permanent deletion remains a manual Trash action.

`FileSessionStorage` automatically registers both default and custom repository
locations for protection. Generic file, sandbox, download, screenshot and skill
writers cannot modify the repository or Trash, or replace an ancestor containing
them. Use the dedicated session lifecycle APIs instead.

Custom `SessionStorage` implementations must implement the recoverable lifecycle
methods to support Trash. Otherwise these operations fail as unsupported; the
SDK never falls back to destructive legacy deletion.

This is an SDK tool boundary, not an in-process security sandbox. Path protection
does not track copied data or hard links and cannot prevent another thread from
replacing a file between validation and I/O.

## Snapshot recovery

Only the stored `ownerAgentID` identifies a session's owner.
Snapshot format 2 spans compatible SDK releases. Keep the same version for
optional fields with safe defaults, such as the workspace toggle position.
An older file missing the field must still open, accept edits and save.
An older writer may drop unknown fields when saving. If that would lose
essential data, or a key, type or meaning changes incompatibly, bump
`SessionSnapshot.currentFormatVersion`. Keep the identity and date fields readable.

`RecoveryState` is derived on load and never stored. A `complete` session is
writable. A `partialWorkspace` session can preview readable workspace data.
A `chatOnly` session can show recognizable messages when its version is missing,
invalid or unsupported, or its conversation was only partly decoded.
Both recovery modes protect the original file. Before writing or archiving, file storage
also checks the destination on disk, covering saves from a stale writable session.
Restoring from Trash moves the original bytes unchanged.

The sidebar and `session` tool report read-only history and automatic saves
leave the original file intact. Open a new session to resume model interaction.

## Trash benchmark

Run the local fixture in separate test processes for `listing` and `by-id`.
`listing` uses the full-list compatibility path. Both modes use the same file
storage and synthetic archives, with 25 timed samples per size and operation.
File setup is outside the timed sections, and attachment removal is disabled
in the fixture. Peak RSS covers the XCTest process.

```sh
APPAGENT_TRASH_BENCHMARK=listing swift test --filter SessionTrashPerformanceTests
APPAGENT_TRASH_BENCHMARK=by-id swift test --skip-build --filter SessionTrashPerformanceTests
```
