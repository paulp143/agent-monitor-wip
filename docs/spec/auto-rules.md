# Auto rules and blocklist (S7)

The rules that let the app answer a permission request without asking (D7), the blocklist that always asks (D7), and
the host-side auto-allow (D15). Binding decisions: D7, D12, D13, D15; the S5 "No auto-answer" rule as amended by D15.
Source: `Core/Rules/`, `Core/Session/SessionStore.swift`, `Core/Claude/ClaudeSession+Handle.swift`.

## Scope

- Only an allow. A rule never denies, and a request that no rule matches asks as before.
- Only permission requests. Questions (`AskUserQuestion`) always ask.
- Tools with a rule: `Bash` (command pattern), `Read` and `Edit` (relative path pattern), and the name-only tools `Task`,
  `TodoWrite`, `BashOutput` (no pattern). `Write`, `MultiEdit`, `NotebookEdit`, `Glob`, `Grep` and every other tool get
  no rule. Write's input is recorded now (`file_path`, B7), but no rule shape exists for it yet. MultiEdit is not offered
  by Claude 2.1.318 (S7 OPEN-1).
- Not in S7: deny rules, rule editing (delete and create again), `updatedInput`, agy, notification buttons (D14).

## Evaluation order (`RuleEngine.evaluate`)

1. Not a permission request, or `AskUserQuestion`: ask.
2. Blocklist missing, unreadable or not confirmed: ask.
3. The request matches a blocklist entry: ask. The blocklist wins over every rule. A Read name entry `**/<name>` also
   matches a Bash word whose basename matches `<name>` (B1b).
3a. The request names the rule storage root or `rules.json` / `blocklist.json` / `app-settings.json`: ask, even with an
   exact rule (B2). `app-settings.json` holds the claude path (S1): a rewritten path would run at the next launch.
4. Shape guards: Bash without a string `command`, or a compound command; Read or Edit whose `file_path` is missing, relative,
   outside the project, or behind a `.`/`..` in the missing part; a dangling symlink in the missing part: ask.
5. Project rules first, then agent-type rules, oldest first: the first rule that matches allows. The order decides only
   which rule id is logged.
6. Otherwise ask.

The evaluation runs off the store actor, on a serial queue of the rule book, with a 2 s limit (B3). When the limit is
reached the request asks, and `host.ruleEvaluationTimedOut` is published (not logged). The late result is dropped.
At most 16 evaluations are admitted to the queue at once (not yet finished). A request past that bound asks at once and is
not queued, so a hanging volume cannot pile up work; the queue drains when the hung call returns.
The timer runs on a dispatch queue, not as a task, so it fires even when the cooperative pool is busy.

## Patterns

`RuleGlob` has two modes. Only literal characters, `*` and `**` have a meaning; `?`, brackets, braces, `~` and `$` are
literal, and there is no escaping or expansion.

- Path mode (Read, Edit): relative to the project root, matched case-insensitively against the whole relative path.
  `*` stays within one component; `**` as a whole component matches zero or more components. A pattern that starts with
  `/` or contains `..` is refused when saved.
- Command mode (Bash): the first word is literal. `*` (and `**`) matches a run of characters from
  `[A-Za-z0-9 ._/:@%+,-]` only, so quotes, `=`, `~`, `!`, `*`, `?` and brackets in a command never match a wildcard. The
  whole trimmed command must match.

A Bash pattern must not be compound. Compound commands never match an allow rule: a command that contains `|`, `&`, `;`,
`<`, `>`, `(`, `)`, `$`, a backtick, a backslash, a newline or a carriage return asks, also inside quotes (no shell parser
is needed, so there is no gap between our reading and zsh).

Paths are canonical (D10): the deepest existing ancestor goes through `realpath(3)`, the missing tail is appended only if
it has no `.` or `..` and its first component is absent per `lstat(2)`. The result must lie inside the project root.

**Path escapes (B1a).** In command mode a `*` never consumes a character of a word that is a path escape: an absolute
word (`/…`), a home word (`~…`), or a word that contains `..`. A word is a run of characters between spaces and tabs,
quotes removed; the parts split at `=`, `:` and `,` are checked too (`--file=/etc/x`, `HEAD:../x`). A part that starts with option marks (`-`, `+`, `@`, `%`), has at most one letter after them, and then `/` or `~` is an escape too (`-f/etc/passwd`, `-I/etc`). A relative `-x/y` is refused the same way; that only makes the request ask. Literal pattern
characters are not checked, so an exact pattern with an absolute path still matches. `cat *` does not match
`cat /etc/hosts`, and `cat /etc/*` does not match `cat /etc/hosts`.

## Blocklist

`Blocklist.draft` is compiled into Core (`draftVersion`, now 3: `Blocklist.currentDraftVersion`). It contains the privilege and system commands (`sudo`, `chmod`,
`launchctl`, …), the destructive ones (`rm`, `find … -delete`, `git push`, `git clean`, …), the network and remote ones
(`curl`, `ssh`, `gh`, `brew`, `open`, …), the interpreters that run code (`eval`, `sh`, `python* -c`, `node -e`, `env`,
`npx`, …), the tools `WebFetch`, `WebSearch` and `mcp__*` (no pattern), and the paths `**/.env*`, `**/*.pem`, `**/id_*` for
Read and Edit, plus `.git/**`, `.claude/**`, `.mcp.json` and `.github/workflows/**` for Edit.

- Bash entries: the command is split on spaces and tabs, quotes are removed, a leading `=` is removed, and each word is
  reduced to its basename. An entry matches whole words starting at any word (so `nice /bin/rm` matches `rm`). A trailing
  `*` in an entry word is a prefix (`mkfs*`); a `*` word matches any number of words (`git * push`).
- Path entries match the relative path at any depth, case-insensitively.
- A Read entry `**/<name>` (`.env*`, `*.pem`, `id_*`) also matches a Bash command with a word whose basename matches
  `<name>`, inside the project too (B1b). The entries are the same, so the draft version does not change. An entry with
  a directory (`secrets/**`) does not apply to Bash words.
- The effective list is the compiled draft plus the entries the user added. An emptied file cannot disable the draft.

## Files

Both files are in the storage root (`~/Library/Application Support/agent-monitor-whip/`, or the Debug `--data-root`). The
rules are the metadata rules of `storage.md`: mode 0600, `O_NOFOLLOW`, exclusive temporary file, fsync, rename.

- `rules.json`: `{"formatVersion": 1, "enabled": true, "rules": [...]}`. `enabled` is optional; absent means on (the
  Settings switch "Automatische Regeln aktiv"). A rule is `{id, toolName, pattern?, scope, createdAt}`, `id` a UUID string,
  `scope` `{"kind": "project", "project": "<canonical path>"}` or `{"kind": "agentKind", "agentKind": "claude"}`.
- `blocklist.json`: `{"formatVersion": 1, "draftVersion": 1, "confirmedAt": "<ISO 8601>", "added": [...]}`. It holds the
  confirmation and the user's entries only.

Read rules:

- Rules: missing means none. Unreadable (corrupt, symlink, wrong format version) means none apply, the Settings tab says so,
  and the file is kept. A save never overwrites an unreadable file (`unreadableFile`).
- Blocklist: `missing` is a file that does not exist; `unconfirmed` is a file without a confirmation, or with another
  `draftVersion`; `unreadable` is a damaged file. Only `confirmed` lets rules apply, every other state makes every request
  ask (fail closed). The Settings tab shows them through `BlocklistStatus` (B6): a first start (neither file exists) is
  "not confirmed", a file that is missing while the rules exist, or damaged, is "missing or damaged".
- Both files are read at app start and at the start of each session, not per request (`RuleBook.reload`).

## Rule storage (B2)

A request that names the storage root, or a rule file, always asks, even with an exact rule. The check runs before the
shape guards (evaluation step 3a) and covers Bash commands and the `file_path` of Read and Edit requests. The root is
matched in these forms, all lowercased: the lexical and the canonical path, the `/System/Volumes/Data` form, the
`/private` form of the temporary folders, and the `~` form under the home folder. A text names the root when it contains
one of these forms (so a quoted path with spaces works), or when a path part has a component equal to the root's last
component (`agent-monitor-whip`). A text names a rule file when a path part's basename is `rules.json` or
`blocklist.json` or `app-settings.json`, or a glob that can expand to one of them (`r*.json`, `*.json`).

## Creating a rule

The approval card offers "Immer erlauben…" for the tools above. If the blocklist is not confirmed, the blocklist sheet comes
first. The rule sheet prefills the exact command, or the path relative to the project, and offers the scope "Dieses Projekt"
(default) or "Alle Claude-Sessions". It checks the pattern live against the request and disables saving for a compound
command or an invalid pattern. "Speichern und erlauben" saves the rule, then allows the request as the user's own answer
(`decidedBy: user`). A save error is shown and nothing is allowed.

## Automatic allow (D15)

- Only `SessionStore` answers a request automatically, and only for a permission request that the rule book allows.
- The request is marked `autoResolving` before it is recorded. The snapshot, the status, the persisted metadata and the
  notifications leave it out, so no "needs you" appears (`SessionState.status(ignoring:)`,
  `SessionMetadata.update(from:ignoring:)`).
- `AgentSessionHandle.autoAllow(_:rule:)` sends the original input (no `updatedInput`). `ClaudeSession.respond(…)` is
  internal, so the user's card actions and `autoAllow` are the only answers.
- The resolution is logged as `requestResolved` with `decidedBy: autoRule`, `ruleId` and `ruleSummary` (data only: tool,
  pattern, scope kind). The summary stays readable after the rule is deleted. The transcript shows "Automatisch erlaubt –
  Regel: …"; the App formats the label.
- The pipeline waits for the answer, with a 5 s timeout. On timeout the wait is cancelled and the marker is removed; a
  write that is already queued may still complete later. Pending state returns to the user, and the host notice `host.autoRuleFailed` ("Die Regel konnte nicht angewendet
  werden. Bitte selbst entscheiden.") is published, not logged. A late success is still logged; the in-flight guard in
  `ClaudeSession` makes a second answer fail with `requestNotPending`.
- The marker is cleared by `requestResolved`, `turnEnded` and `processExited`.
- The rule evaluation before the answer has a 2 s limit (B3). A timeout asks the user and publishes
  `host.ruleEvaluationTimedOut`; the store stays responsive while a volume hangs.

## Control turns (D17)

Messages from the control channel (`Sylvr ctl send`) are evaluated like any other turn (Q5 = B). There is no pause and no
separate rule for them. The protection comes from the blocklist entry `Sylvr`/`sylvr` (R15), which makes every call to the
CLI ask, and from the project boundary (R16). A rule has only a project or an agent-kind scope, so a rule of the target
project grants nothing beyond what the caller may do in that project.

Blocklist draft version 3 adds the Bash entries `Sylvr` and `sylvr`. A version 2 confirmation is not valid any more, so the
user confirms the blocklist once more; until then no auto rule applies.

## Limits (not solved in S7)

- A broad pattern such as `python *` can run anything. The default pattern is the exact command.
- An Edit rule and an exact Bash rule on a repository script (for example `scripts/test.sh`) together allow arbitrary code.
- Interpreters and commands outside the draft are not blocked; the draft is a list, not a sandbox.
- Time-of-check to time-of-use: the path is checked, then the tool runs.
- Claude's own user settings (`~/.claude`) may still allow tools, so a request can be answered before it reaches the app (D13).
- Shell globs are not expanded: `cat .e*` is not checked against the sensitive names (B1b). Only the literal text is
  matched.
- `id_*` also matches a name such as `id_helpers.swift`, and `*.pem` matches any PEM file. These asks are intended.
- A word that contains `..` (including `main..dev` and URLs) never matches a wildcard, so such commands ask.
- One hanging volume makes later evaluations of the same rule book time out to "ask" until it returns (B3).
