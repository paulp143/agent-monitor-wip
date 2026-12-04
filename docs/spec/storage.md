# Session storage (S5)

Where and how the app keeps sessions: the directory, the file rules, the lock, redaction, restore, and what happens on
quit and on a crash. Binding decisions: D5 (quit and restore), D6 (storage), D10 (canonical project paths), D11
(hardened runtime). Source: `Core/Persistence/`, `Core/Support/`, `Core/Session/SessionStore.swift`.

## Directory

- Root: `~/Library/Application Support/agent-monitor-whip/` (D6). A Debug run may use `--data-root <path>` (Q8, compiled out
  in Release).
- `<root>/.lock`: the lock file of the running app instance.
- `<root>/sessions/`: one `<uuid>.jsonl` (the log) and one `<uuid>.json` (the metadata) per session.
- Leftover `<uuid>.json.<UUID>.tmp` files are ignored on load and not deleted in S5.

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

## Open points

- The project `CLAUDE.md` is still loaded by the CLI in S5 (S4 run 3). This is documentation only: project settings are
  not loaded (D13), but the project instructions are.
- Large logs load slowly. Log size limits are S6.
- Leftover temporary metadata files are kept until S6.
