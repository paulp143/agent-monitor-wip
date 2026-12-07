# Session storage (S5, S6)

Where and how the app keeps sessions: the directory, the file rules, the lock, redaction, restore, and what happens on
quit and on a crash. Binding decisions: D5 (quit and restore), D6 (storage), D10 (canonical project paths), D11
(hardened runtime). Source: `Core/Persistence/`, `Core/Support/`, `Core/Session/SessionStore.swift`.

## Directory

- Root: `~/Library/Application Support/agent-monitor-whip/` (D6). A Debug run may use `--data-root <path>` (Q8, compiled out
  in Release). `--chat-tail-bytes N` (Debug only): a chat loads N bytes at once instead of 16 MiB, to try "Ältere laden"
  with a short session.
- `<root>/.lock`: the lock file of the running app instance.
- `<root>/sessions/`: one `<uuid>.jsonl` (the log) and one `<uuid>.json` (the metadata) per session.
- Leftover `<uuid>.json.<UUID>.tmp` files and `<uuid>.jsonl` logs without a `<uuid>.json` are ignored on load. At
  restore, those older than one hour are removed (S6, OPEN-4). Only names built from a UUID are touched; a log whose
  metadata exists is kept, even if the metadata cannot be decoded.
- `<root>/rules.json` and `<root>/blocklist.json` hold the auto rules and the blocklist confirmation (S7). Same file rules
  as the metadata; read rules and formats are in `auto-rules.md`.
- The metadata holds the model alias of the session (`model`, absent means the CLI default). The key is optional, so
  format version 1 is unchanged.
- `usesProjectInstructions` and `instructionsDigest` (S8, D16) are optional keys of the metadata too. The digest is the
  approved trust digest of the session's project content (`ProjectTrust.digest`).
- `<root>/launch/` (0700) holds one `<uuid>.md` per session that uses project instructions (S8, D16). It is the
  `--append-system-prompt-file` of every launch of that session. Written to a unique `.tmp` name (`O_EXCL|O_NOFOLLOW`,
  mode 0600) and renamed; removed with the session. Leftover `.tmp` files are not read.
- `<root>/project-trust.json` (S8, D16) maps each canonical project path to the approved digest. It holds digests, never
  the content. A missing file is an empty trust; an unreadable or corrupt file counts as not approved, so the user is
  asked again. Written atomically, mode 0600.
- `<root>/app-settings.json` (S1) holds the app settings: `{"formatVersion": 1, "claudePath": "/…"}`. Same file rules as
  `project-trust.json`. A damaged file means automatic search; saving replaces it. The storage guard (B2) covers it.

## File rules

- Folders are created with mode `0700`. A wider mode is tightened to `0700`. A symlink is refused, and so is a folder
  owned by another user.
- Files are created with mode `0600`, through `O_NOFOLLOW|O_CLOEXEC`. The log is opened `O_APPEND`. A wider mode is
  tightened.
- File names come only from `SessionID.description` (lowercase UUID). Names are never taken from input or events.
- Every log record is one `write(2)` of one JSON line plus a newline. A short write throws, and the writer then refuses
  further appends. The reader skips and counts a torn last line and any undecodable line.
- Metadata is written to a unique temporary file (`O_EXCL`, mode `0600`), synced, and renamed over `<uuid>.json`.
  The temporary file is removed on failure.
- Reads refuse symlinks (`O_NOFOLLOW`).

## Log size limit (S6)

- One log may hold at most 100 MiB (`SessionLogWriter.defaultLimit`). Past the limit nothing is written and no record
  is rewritten or truncated. The reader still returns every record up to the limit.
- The first record that does not fit starts one limit marker: a `hostNotice` with code `host.logLimitReached`. It may
  use a reserve of 4 KiB above the limit, once per log. It is the last logged record. A session that reaches the limit
  keeps running; its records are published but not logged.
- The snapshot reports `logFull`. `restore()` sets it when the file size is `size >= limit` or the last record is the
  marker (read from the last 4 KiB), so a restart shows the notice again and does not write a second marker. A writer opened on
  such a log starts full and writes no further record and no second marker. An unreadable log size is not full.
- Sequences are not stored in the file. The store still counts every published record, so `transcript()` returns the
  current sequence and the live feed applies only newer records.

## Chat load (S6)

`transcript()` reads at most the last 16 MiB of a log. The cut line is dropped without being counted as skipped, and
`SessionLogContents.truncatedHead` tells the App that the chat starts after the start of the log. A resolution whose
request was cut off is ignored by the transcript fold.

Older entries are loaded on demand ("Ältere laden", #8): each click reads the 16 MiB window before the first loaded line
(`SessionLogReader.readWindow`) and folds the chat again. At most three older windows (64 MiB with the tail); then a
notice replaces the button. Bytes appended meanwhile are not read by the window; live records keep arriving through the
feed. The records of a chat are kept in memory only when its tail was cut, so that an older window can be put in front.

## Delete (S6, D5, D6)

`SessionStore.delete` refuses with `busy` while a process runs, starts or still drains its pipeline. In this order:
1. `<uuid>.json` is unlinked first. If this fails, nothing else changes and the session stays. Without metadata an id
   cannot come back at restore.
2. The log writer is closed, then `<uuid>.jsonl` and the `<uuid>.json.<UUID>.tmp` files of this id are unlinked
   (relative to a `O_NOFOLLOW` descriptor of `sessions/`). A failure here is logged with `os.Logger` (category
   `storage`, no paths) and does not fail the delete (OPEN-2; the sweep removes the rest).
3. `sessions/` is fsynced, the entry is dropped, and `SessionUpdate.removed` is published.

A deleted session is not restored. Claude's own transcript in `~/.claude` is not touched (OPEN-1).

## Lock and second instance

`SessionDirectory.open` takes `flock(LOCK_EX | LOCK_NB)` on `<root>/.lock` and keeps the descriptor for the life of the
app. A second instance gets `StorageError.alreadyInUse` and shows a German error (Q9). The lock is released when the
process ends, including on a crash.

## Redaction

`CredentialRedactor` is built from the same base environment that the children are started with, so every proxy secret a
child can see is known. Before an event is logged or shown, the text of `stderr`, `agentError` and `launchFailed` has
the URL userinfo replaced (`scheme://<redacted>@`) and every proxy user or password (raw and percent-decoded, at least
4 characters) replaced with `<redacted>`. The same applies to every string in the raw JSON of an `unknown` event (its
keys are kept), so an unknown event cannot carry a credential into the log or the Diagnose view.

Residual risk (S4 audit): credentials inside tool output (`toolResult`) are not redacted.

## Restore (D5)

At start the app loads every metadata file without starting a process. Every status comes back `stopped`, except
`needsYou(crashed)` and `needsYou(error)`, which are kept. A file whose `id` differs from its
name is skipped. A session with neither a CLI id nor a pending id cannot be resumed (`notResumable`).

A send or resume on a stopped session starts the process with `--resume <cliSessionId>`. If the CLI never reported an
id, it starts with `--session-id <pendingCliSessionId>` (the same UUID as at creation). If the CLI rejects an id, the
process exits non-zero, the session becomes `needsYou(crashed)` with its stderr in the log, and there is no retry.

## Quit (D5)

On quit the app calls `stopAll(timeout: 10 s)`. Each running process gets the standard stop chain (stdin closed, then
SIGINT, SIGTERM, SIGKILL). The app replies to the quit request after each pipeline has logged `processExited` and
persisted the final metadata, or after 10 seconds. A session that is not finished by then keeps its last persisted
status. At the next start it is shown as paused (`stopped`).

## App crash or force quit

The children's stdin pipes close with the app. Claude exits on end of input ("Stream closed"), so no child outlives the
app. Checked in the S5 run check (`kill -9` with a running session, then no `fake-claude.sh` process left).

After a crash, the metadata holds the last persisted status. Restore maps it to `stopped` (or keeps `needsYou(crashed)`
and `needsYou(error)`). Log records written after the last metadata write are still in the log.

## Control channel (D17, P6)

- `<root>/control.sock`: the Unix socket of `Sylvr ctl`, mode 0600, in the 0700 root. It is bound only while the app
  holds the lock. At start a socket file left by a crash is replaced; a file of another kind at the path is refused and
  kept. The app removes it on quit, unless a different file has replaced it.
- The metadata key `control` (optional, format version 1 is unchanged) holds the origin of a session started through the
  channel: `{"callerSession": "<uuid>"}`, or `{}` when no caller was detected. Absent for sessions started in the UI.
- Log records: a `userMessage` may carry `control` (the same origin), and a resume through the channel logs the host
  notice `host.resumedFromControl`. Older versions skip the unknown key.

## Open points

- The project `CLAUDE.md` is still loaded by the CLI in S5 (S4 run 3). This is documentation only: project settings are
  not loaded (D13), but the project instructions are.
- Logs above 16 MiB show only their tail. Loading older entries on demand is a later phase (GitHub issue #8).
- Leftover temporary metadata files and orphan logs are removed at restore when older than one hour (S6).
