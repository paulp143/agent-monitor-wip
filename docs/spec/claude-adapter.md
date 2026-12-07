# Claude Code adapter (Core)

The Claude Code adapter maps the stream-json I/O of `claude` (2.1.318 is the recorded version) to the protocol-neutral
`AgentEvent`s of `docs/spec/event-model.md`. Everything is in `Core/Claude/`; the protocol-neutral parts it feeds are in
`Core/Events` and `Core/Session`, which do not change.

Recordings: `Tests/Fixtures/claude/*.ndjson` (14 redacted scenarios, see `docs/research/s0-findings.md`). The argv and
the line shapes are in `docs/spec/cli-interfaces.md`.

## Components

| Type | File | Role |
|---|---|---|
| `ClaudeEventMapper` | `Core/Claude/ClaudeEventMapper.swift` | Pure: one stdout line to `[AgentEvent]`, one stderr line to `.stderr`. Tracks pending requests and the interrupt flag. |
| `ClaudeInput` | `Core/Claude/ClaudeInput.swift` | Encodes one stdin line: user message, control response (allow, deny, answer), interrupt. |
| `ClaudeToolEdits` | `Core/Claude/ClaudeToolEdits.swift` | `FileEdit`s of a tool call (Edit only, see OPEN-1). |
| `ClaudeToolDetails` | `Core/Claude/ClaudeToolDetails.swift` | Chooses `ToolResult.details`. |
| `ClaudeLaunch` | `Core/Claude/ClaudeLaunch.swift` | Argv and launch configuration (OPEN-7). `--model <alias>` is added when a model is set (S6). |
| `ClaudeModel` | `Core/Claude/ClaudeModel.swift` | The offered aliases `opus`, `sonnet`, `haiku` (S6). |
| `ClaudeSession` | `Core/Claude/ClaudeSession.swift` | Wraps a launched `ChildProcess`: sole reader of both streams, serial writer of stdin, fan-out of events, host events. |
| `Broadcast` | `Core/Support/Broadcast.swift` | Fan-out of the session's events to any number of subscribers. |

`ClaudeSession` keeps all mapper state and the in-flight set under one lock. No `await` happens while the lock is held.

## Mapping

Every `unknown` event is `.unknown(UnknownEvent(agentKind: .claude, type:, raw:))`. The table writes `unknown(type:, raw:)`
for short. `type` is `"type"` or `"type/subtype"`, or `"assistant/<block type>"` and `"user/<block type>"` for an
unmapped content block.

| Claude line (stdout) | AgentEvent |
|---|---|
| `system/init` | `sessionInfo` (`session_id`, `model`, `cwd`, `tools`, `permissionMode`, `claude_code_version`). Once per turn; applying it twice is harmless. |
| `system/<other>`, `stream_event`, `control_response` | `unknown` |
| `assistant`, block `text` | `assistantText(text, messageId, parentToolCallId)` |
| `assistant`, block `thinking` | `thinking(text)`; the text is `""` in the recordings |
| `assistant`, block `tool_use` | `toolCall(id, name, input, edits)`; the id maps to the name for `details` |
| `assistant`, other block | `unknown` |
| `assistant` with top-level `error` | the text events, then `agentError(message: joined text, code: error)` |
| `user`, block `tool_result` | `toolResult(toolCallId, content, isError, details)`; removes a pending request with that tool call id |
| `user`, block `text` (stdout) | `userMessage(text, isSynthetic: true)`, e.g. `[Request interrupted by user]` |
| `user` with string content (the replayed `/model` switch, S8, T0) | `unknown(type: "user")` |
| `control_request`, `can_use_tool`, `tool_name == "AskUserQuestion"`, `questions` parse | `question(UserQuestion)` |
| `control_request`, `can_use_tool`, other tools, or `questions` do not parse | `permissionRequest(...)` (never stalls Claude) |
| `control_request`, other subtype, or no `tool_name` | `unknown` (OPEN-2) |
| `can_use_tool` with a request id seen before in this session | `unknown` and `hostNotice(host.duplicateRequestId)`. The first request stays pending; nothing is answered (B5) |
| `rate_limit_event` with string `rate_limit_info.status` | `rateLimit(status, limitType, resetsAt, windows, isUsingOverage)`. `resetsAt` is epoch seconds (T0, S8); `windows` from `unifiedWindows`, sorted by key, unknown keys kept |
| `rate_limit_event` without a string status | `unknown` (no status is invented) |
| `result` with boolean `is_error` | `turnEnded`, see Turn outcome. A `result` without `is_error` is `unknown` |
| unknown `type` | `unknown` with the complete raw object |
| not a JSON object (or not JSON) | `unknown(type: nil, raw: .string(text))` |
| truncated line (`isTruncated`) | `agentError(code: "claude.truncatedLine")` and `unknown(type: nil, raw: .string(first 65536 bytes, lossy))`. Never parsed. |
| stderr line | `stderr(StderrLine(text, isTruncated))`, never parsed |

`ToolResult.details` keeps the `tool_use_result` object for Edit, MultiEdit, Write, AskUserQuestion and Bash. It is
`nil` for Read and all other tools, and for a string `tool_use_result` (an error copy of the content). Details are
attached only if the line holds exactly one `tool_result` block.

`FileEdit`: Edit only, as `FileEdit(path: file_path, [TextReplacement(old_string, new_string)])`. Write and MultiEdit give
`[]` (OPEN-1). The Write input is recorded (`file_path`, `content`; `file_write.ndjson`). Claude 2.1.318 did not offer
MultiEdit: the `file_multiedit` scenario got an Edit request instead, so there is no MultiEdit recording.

`TurnEnd` fields are copied from the result: `subtype`, `stop_reason`, `terminal_reason`, `result` (as `resultText`,
absent in cancel), `errors` (only if every element is a string, OPEN-6), `total_cost_usd`, `duration_ms`,
`duration_api_ms`, `num_turns`, `usage` (`input_tokens`, `output_tokens`, `cache_read_input_tokens`,
`cache_creation_input_tokens`, `output_tokens_details.thinking_tokens`) and `session_id`.

## Stdin

`ClaudeInput.line()` produces one compact JSON object without a newline. The shapes are equal to the recorded `in` lines
after parsing (`ClaudeInputTests`):

- user message: `{"type":"user","message":{"role":"user","content":[{"type":"text","text":…}]}}`
- allow: `{"type":"control_response","response":{"subtype":"success","request_id":ID,"response":{"behavior":"allow","updatedInput":INPUT}}}`. `INPUT` is the override, or the original input.
- deny: the same with `"behavior":"deny","message":MSG`.
- answer: allow, where `updatedInput` is the original input plus `"answers": {question text: label}`.
- interrupt: `{"type":"control_request","request_id":ID,"request":{"subtype":"interrupt"}}`. The session uses `amw-int-<n>` as ID.
- set_model (S8, T0 check 3): `{"type":"control_request","request_id":ID,"request":{"subtype":"set_model","model":ALIAS}}`. The session uses `amw-model-<n>`. The reply is `{"type":"control_response","response":{"subtype":"success","request_id":ID,"response":{"model":"claude-sonnet-5-5"}}}`. `ClaudeSession.setModel` returns the reported model; without a reply within 10 s, or on an error reply, it throws `modelSwitchFailed`. The store logs `modelChanged` only after the reply.

## Prompt file and skills (S8)

- The argv adds `--append-system-prompt-file <root>/launch/<uuid>.md` after `--permission-mode default` and before `--model` when a session uses project instructions (D16). The file is written by the app; the CLI reads it on every launch of that session, and on resume it keeps the text of the first request (`--system-prompt-snapshot`, T0 check 7).
- The CLI loads no skills (`--disable-slash-commands`, T0 check 6: `/name` is plain text). Sylvr expands a passing skill itself (`SkillExpander`): the prompt is a fixed preface and the skill body with `$ARGUMENTS` replaced. Nothing else is run.
- The project CLAUDE.md still loads under `--setting-sources user` (T0 check 2).
- Model switch: `set_model` on the live process (mechanism A, T0 check 3 passed). Mechanism B (`--resume --model`, T0 check 4) was verified but is not used.

## Permission flow

1. A `can_use_tool` request is stored as pending (`ClaudePendingRequest`: id, kind, tool call id, input). It is emitted as
   `permissionRequest` or `question`. A repeated id keeps the first entry.
2. `respond(to:with:decidedBy:ruleId:ruleSummary:)` (internal since S7) checks, under the lock: the id is pending and not already in flight, a
   `.answer` fits a question, and an `updatedInput` is an object. Otherwise it throws `requestNotPending` or
   `decisionDoesNotFit` and writes nothing. The id is marked in flight, and the line is queued in the same step.
3. The sender writes the line. On success the in-flight mark is removed, the pending request is removed, and
   `requestResolved(outcome: allowed | denied | answered, decidedBy, message, answers, ruleId)` is published. If a
   `tool_result` or a `result` already removed the request, nothing is published. On failure the in-flight mark is removed
   and the request stays pending, so a retry is possible.
   S7: `autoAllow(_:rule:)` (the D15 auto-allow, only from `SessionStore`) is the allow with the original input and
   `decidedBy: autoRule`, `ruleId` and `ruleSummary` set. A question id throws `decisionDoesNotFit` and writes nothing.
   The user's card actions are the only other callers of `respond`; see `auto-rules.md`.
4. A `tool_result` for the pending tool call, and a `result`, remove the pending entry silently.
5. stdin stays open while a request is pending. Only `stop(_:)` closes it.
6. When the process exits, after both output streams are read to the end, every pending request is published as
   `requestResolved(outcome: cancelled, decidedBy: app, message: "process exited")`. Then `processExited`, then all streams
   finish. A later `respond` throws (`requestNotPending` or `stdinClosed`).

## Turn outcome

- `is_error == false`: `completed`.
- `is_error == true` and the interrupt flag is set: `interrupted`. A user cancel is a turn end, not an error (D12).
- `is_error == true` otherwise: `failed`. `subtype` is copied and never decides the outcome (`error_model` has `subtype: success`).
- The flag is set by `interrupt()` before the interrupt line is queued, and by `stop(_:)` before the child is signalled.
  It is cleared by every `result` and by `send(prompt:)`.
- Accepted gap: an interrupt followed by `send(prompt:)` before the interrupted `result` arrives reports that result as
  `failed`. S5 sends prompts only while idle.

## Session order

- `processStarted` is the first event. `processExited` is the last one, then the streams finish.
- stdout order is kept. The order of stdout and stderr lines relative to each other is not guaranteed.
- `userMessage` is published before its write. A failed write adds `hostNotice(code: "host.stdinWriteFailed")`.
- A write that does not return within 10 s adds `hostNotice(code: "host.stdinWriteTimedOut")` once, and the session stops
  itself with the stall policy. The write keeps its real outcome, so no line can arrive after the stop (B4).
- `send`, `respond` and `interrupt` are queued and written one after another by one sender task. Calls made before
  `start()` wait until the session runs.
- `stop(_:)` calls `start()` if the session was not started, so that the process is reaped and reported.
- stderr is read for the whole process lifetime, also without subscribers.

## Model (S6)

- The model is chosen per session in the new-session sheet: absent (CLI default), `opus`, `sonnet` or `haiku`. These are
  CLI aliases, not pinned model ids. No free text reaches the argv (D13).
- With a model, the argv is the S5 argv with `--model <alias>` inserted before `--resume` or `--session-id`. Without a
  model the argv is unchanged.
- The model is passed on every launch, including `--resume`, so a resumed session keeps its model. Verified (S6 OPEN-5,
  2026-12-07): `claude --resume <id>` without `--model` does not keep the model of the session. A session started with
  `--model sonnet` resumed without `--model` answered with `claude-haiku-5-5`, the CLI default. So the model must be
  passed on every launch, as the app does. CLI version: not recorded in this run (`claude --version` is missing;
  add it when known).
- A stored value this version does not know starts without `--model`, and `host.unknownModel` is published once per
  store instance (not logged). The `model` in `system/init` is informational only.

## Claude path (S1)

- The launcher reads the claude path on every launch: the Debug argument `--claude-path` wins, then `app-settings.json`,
  then the search (`ExecutableLocator`). A change in the settings applies to the next session, without a restart.
- A path typed in the settings is trimmed and must be an absolute, executable regular file (`validateConfiguredPath`).
  Symlinks are not resolved, so CLI updates take effect.

## Open points

Decisions and assumptions. Each is either decided or safe to build with the default shown.

1. **Write and MultiEdit input shapes** (decided): Edit only. Write's input is recorded (`file_path`, `content`). MultiEdit
   is not offered by Claude 2.1.318, so its input shape stays unknown until a version offers it.
2. **Other `control_request` subtypes** (hooks, MCP): none recorded. Default: `unknown`. Claude may wait for an answer. Needs a recording.
3. **Interrupt while a request is pending or a tool runs**: only recorded during streamed text. Default: no special handling; the sweep in the permission flow covers it.
4. **`rateLimit.resetsAt` unit** (seconds or milliseconds): the recordings redact it. Default: `nil`.
5. **multiSelect answer format**: only single-select answers are recorded. Default: the single-select shape.
6. **`result.errors` shape in other errors**: only the cancel recording has it (a string array). Default: copied only as a string array.
7. **Launch argv** (decided): the isolation flags, permissions through `--permission-prompt-tool stdio`, no bypass or budget flag. See `docs/spec/cli-interfaces.md`.
   **Assumption, checked only manually:** `can_use_tool` arrives on stdout with this argv. The recordings prove it only with `--permission-mode manual`. A real run with the exact argv and a prompt that needs permission must show a `control_request/can_use_tool` line. If not, the argv decision must be revisited.
8. **`initialize` control request**: not sent. The recordings got `can_use_tool` without it.
9. **Timeout of a pending `can_use_tool`**: not observed. Default: no host timeout.
10. **`docs/spec/cli-interfaces.md`**: created in S4 from `docs/research/s0-findings.md`.
