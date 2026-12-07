# CLI interfaces

The command lines and line formats of the agent CLIs that the app hosts. Source: the S0 verification in
`docs/research/s0-findings.md` (raw captures are not committed). The Claude mapping is in `docs/spec/claude-adapter.md`.

## Sylvr control CLI (`Sylvr ctl`, D17)

The app's own command line for agents. It talks to the running app over the control socket. The full contract is in
[agent-control.md](agent-control.md).

Location: `/Applications/Sylvr.app/Contents/MacOS/Sylvr ctl …`. An optional symlink for shorter calls:
`ln -s /Applications/Sylvr.app/Contents/MacOS/Sylvr ~/.local/bin/sylvr` (the app installs nothing itself). The name
`sylvr` is on the blocklist, so every call from a hosted agent asks (R15).

```
Sylvr ctl [--data-root <path>]   (Debug builds only)
  list
  start <project-dir> [--name <name>] [--model opus|sonnet|haiku]
  read  <session-id> [--tail <1…1000>] [--all]
  send  <session-id> [--] (<text> | -) "-" reads the text from stdin; after "--" every word is text
  help
```

- stdout holds exactly one JSON envelope line, except `help`, which prints the usage text.
- `read` returns the conversation by default, assistant text included; `--all` adds thinking and stderr.
- A usage error prints the usage to stderr and a `badRequest` envelope to stdout, with exit 2.
- Exit 1 with `timeout` on `start` does not mean the session was not created. Run `list` before you start again.
- Exit codes: 0 ok, 1 internal or timeout, 2 invalid request, 3 app not running, 4 unknown session, 5 busy or not
  resumable, 6 refused by policy.

Example:

```bash
/Applications/Sylvr.app/Contents/MacOS/Sylvr ctl list
/Applications/Sylvr.app/Contents/MacOS/Sylvr ctl send 3f0c0e4a-0000-4000-8000-000000000001 -- "Run the tests and report."
/Applications/Sylvr.app/Contents/MacOS/Sylvr ctl read 3f0c0e4a-0000-4000-8000-000000000001 --tail 20
```

The full path is written out on purpose. The blocklist (R15) matches the executable by its name, and a shell variable
such as `$SYLVR` hides the name from it.

## Claude Code

Recorded with claude 2.1.318 (Claude Code), model `claude-haiku-5-5`.

### Argv (S4, OPEN-7)

`ClaudeLaunch.arguments` produces, in this order (after the executable):

```
-p --input-format stream-json --output-format stream-json --verbose
--setting-sources user --strict-mcp-config --disable-slash-commands
--permission-prompts host --permission-prompt-tool stdio --permission-mode default
[--model M]
[--resume Y | --session-id X]
```

- `--setting-sources user` (H1 option A, D13): project and local settings are not loaded, so a repository cannot grant
  permissions, add hooks or inject env. `--strict-mcp-config` and `--disable-slash-commands` isolate the run further
  (S0 P-C4 and the realcfg comparison: the same tool results, no MCP servers, no slash commands).
- `--permission-prompt-tool stdio` forwards permission requests to the host on stdout (P-C1, addendum).
  `--permission-prompts host` alone makes Claude reject (addendum).
- `--resume` and `--session-id` are exclusive. `--resume` wins (resume_2).
- `--permission-mode default` is passed explicitly (D13). Not used: bypass modes, `--dangerously-skip-permissions`, `--bare`, `--max-budget-usd`.
- Open: a real run with this exact argv must show a `control_request/can_use_tool` line (manual check, S4).

The working directory is the canonical project path (D10). The environment is the final child environment.

### stdin (one JSON object per line)

- User prompt: `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"…"}]}}`
- Control response to `can_use_tool`:
  `{"type":"control_response","response":{"subtype":"success","request_id":"…","response":{"behavior":"allow","updatedInput":{…}}}}`.
  `deny` carries `"behavior":"deny","message":"…"`. `AskUserQuestion` is answered with `updatedInput` that holds
  `"answers": {"<question>": "<label>"}` next to the original `questions` (ask_user).
- Interrupt: `{"type":"control_request","request_id":"…","request":{"subtype":"interrupt"}}` (cancel). Claude answers with
  a `control_response` and ends the turn with a `result` (`error_during_execution`, `is_error: true`).
- stdin stays open while an approval is awaited. Closing it aborts the prompt with `Stream closed` (P-C2).

### stdout (one JSON object per line)

Top-level types per recording (S0): `system/init`, `system/status`, `system/thinking_tokens`, `stream_event`,
`assistant`, `user`, `control_request/can_use_tool`, `control_response`, `rate_limit_event`, `result/success`,
`result/error_during_execution`.

- `system/init`: `session_id`, `model`, `cwd`, `tools`, `permissionMode`, `claude_code_version`. The `todo` recording
  lists no todo tool (only `ToolSearch` is used); D9 accepts this.
- `assistant`: one content block per event. Blocks: `text`, `thinking` (text may be empty, with a signature), `tool_use`.
  An error answer has a top-level `error` (for example `model_not_found`).
- `user`: `tool_result` blocks (`tool_use_id`, `content`, `is_error`), plus `tool_use_result` (an object for most
  tools; a string for a denied or failed call). A `text` block with `[Request interrupted by user]` follows a cancel.
- `control_request` (`can_use_tool`): `request_id`, `request.tool_name`, `request.input`, `request.tool_use_id`,
  `request.permission_suggestions`. The request id is the id of the answer.
- `result`: `is_error`, `subtype` (not decisive, see the error_model recording), `stop_reason`, `terminal_reason`,
  `total_cost_usd`, `duration_ms`, `duration_api_ms`, `num_turns`, `usage`, `session_id`, and `errors` (string array) in
  the cancel recording.
- `rate_limit_event`: `rate_limit_info` with `status`, `rateLimitType`, `resetsAt` (unit not recorded).

### stderr

Plain text lines (for example `[claude-code:unrecognized_model] {…}` for an unknown model). Never parsed.

### Known limits (S0)

- Fixtures come from 2.1.318 only. Newer output degrades to `unknown` and does not crash the mapper.
- Other `control_request` subtypes (hooks, MCP) are not recorded.

## agy (Antigravity)

The S0 findings contain no recorded agy interface: the only agy note is harness limit L2 (approval requests of
`agy-stream` are not checked by the harness). Nothing is specified here. The agy adapter is a later step.
