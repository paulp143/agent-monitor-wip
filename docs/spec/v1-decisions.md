# v1 decisions: agent-monitor-whip

Supplements the intent ([../intent/agent-monitor-whip.md](../intent/agent-monitor-whip.md)). In case of contradiction this document applies, because it was later confirmed by the user (2026-12-03).

## D1: Connecting the CLIs via a structured mode instead of a pseudo-terminal
The app starts and hosts each agent itself as a child process and talks to it via stdin/stdout in structured mode (NDJSON). A pseudo-terminal does not exist. Hooks or configuration per tool are still not needed.
- Claude Code: `claude -p --input-format stream-json --output-format stream-json`. Approvals run via `--permission-prompts host`.
- Antigravity: `agy -p --input-format stream-json --output-format stream-json` or `agy acp` (Agent Client Protocol). Which of the two variants is chosen is decided by S0, based on where approvals arrive in a structured way.
- The exact formats are verified and documented in S0, not assumed.

## D2: Only agents that the app manages itself are visible
v1 shows only agents that the app started or resumed. Agents that were started externally in the terminal are not visible.

## D3: When an agent needs the user
The status “needs you” (marker in the list and macOS notification) is triggered by:
- an approval request
- the end of a turn (the agent waits for input)
- a crash or error (process ended unexpectedly or error event)
- a question from the agent to the user, insofar as the CLI reports it in a structured way

## D4: What a project is
A project is the agent's working directory; its display name is the folder name. The user selects the folder when starting.

## D5: Behavior when the app quits
When quitting, the app stops all agents cleanly. At the next start they appear as paused and can be resumed via the CLI's resume function (`claude --resume <id>`, `agy --conversation <id>`).

## D6: Storage
- One JSONL file per session with the normalized events, plus metadata (name, project path, agent type, CLI session ID, status).
- Storage location: `~/Library/Application Support/agent-monitor-whip/`.
- Resumed via the session ID of the respective CLI.

## D7: Auto rules
- A rule consists of the tool name and optionally a glob pattern on command or path.
- A rule applies per project or per agent type.
- The only action of a rule is “allow”.
- The blocklist is always checked first and wins: what is on it always asks.
- S7 presents the content of the blocklist as a draft, and the user confirms it.

## D7 amendment: Phase 1, security of the auto rules (2026-12-07, issues #13, #19–#25)

Decided by the user for the open points of #19 and #20:

- **B1 (#19), both:** in command mode a `*` never consumes an absolute, home or parent-escape word; a Read name entry
  (`.env*`, `*.pem`, `id_*`) also asks for a Bash word, inside the project too.
- **B2 (#20), path boundary and data folder:** the same boundary covers wildcards, and any request that names the storage
  root or `rules.json` / `blocklist.json` always asks, even with an exact rule. The check also covers the `file_path` of
  Read and Edit (additive, fail closed).
- **B6 (#24), planner decision:** a first start without any rule file is "not confirmed", not an error. A file that is
  missing or damaged while the rules exist is "missing or damaged".
- **B3 and B4, planner limits:** a rule evaluation is limited to 2 s and asks on timeout; a stdin write is limited to
  10 s, then the session stops itself. Both publish a host notice.
- **B5:** a repeated `can_use_tool` id is reported; nothing is answered automatically (D15).

Changes to D7 are in `auto-rules.md`. No blocklist draft version change.

## D6/Q8 amendment (2026-12-07, S1)

The claude path may be set in the settings in Release builds too (S1). It is stored in `app-settings.json` in the data
root (0600, covered by the rule storage guard) and validated as an absolute executable file. Its trust level equals
`~/.zprofile`, which the login-shell lookup already reads. `--claude-path` stays Debug only and wins over the setting.

## D8: Technical framework
- From macOS 26, Swift/SwiftUI.
- Xcode project with three targets: App, Core framework, tests. Built via `xcodebuild`.
- No external dependencies.
- No App Sandbox, because it prevents starting the CLIs.
- Signed locally ad hoc (no team), no distribution via the App Store. Hardened Runtime and the single entitlement: see D11.

## D9: Todos (2026-12-03)
The chat view shows todos collapsibly, insofar as the respective CLI delivers them in a structured way, e.g. as an ACP-`plan` update for agy.
Claude Code 2.1.318 has no todo tool in `-p`/stream-json mode; evidence in `docs/research/s0-findings.md`.
For Claude, the todo area therefore stays empty until there is a source.

## D10: Canonical project identity (2026-12-03, supplements D4)
The project path is determined canonically via `realpath(3)`. Symlinks are resolved, so `/tmp/x` and `/private/tmp/x` are the same project. If the path does not exist, it is only normalized lexically.
Reason: Claude Code and agy always report their working directory as a physical path.
Persisted paths (D6) are not normalized again when loaded.

## D11: Hardened Runtime from S3 (2026-12-03, amended 2026-12-04, supplements D8)
The Hardened Runtime is switched on with S3 (`ENABLE_HARDENED_RUNTIME = YES`), the step in which the app starts agent processes for the first time.
Starting child processes remains possible this way. Code injection via DYLD is blocked in Release builds.
Note: Agents inherit the TCC permissions of the app, therefore the app does not get Full Disk Access.

Amendment 2026-12-04 (user decision): the app has exactly one entitlement, `com.apple.security.cs.disable-library-validation`, in `Config/AgentMonitorWhip.entitlements`.
- Reason: with ad-hoc signing there is no Team ID, so library validation rejects the app's own embedded `AgentMonitorCore.framework` and the app aborts at launch (dyld: "different Team IDs").
- Release sets `CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO`, so it carries no `get-task-allow`. With it, `DYLD_INSERT_LIBRARIES` injection would work again.
- Debug keeps `get-task-allow` for the debugger and sets `OTHER_CODE_SIGN_FLAGS = $(inherited) --options=runtime`, because Xcode leaves the runtime flag off for ad-hoc `-Onone` builds.
- Rejected: `RUNTIME_EXCEPTION_DISABLE_LIBRARY_VALIDATION = YES` (Xcode injects `get-task-allow` with it), a development team (none configured), linking Core statically (structural change; the Debug debug dylib would still be rejected).
- Check: `scripts/smoke-spawn.sh` and `CONFIGURATION=Release scripts/smoke-spawn.sh`.

Amendment 2026-12-04 (S3 security review): known residual risk of `disable-library-validation`.
- Risk: code running as the user can replace `Contents/Frameworks/AgentMonitorCore.framework` with any library. The app loads it on the next launch, because library validation is off, and with ad-hoc signing TCC identifies the app by the main binary's cdhash, which does not change (not verified experimentally). The injected code then inherits every TCC grant of the app, and so do all agents the app starts.
- Until the app is team-signed: the app gets **no TCC grants at all** (no Full Disk Access, no Files and Folders, no Automation).
- Do not run the app from `.build/` (build scripts overwrite it); this is not a security boundary — a user-owned copy in /Applications is equally replaceable.
- Mitigation options (re-evaluated; both were rejected above for the initial setup):
  - a free Apple personal team, which restores library validation with a Team ID and removes the entitlement
  - linking Core statically into the app (the Debug debug dylib would still need the entitlement)
- **Open (user decision pending):** which mitigation to adopt, and when.

Amendment 2026-12-06 (local certificate, supplements the amendments above): local builds can sign with a self-made
certificate in the login keychain. It is set in `Config/Local.xcconfig`, which is not in git; the committed default
stays ad hoc, as on CI. Reason: an ad hoc signature changes with every build, so macOS privacy grants are lost; a
certificate keeps the code identity stable across rebuilds. Measured on 2026-12-06: the certificate has no Team ID,
so the entitlement `disable-library-validation` stays required; without it both Debug and Release fail with "different
Team IDs". The entitlement set does not change.

## D12: Clearing the "needs you" marker (2026-12-04, refines D3)
Opening the chat (`acknowledge`) clears the markers that the user has seen:
- turn end, error and crash are cleared.
- An open approval request and an open question are **not** cleared. They stay until they are answered.
- A cancel that the user triggers counts as a turn end, not as an error.
Reason: the marker is meant to show what still waits for the user. Failures that the user has already looked at do not need to stay visible.

Amendment 2026-12-04: an error stays visible when a later turn ends normally; it is cleared by acknowledge or by a new user message. Refines D3.

## D13: Project settings are not loaded (2026-12-04, supplements D7 and D1)
The app starts Claude with `--setting-sources user` and `--permission-mode default`. Project and local settings (`.claude/settings.json`, `.claude/settings.local.json`) are not loaded, so a repository cannot grant permissions, add hooks or inject environment variables.
Reason: a repository can carry permission allow rules, `bypassPermissions`, hooks and env that Claude would apply without asking the app. That would bypass the approvals and the D7 blocklist.
Open unknowns: whether the project CLAUDE.md is still loaded, and whether the user's own permission rules still apply. Both are to be checked with one real run, which is not yet done.

## D14: No answer buttons in notifications (2026-12-05, refines D3 and Q4, supplements the S5 security rules)
A notification has no allow or deny buttons. A click activates the app, brings the main window forward (reopens it if
it was closed), selects the session, and scrolls to its first pending card. The user answers on the card in the window.
Reasons:
- The notification shows only the session name and the reason (Q4), not the command or path. An "Erlauben" button would
  approve an input the user has not seen, which the S5 rule "every respond originates from a button on the card" forbids.
- The blocklist (D7) does not exist before S7. A request that the blocklist would catch must always ask, and a banner is
  the weakest form of asking.
- Notification actions also work on the lock screen and hours later. The request may be superseded, and a session can
  have several pending requests, so the target would be ambiguous.
Conditions under which buttons may be added later (not in v1): the notification shows the tool name and the decisive
input (this amends Q4); the S7 blocklist is in force and blocklisted requests never get buttons; exactly one request
is pending in the session; the action carries session and request id and `respond` re-checks that the request is still
pending; the action has `.authenticationRequired` and is never the default action; the resolution is logged with its
origin; stale notifications are removed when the request resolves.

## D15: Auto-allow is a host action (2026-12-05, S7, amends the S5 security rules, implements D7)
A request that an allow rule matches is answered by the app, not by the user. Only the session store does it, only for a permission request, only after the blocklist check, and only with the input that the card shows (no `updatedInput`). It is logged as `requestResolved` with `decidedBy: autoRule`, the rule id and a rule summary, and shown in the transcript as an automatic allow. It is never shown or logged as a user answer. Questions and denies are never automatic. Bash, Read and Edit rules require a pattern (tightens D7). If the blocklist is missing, unreadable or not confirmed, no rule applies and every request asks.

Amended S5 rule ("No auto-answer"):
> Every `respond` call originates from a user button press on the approval or question card and is logged with `decidedBy: user`. The only exception is the D15 auto-allow (`autoAllow`, `decidedBy: autoRule`). Auto-acknowledge only clears markers.

## D16: Project instructions through one app-written file (2026-12-06, S8, amends D13)
When a session uses project instructions, the app appends `--append-system-prompt-file <root>/launch/<session-uuid>.md` to the D13 argv, after `--permission-mode default` and before `--model`. The file is written by the app from `.sylvr/instructions.md` and the checked context files; the CLI never reads project files for this. `launch/` is created 0700; the temp file is opened with `O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0600, in the same directory, then renamed. No other text from the project reaches the argv. Reason: the CLI should get exactly the text the app checked and the user approved (trust prompt), with no swap between check and read. The rest of D13 stays: `--setting-sources user`, `--disable-slash-commands`, `--permission-mode default`.
Verified with claude 2.1.318 (T0): the flag is accepted and the file text is used; the project CLAUDE.md still loads under `--setting-sources user` (D13 open unknown answered).

## D17: Agent control channel (2026-12-06, P6, amends the S5/D15 rule)
A hosted or external agent controls Sylvr through the CLI `Sylvr ctl`, which talks to the running app over a Unix socket. The channel is a second entry point to the same `SessionStore`, with these rules:
- Transport: stream socket `<root>/control.sock`, mode 0600, inside the 0700 data root. It is bound only while the app holds the lock. A stale socket is replaced; a non-socket at the path is refused and kept. The peer's uid must equal the app's uid; the client refuses a non-socket or a foreign owner. No TCP, no HTTP.
- Commands: only `list`, `start`, `read` and `send`. There is no command for `respond`, `interrupt`, `stop`, `delete`, `rename`, `switchModel`, rules, blocklist or trust.
- Control never calls `respond`. Automatic allows come only from the normal rules (D15), never from a control-specific path.
- Auto rules apply to CLI turns as to any turn (Q5 = B). Safety comes from the blocklist entry (R15) and the project boundary (R16).
- R15: the blocklist contains `Sylvr` and `sylvr` by basename, so every hosted call to the CLI asks.
- R16: a caller detected as a hosted session (best effort, through the process tree) sees and controls only sessions of its own canonical project. `send` to itself is refused.
- `start` uses the same create path and trust gate as the UI. Trust is read, never granted. Project instructions are used only when already trusted.
- Messages from the CLI carry `control` in `userMessage`, and the metadata carries `control` for sessions started through it. The UI labels both.
- Sending to a stopped session resumes it and logs the notice „Die Session war gestoppt und wurde über die CLI fortgesetzt.“.
- Skills are not expanded through the CLI; the text is sent unchanged.
- Limits: requests at most 512 KiB, responses at most 16 MiB, texts at most 64 KiB, at most 8 concurrent connections, at most 5 starts per minute.
Reasons: the agent gets exactly the rights of the UI, with a visible origin; no new network surface; no new entitlement (D11 unchanged).
Accepted limits (decided by the user at launch review): the caller detection behind R16 is best effort and not a hard boundary; the blocklist behind R15 is advisory, and the approval of each call is the gate. See agent-control.md, residual risks.
