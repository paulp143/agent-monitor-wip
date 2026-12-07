# Agent control channel (D17, P6)

How a hosted or external agent controls Sylvr through the CLI `Sylvr ctl`. Binding decision: [D17](v1-decisions.md).
The CLI surface is in [cli-interfaces.md](cli-interfaces.md). Source: `Core/Control/`, `App/ControlCommand.swift`.

## Transport

- A Unix stream socket `<root>/control.sock`, mode 0600, in the 0700 data root. No TCP, no HTTP, no port.
- Bound only while the app holds the data root's lock (`SessionDirectory`, [storage.md](storage.md)). A socket file found
  at start is a leftover from a crash and is replaced. A file of another kind at the path is refused and kept; a symlink
  is refused and its target is kept.
- The server admits a connection only if the peer's uid equals the app's uid (`getpeereid`). The peer pid comes from
  `LOCAL_PEERPID` and is used only for the caller lookup (R11, R16).
- The client refuses a path that is not a socket, a socket of another owner, and a server of another uid. A path over
  103 bytes cannot be bound (`sun_path`).
- One request per connection: one JSON line in, one JSON line out, then the connection closes.
- All descriptors are close-on-exec, all sockets are `SO_NOSIGPIPE` and non-blocking. Every read and write has a deadline.

## Limits

| What | Limit |
|---|---|
| Request | 512 KiB, then `badRequest` |
| Response | 16 MiB; a `read` drops its oldest records to fit and sets `truncatedHead` |
| Message text (`send`) | 64 KiB UTF-8, empty text refused |
| Session name (`start`) | 120 characters; no control characters, format characters (bidi overrides, zero-width), or line and paragraph separators |
| `read` tail | 1 to 1000 |
| Concurrent connections | 8; the ninth gets `serverBusy`. Refusal replies are at most 8 at a time, each with a 1 s write window; further refused connections are closed without a reply |
| Read the request | 2 s (short, so idle connections cannot hold the slots) |
| Handler | 30 s; after that the reply is `timeout`, and the handler may still finish. **After a `timeout` on `start`, call `list` before you retry: the session may already exist** |
| Write the reply | 10 s |
| Starts | 5 per 60 s; a start that is refused or fails before `create` does not count |
| Messages | 30 per 60 s; a message that is refused or fails does not count |

## Wire protocol

Framing: one UTF-8 JSON object plus `\n` per direction. Keys are sorted; dates are ISO 8601 with milliseconds.

Requests. Each command has exactly its keys; any other key is `badRequest`. `v` is required; `v != 1` is
`unsupportedVersion`.

```json
{"v":1,"command":"list"}
{"v":1,"command":"start","project":"/Users/u/code/app","name":"Refactor","model":"sonnet"}
{"v":1,"command":"read","session":"3f0c…","tail":200,"all":false}
{"v":1,"command":"send","session":"3f0c…","text":"Run the tests and report."}
```

- `start`: `project` (absolute path), optional `name`, optional `model` (`opus`, `sonnet` or `haiku`).
- `read`: `session` (UUID), optional `tail` (default 200), optional `all` (default false).
- `send`: `session` (UUID) and `text`.

Responses. The envelope is `{"v":1,"ok":true,"result":…}` or `{"v":1,"ok":false,"error":{"code":…,"message":…}}`.

- `list`: `result.sessions`, an array of summaries. A summary has `id`, `name`, `project`, `projectName`, `status`
  (the `SessionStatus` coding, `{"state":…}`), `canSend`, `hasLiveProcess`, `pendingRequests` (a count, never the
  content), `createdAt`, `updatedAt`, and optional `model` and `control`. Absent optionals are omitted.
- `start`: `result.session` (a summary) and `result.instructions`: `applied`, `none` or `notTrusted`. A launch failure
  is still `ok`; the session then shows `needsYou(error)`.
- `read`: `result.records` (records in the session log format, see [event-model.md](event-model.md)), `result.session`,
  `result.skippedLines`, `result.truncatedHead`.
- `send`: `result.session` and `result.resumed` (true when a stopped session was started again).

## Error codes and exit codes

| Exit | Codes |
|---|---|
| 0 | ok |
| 1 | `storage`, `agent`, `internalError`, `timeout`, `protocolError`, `serverBusy` |
| 2 | `badRequest`, `unsupportedVersion`, `unknownCommand`, `invalidProject`, `invalidModel`, `invalidName`, `emptyText`, `textTooLong` |
| 3 | `appNotRunning` (no socket, refused, or a path too long for the socket) |
| 4 | `unknownSession` |
| 5 | `sessionBusy` (a request is pending or a turn runs), `notResumable` (no CLI id) |
| 6 | `protectedProject`, `selfTarget`, `rateLimited`, `crossProject` |

## Commands and the policy

The socket only carries the request. Everything that decides what a request may do is in
`SessionControlService` (Core), which calls only the store's ordinary entry points: `snapshots`, `transcript`, `create`,
`send`, `session(forAnyProcessIn:)`.

- **list:** every session of the app (D2), filtered to the caller's project for a hosted caller (R16).
- **read:** the transcript, filtered by `ControlRecordFilter`. The default keeps conversation kinds: user messages,
  assistant text, tool calls and results, plans, requests and their resolutions, turn ends, errors and host notices.
  Thinking and stderr come with `--all`. Assistant text is always kept, even with `tail 1`. A read never acknowledges
  a turn end (R13).
- **start:** the same create path as the UI (R4). The project path must be an existing absolute folder, canonical (D10),
  outside the protected folders and outside the data root (R12). Project instructions are used only if the project's
  digest is already trusted (`notTrusted` otherwise). Trust is read, never written (R2).
- **send:** the text is sent with no skill expansion (R8), labelled as a control message: the agent receives
  `[Message from Sylvr session "<name>" via Sylvr ctl, not from the user]` (or `[Message via Sylvr ctl, …]` for a call
  from outside Sylvr) above the text. A label is a hint to the model, not a guarantee. Because of the label, a text that
  starts with `/` is no slash command. A message is refused with `sessionBusy` while a request is pending or a turn runs
  (R14). A stopped session is resumed, and the log gets the notice „Die Session war
  gestoppt und wurde über die CLI fortgesetzt.“ before the message. A session cannot send to itself (R11).

## Rules

| # | Rule | Enforced by | Tests |
|---|---|---|---|
| R1 | The channel never answers approvals or questions | no request for it; the service never calls `respond`; `check-control.sh` | `SessionControlServiceTests`: "send while a permission is pending is sessionBusy, and nothing is answered"; `check-control.test.sh` |
| R2 | It never changes rules, blocklist or trust, and never deletes | the service has no rule book, trust is read-only; `check-control.sh` forbids `RuleBook`, `ProjectTrustFile.save`, `confirmBlocklist`, `.delete(`, `.approve(` | `startNeverWritesTrust`; `check-control.test.sh` |
| R3 | No smuggling of argv, permission flags, env or resume | strict key sets in the decoder | `ControlProtocolTests`: "a request with an extra key is refused" (parameterized); "removed commands are unknown commands" |
| R4 | The same create path as the UI | `store.create` only | `startSameAsDirectCreate` |
| R5 | Auto rules apply to CLI turns as to any turn (Q5 = B) | the normal `SessionStore.ingest` path. There are no session-scoped rules, so a rule can grant nothing beyond the caller's project (R16) | `controlTurnFollowsRules` |
| R6 | CLI-started sessions follow the same rules | same create path and R5; the metadata `control` is only a label | `createStoresOrigin` |
| R7 | The origin is visible | `userMessage.control`, the metadata `control`, the CLI badge, the origin label in the chat | `ControlOriginCodingTests`; `TranscriptTests`: "a control message keeps its origin" |
| R8 | No skill expansion through the channel | the service sends `skill: nil` and labels the text | `slashTextNotExpanded` |
| R9 | Local only | `AF_UNIX`, peer uid, 0700 root, 0600 socket, client owner check; `check-control.sh` forbids TCP APIs in `Core/Control` and `App/` | `ControlServerTests`: "the socket file is 0600 in a 0700 root"; `ControlSocketTests`: "a foreign uid is not admitted"; `check-control.test.sh` |
| R10 | Limits | protocol constants, server limits, the start window | `oversizedRequestRefused`, `silentClientClosed`, `ninthConnectionBusy`, `slowHandlerTimeout`, `sixthStartRateLimited`, `textTooLongRefused` |
| R11 | A session cannot send to itself | the caller is the session found in the peer's process tree (best effort) | `sessionCannotSendToItself`, `sendFromSiblingCarriesCaller` |
| R12 | No protected folders and no data root | `validatedProject` | `protectedFolderRefused`, `dataRootRefused`, `missingOrRelativeRefused` |
| R13 | A read does not acknowledge | the service never calls `acknowledge` | `readKeepsTurnEndMarker` |
| R14 | Text cannot bypass a pending card, and two messages arriving together do not join one turn | `checkCanTakeInput`, and the synchronous turn mark `turnPending` in the store | `sendWhilePendingIsBusy`, `concurrentSendsOneBusy`, `busyStates`, `idleStates`, `resumableStates` |
| R15 | Every call to `Sylvr ctl` from a hosted agent asks | blocklist draft v3: `Sylvr` and `sylvr` by basename | `theSylvrExecutableIsBlocklistedByBasename`, `draftVersionIsThree` |
| R16 | A hosted caller sees and controls only its own project, as far as the caller can be placed in the process tree (best effort, not a hard boundary, see residual risks) | `mayAccess` on `list`, `read`, `start` and `send`; a hosted caller whose session can no longer be read reaches nothing; every refused start path of a hosted caller reads as `crossProject` | `hostedCallerReadsOwnSession`, `hostedCallerListsOwnProject`, `hostedCallerStartRecordsCaller`, `hostedCallerCannotReadOtherProject`, `hostedCallerCannotStartElsewhere`, `hostedCallerCannotSendElsewhere`, `hostedCallerLearnsNothingAboutPaths` |

## Residual risks

- **R16 is not a hard boundary (M1, accepted by the user).** Caller detection walks the process tree. A process that
  leaves the tree (a double fork, `setsid`, or a reparented client) has no detectable caller. Its calls then count as
  calls from outside Sylvr: `list` shows every project, `read` every transcript, `send` any session, and `start` any
  folder that is not protected, within the start budget. The uid check does not help, because it is the same user. The
  real gate is the approval of every `Sylvr ctl` call (R15). Do not rely on R16 alone.
- **R15 compares names (M2, accepted by the user, documented as advisory).** The blocklist matches words by basename.
  Shell escapes (`Syl\vr`, `$'…'`, variables), a copy under another name, a symlink, and a raw socket client written in
  an interpreter (`python3 x.py`) are not matched. Such a call asks only if it is recognised by the approval text; a
  call that is not shown as `Sylvr` can be approved without the user noticing. Bash auto rules need a pattern (D15), and
  `--permission-mode default` keeps the other Bash calls asking. The blocklist is advisory; the approval is the gate.
- **R5 (Q5 = B).** A rule of the target project can auto-allow a request from a CLI turn. Its reach is that project only
  (R16), and the blocklist still applies.
- **A late delivery.** A `send` that passed the 30 s handler timeout may still be delivered; the reply then says
  `timeout`.
- **Caller identity is cooperative (accepted for v1).** The process tree is read when the connection is accepted, so a
  client that exits early still counts as a hosted caller. A client that leaves the tree is an outside caller (see
  R16). A stronger identity needs a per-session token that is not inherited by child processes. It is not built.
- **No idempotency for `start` (accepted for v1, for later).** A `start` that times out may still create a session.
  The rule is: call `list` before you retry. A request id with idempotent replies would remove this, but it is not
  built.
- **Foreign uids** cannot be produced in tests as the same user. Those branches are tested through the pure functions
  (`ControlAccess.admits`, `ControlSocket.checkSocketFile`).
- **`read` is not rate limited.** One call reads up to 16 MiB. Polling is expensive, not dangerous.
- **Thinking and stderr** are not redacted in tool output, as before ([storage.md](storage.md), redaction).
