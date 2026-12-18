# In-app suggestions

A host can show a short, actionable message anchored to the existing input bar. The host chooses when to offer it, whether to persist it, and what a tap does.

- Use `AIAgent.chooseSuggestion(facts:)` only for a choice between eligible options. Supply approved, bounded, anonymous descriptions. The result is a zero-based index or nil. A single provider request has no session, tool list, memory, or implicit host context. Discard late results and revalidate before showing the suggestion.
- Check `AgentUI.canShowSuggestion`, then call `showSuggestion(_:symbol:action:onOpen:onClose:)`. A false return means the bubble was not shown. The host calls `dismissSuggestion()` on timeout or context loss. A passive touch observer can exclude the suggestion using `containsSuggestionTouch(_:)`. Hide the accessory when the anchor moves.
- Append the displayed `AppInboxMessage` to an `AppInbox` with a file scoped to the current account. Reuse that ID when marking a message read. The inbox accepts other in-app messages too. It keeps the newest 100 by default and never schedules a notification. Actions, targets and parameters are opaque host data. Only dispatch actions from the host allowlist after checking the current account and state.

Scheduled reminders continue to use `AppReminderStore`. A host may combine both collections in one screen without copying a reminder into the inbox.
