# Event model and session status

Protocol-neutral model of the events of one agent session, the record format of the session log (D6), and the status machine (D3, D5, D12). Core only; the Claude mapping lives in S4.

Source of the types: `Core/JSON`, `Core/Events`, `Core/Session`, `Core/Persistence`.

## JSON values

`JSONValue` is the only JSON type in Core. It has no `Any` and no `NSNumber`: integers and doubles are separate cases, and booleans are never integers. Variable parts of events (tool input and output, details, raw objects) are `JSONValue`.

The kind of a number follows its value, not its spelling. A number that `Int64` accepts decodes as `.integer`, so `1.0`, `1e3` and `-0.0` become `.integer`. An integer above `Int64.max` decodes as `.double`. `0.25` stays `.double`.

## Session log format

One record is one line in `<session-id>.jsonl` (D6):

```json
{"event":{"data":{…},"kind":"turnEnded"},"ts":"2026-12-04T10:15:30.250Z","v":1}
```

- `v`: format version, currently `1`.
- `ts`: receive time in the app, ISO 8601 UTC with milliseconds.
- `event`: `{"kind": …, "data": {…}}`. Keys are sorted.
- A line never contains a `0x0A` byte. `EventLogCoding.encodeLine` throws if it would.
- All `Date` values go through `PersistenceCoding`. Never write a second encoder.

### Decoding never loses data

- An unknown `kind`, a missing `data`, or a payload that does not decode becomes `.unknown(UnknownEvent)`. Its `raw` is the complete event object.
- An `.unknown` event is written back with kind `"unknown"` and keeps its original kind in `UnknownEvent.type`. Records are append-only and are never rewritten; a future reader upgrades from `type` and `raw`.
- A record without `v`, `ts`, or an `event` object throws.
- A `v` above the current version is decoded best effort.

## Event kinds

| kind | payload | origin |
|---|---|---|
| `sessionInfo` | `SessionInfo` | agent, once per turn |
| `userMessage` | `UserMessage` (`isSynthetic`, optional `skill`: `SkillUse { name, arguments }`, S8, optional `control`: `ControlOrigin { callerSession }`, D17) | user, the CLI (synthetic), or the control channel (`control` set) |
| `assistantText` | `AssistantText` | agent |
| `thinking` | `Thinking` (text may be empty) | agent |
| `toolCall` | `ToolCall` (with `edits`) | agent |
| `toolResult` | `ToolResult` | agent |
| `plan` | `Plan` (full snapshot, replaces the previous one) | agent (D9) |
| `permissionRequest` | `PermissionRequest` | agent, needs the user |
| `question` | `UserQuestion` | agent, needs the user |
| `requestResolved` | `RequestResolution` | host (user, auto rule, or app) |
| `turnEnded` | `TurnEnd` (`outcome`: completed, failed, interrupted) | agent |
| `agentError` | `AgentError` | agent |
| `rateLimit` | `RateLimitStatus` (`status`, `limitType`, `resetsAt`, `windows`, `isUsingOverage`; S8) | agent |
| `stderr` | `StderrLine` | process |
| `processStarted` | `ProcessStart` | host |
| `stopRequested` | `{}` | host |
| `processExited` | `ProcessExit` | host |
| `launchFailed` | `LaunchFailure` | host |
| `modelChanged` | `ModelChange` (`from`: alias or absent for the CLI default, `to`: alias; S8) | host |
| `unknown` | `UnknownEvent` | adapter or decoder |

Host events are part of the log, so the log is a complete transcript.

## Status

`SessionStatus` is derived by a pure, total reducer, `SessionState`. It accepts every event in every order.

| status | meaning |
|---|---|
| `starting` | process launched, nothing received yet |
| `running` | a turn is in progress |
| `idle` | alive and waiting for input, the user has acknowledged |
| `stopping` | the app requested a stop |
| `stopped` | no process; resumable through the CLI session id (D5) |
| `needsYou(reason)` | `permission`, `question`, `turnEnded`, `crashed`, or `error` (D3) |

Derivation, in this order:

1. Process not running: `crashed` gives `needsYou(crashed)`, `error` gives `needsYou(error)`, otherwise `stopped`.
2. Stopping: `stopping`.
3. Pending requests: `needsYou(question)` if the first one is a question, otherwise `needsYou(permission)`.
4. `error`: `needsYou(error)`. `turnEnded`: `needsYou(turnEnded)`.
5. Turn active: `running`.
6. Launching: `starting`.
7. Otherwise: `idle`.

Transitions:

| event | effect |
|---|---|
| `processStarted` | launching; clears attention, pending requests and the turn |
| `sessionInfo` | sets the CLI session id when present; launching becomes alive |
| `userMessage` (not synthetic) | alive, turn active; clears `turnEnded` and `error` |
| `assistantText`, `thinking`, `toolCall`, `plan` | alive, turn active; clears `turnEnded` (`error` stays) |
| `toolResult` | as above; also removes the pending request with the same tool call id |
| `permissionRequest`, `question` | alive, turn active; adds the request (a repeated id is ignored) |
| `requestResolved` | removes the request with that id |
| `requestResolved` with `decidedBy: autoRule` | as above; `ruleId` and `ruleSummary` (S7) say which rule allowed it, the summary is data only and stays after the rule is deleted |
| `turnEnded` | turn inactive; pending requests cleared; `failed` gives `error`; other outcomes give `turnEnded`, but do not replace an existing `error` |
| `agentError` | `error` (unless the process is not running) |
| `stopRequested` | stopping (unless the process is not running) |
| `processExited` | not running; `crashed` if the exit was not requested, otherwise cleared |
| `launchFailed` | not running; `error` |
| `modelChanged`, `rateLimit`, `stderr`, `unknown` | no effect |

Events after `processExited` change nothing, except that `sessionInfo` may still set the CLI session id.

`acknowledge()` (the user opens the chat, D12): if no request is pending, `turnEnded`, `error` and `crashed` are cleared. Pending permissions and questions stay until they are answered. A cancel triggered by the user is a `turnEnded`, not an `error`.

A user message also clears `error`. An `error` that was set before a normal turn end (`completed` or `interrupted`) therefore stays until `acknowledge()` or a new user message.

Restored sessions (D5): `SessionState.restored` maps every status to `stopped`, except `needsYou(crashed)` and `needsYou(error)`, which are kept.

## Evolution rules

- New fields are added only as optionals. Old records must still decode.
- A renamed property keeps its old key through explicit `CodingKeys`.
- New kinds are additive. Old readers decode them as `unknown`.
- `v` and `formatVersion` change only for an incompatible change of meaning.

## Boundary between S2 and S4

| S2 (this model) | S4 (Claude adapter, see [claude-adapter.md](claude-adapter.md)) |
|---|---|
| all payloads, `AgentEvent` and its coding, record and line format, the reducer, metadata, contract tests for field sources | parsing `ProcessLine` into `JSONValue` once, mapping to `[AgentEvent]`, deriving `FileEdit` from Edit only (Write and MultiEdit: none until recorded), `AskUserQuestion` to `question`, `TurnOutcome` from `is_error` and the interrupt the app sent, choosing `ToolResult.details`, unmapped Claude types to `unknown`, the stdin encoder |

S2 has no knowledge of `control_request`.

## Open for agy (not guessed)

- Mapping of ACP `tool_call` and `tool_call_update`, and whether a separate update event is needed.
- Whether `ToolCall.name` comes from `kind` or `title`.
- Whether ACP `diff.oldText` is a whole file or a fragment.
- The mapping of `PermissionOptionKind`.
- Status spelling in `plan`.
- Merging of `agent_message_chunk` into `AssistantText`. This is an adapter task.

## Privacy

The session log (D6) contains prompts and tool output. Files must be created with mode 0600. That belongs to the storage step (after S2), not to this model. The storage rules (directories and files, lock, redaction, restore) are in [storage.md](storage.md).
