# S0 findings: interface verification

Raw captures are located under `<SANDBOX>/../s0-raw/` and are not committed. `<SANDBOX>` stands for the working directory `s0-sandbox`.

## Claude

Tested with claude 2.1.318 (Claude Code), model `claude-haiku-5-5` (`--model haiku`).

### run_all table (`bash scripts/capture/run_all.sh claude`)

```
Szenario | Versuche | Exit | cost_usd
text | 1 | 0 | 0.00056929
thinking | 1 | 0 | 0.00069269
tool_result | 1 | 0 | 0.00141737
file_edit | 1 | 0 | 0.00183263
todo | 1 | 0 | 0.00351031
permission_allow | 1 | 0 | 0.0014608300000000002
permission_deny | 1 | 0 | 0.0014595200000000002
ask_user | 1 | 0 | 0.0014686200000000001
turn_end | 1 | 0 | 0.00125419
error_model | 1 | 0 | 0.0
error_kill | 1 | 0 | 0.0
resume_1 | 1 | 0 | 0.00056989
resume_2 | 1 | 0 | 0.0006911199999999999
cancel | 1 | 0 | 0.0
Gesamtsumme: 0.014926460000000003 USD (Kappe: 4.0 USD, 0 = aus)
```

### Probes

**P-C1: Does `can_use_tool` come with `--permission-prompts host --permission-prompt-tool stdio`? Yes.**
- Capture: `permission_allow.ndjson`, `permission_deny.ndjson`
- Excerpt: `{"type":"control_request","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"touch allowed.txt",...}}}`
- Allow response: `{"type":"control_response","response":{"subtype":"success","response":{"behavior":"allow","updatedInput":{...}}}}`
- Sandbox: `permission_allow/allowed.txt` exists. `permission_deny/denied.txt` is missing.
- No rerun with `--claude-initialize` (as specified).

**P-C2: Does `can_use_tool` come when stdin is closed after the prompt? No.**
- Capture: `permission_allow__pc2.ndjson`
- Claude sends no `control_request`. The Bash call returns `tool_result` with `"Tool permission request failed: AbortError: Stream closed"`, twice, then a text answer without success. `allowed.txt` is missing.
- The process ends via EOF with exit 0. The harness reports exit 4 (`control_request/can_use_tool` missing). This is the expected finding.
- Conclusion: stdin must stay open while approvals are awaited.

**P-C3: Does `thinking` have a thinking block? Yes.**
- Capture: `thinking.ndjson`
- Assistant content contains `{"type":"thinking",...}` and `{"type":"text",...}`. The answer (391) is correct.
- `--effort high` is accepted without error.
- Not every run has thinking. It occurs in `thinking`, `file_edit`, `todo`, `pc2` and `realcfg`, not in `text`, `turn_end`, `resume_*`, `tool_result` and `permission_*`. Haiku decides this itself.
- A partial run was not needed.

**P-C4: Isolation (step 1). All five criteria met.**
- Capture: `permission_allow__pc4.ndjson`
- `command == "touch allowed.txt"`
- `mcp_servers == []`
- Plugins: `cc-plugin-sec-default`, `cc-plugin-agents-md`, `cc-plugin-telemetry`, `cc-plugin-privacy`, `cc-plugin-plugin-authoring`. All with `path: "builtin"`.
- `can_use_tool` came. `allowed.txt` (0 B) exists.
- `--safe-mode` was not needed. `pc4_safe` was not evaluated.

**P-C5: Does `--session-id` appear in `system/init`? Yes.**
- Capture: `text__pc5.ndjson`
- `system/init.session_id == "11111111-2222-4333-8444-555555555555"`

**P-C6: Is `AskUserQuestion` in `init.tools`, and does `can_use_tool` come for it? Yes, both.**
- Capture: `ask_user.ndjson`
- `control_request` with `tool_name:"AskUserQuestion"`.
- `tool_result`: `Your questions have been answered: "Do you prefer red or blue?"="Red"`. The assistant replies with “Your answer: **Red**.”

**Addendum confirmed:** With `--permission-prompts host` alone, Claude rejects. `--permission-prompt-tool stdio` forwards the request to the host. For this, `initialize` and the response form `{"behavior":"allow","updatedInput":...}` are needed or sufficient, respectively. Evidence files: `permission_allow__ppt_stdio.ndjson` and `permission_allow__ppt_noinit.ndjson`. Further probe files (not evaluated): `permission_allow__init.ndjson`, `permission_allow__pc4_safe.ndjson`.

### Comparison realcfg vs. isolated (`permission_allow__realcfg.ndjson` vs. `permission_allow.ndjson`)
- argv: realcfg without `--setting-sources project`, `--strict-mcp-config`, `--disable-slash-commands`. Otherwise identical.
- `plugins`: identical (5 names, all builtin). A user plugin was not visible in this environment.
- `mcp_servers`: `[]` in both.
- `tools`: realcfg additionally has `Skill`.
- `slash_commands`: 0 isolated, 79 realcfg. `skills`: 0 vs. 44. `agents`: 6 vs. 11.
- `command`: not rewritten (`touch allowed.txt`).
- `memory_paths`: different (project path suffix). The run ended with `allowed.txt` in the sandbox.

### Form of the `result` events
- `type:"result"`, `subtype:"success"` in 13 of 14 runs. Exception `cancel`: `subtype:"error_during_execution"`, `is_error:true`.
- Fields (selection): `is_error`, `stop_reason`, `num_turns`, `total_cost_usd`, `duration_ms`, `duration_api_ms`, `session_id`, `result` (text), `usage` (with `output_tokens_details.thinking_tokens`), `modelUsage`, `permission_denials`, `terminal_reason`, `safety_stops`, `subagent_stats`, `uuid`.
- `error_model`: `subtype:"success"`, `is_error:true`, `total_cost_usd:0`. The error is in the text: `There's an issue with the selected model (nonexistent-model-xyz)...`. The outcome is therefore not an error subtype of its own.

### Top-level `type`/`subtype` per scenario (direction `out`, harness-sent messages excluded)
| Scenario | Types |
|---|---|
| text | system/init, assistant, rate_limit_event, result/success |
| thinking | system/init, system/thinking_tokens, assistant, rate_limit_event, result/success |
| tool_result | system/init, assistant, rate_limit_event, user, result/success |
| file_edit | system/init, assistant, rate_limit_event, user, result/success |
| todo | system/init, system/thinking_tokens, assistant, user, rate_limit_event, result/success |
| permission_allow | system/init, assistant, control_request/can_use_tool, rate_limit_event, user, result/success |
| permission_deny | same as permission_allow |
| ask_user | same as permission_allow |
| turn_end | system/init, assistant, rate_limit_event, result/success |
| error_model | system/init, assistant, result/success |
| error_kill | system/init, assistant, user, rate_limit_event, result/success |
| resume_1 | system/init, assistant, rate_limit_event, result/success |
| resume_2 | system/init, assistant, rate_limit_event, result/success |
| cancel | system/init, system/status, stream_event, control_response, assistant, user, result/error_during_execution |

Additionally in P-C2 (`pc2`): like permission_allow, without `control_request`. The abort appears as text and `tool_result`.

### Tool names
- `tool_result`: `Bash`
- `file_edit`: `Read`, then `Edit`. `hello.txt` then contains `hello there`.
- `todo` (run with `--set-env CLAUDE_CODE_ENABLE_TASKS=1`, capture `todo__tasks_env.ndjson`): The env variable reached the process (`meta.set_env` and `env_keys` contain it). Nevertheless `init.tools` contains only `Task` and `TaskStop`, no `TodoWrite`, `TaskCreate`, `TaskUpdate` or `TaskList`. The only `tool_use` is `ToolSearch`. A todo/task call with `input` does not occur. Claude reports that it had no todo tool and found none. The scenario expectation (`assistant:tool_use`) is met only by `ToolSearch`.
  Note (S2, 2026-12-04): `todo__tasks_env.ndjson` is no longer preserved. The D9 evidence is `todo.ndjson` (same finding: no todo tool in `init.tools`, only `ToolSearch`), accepted by the user as option (a).
- `ask_user`: `AskUserQuestion`
- `error_kill`: `Bash` with `sleep 30`. Claude blocked the command itself (`tool_result` with `is_error:true`, “Blocked: standalone sleep 30 ...”). The harness ended the process after 3 s with SIGKILL (`how: harness_sigkill`, exit -9).

### Miscellaneous
- Init fields contain `permissionMode`, `output_style`, `apiKeySource`, `capabilities`, `cwd`, `session_id`, `model`.
- `system/thinking_tokens` occurs (sequence of events with `estimated_tokens`). It is not an error.
- `cancel` sends, after the first `stream_event`, a `control_request/interrupt`. Claude replies with `control_response`. The process ends with exit 1 (EOF).
- `resume_2` answers `kiwi`. The session ID from `resume_1` is taken over via `--resume`.

## Deviations and findings
- P-C2 ends with harness exit 4. This is the expected result, not a harness error.
- Scenario `todo`: with `CLAUDE_CODE_ENABLE_TASKS=1` (via `--set-env`) a todo tool is still missing from `init.tools`. The cause is therefore not `build_env`. Whether other settings activate a todo tool is open.
- `error_kill`: Claude blocks `sleep 30` itself. The harness kill takes effect anyway.
- Harness change before Task 5: `--permission-prompt-tool stdio` in the base argv (commit `456029d`).
- No run ended with exit 6.

## Harness limits
- L2: `agy-stream` has no approval check in the harness. Approval requests of this CLI are not checked; the capture only shows what the CLI reports.
- The harness approval logic (`allow_command`, `acp_allow_kinds`, path check in `capture.py`) is a tool for the captures. It is not a template for the product's approval logic.
- The guard for ACP approvals is deliberately narrow and rejects in case of doubt. If it rejects real agy formats in T6, that is a **finding** (meta `acp_guard_denied`), not an error that is fixed by loosening it. The orchestrator then adapts `allow_command` and `acp_allow_kinds` to the real format.
