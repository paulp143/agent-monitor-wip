# Sylvr (agent-monitor-whip) – notes for agents

Native macOS app (Swift/SwiftUI) that hosts and monitors Claude Code and agy agents as child processes.
- Goal and scope: [docs/intent/agent-monitor-whip.md](docs/intent/agent-monitor-whip.md)
- Binding decisions D1–D13: [docs/spec/v1-decisions.md](docs/spec/v1-decisions.md). They take precedence over the intent where they conflict.
- Event model and session status (Core, protocol-neutral): [docs/spec/event-model.md](docs/spec/event-model.md)
- CLI interfaces (created in S0): `docs/spec/cli-interfaces.md`

## Build and test
- Build: `scripts/build.sh` (Debug), for Release `CONFIGURATION=Release scripts/build.sh`.
- Test: `scripts/test.sh`. A single suite: `scripts/test.sh -only-testing:AgentMonitorCoreTests/ProjectTests`.
- Output is terse. On failure, the error lines and the path to the full log go to stderr.
  Log and `.xcresult` are stored per invocation under `.build/runs/<time>-<PID>-<kind>/`. The last 20 runs are kept.
- The scripts are parallel-safe: several agents may call `scripts/build.sh` and `scripts/test.sh` at the same time.
  xcodebuild runs under the lock `.build/xcodebuild.lock` (`lockf`). Another run waits at most `AMW_LOCK_TIMEOUT_S` seconds (default 900), otherwise exit 75.
- `scripts/test.sh` first runs the shell tests in `scripts/tests/`. Put new shell tests there and add them to `test.sh`.
- All build products live in `.build/` (gitignored). The app is at `.build/DerivedData/Build/Products/Debug/Sylvr.app` (target `AgentMonitorWhip`, product name `Sylvr`; the data folder keeps its name, see D6).
- Before every commit, `scripts/build.sh && scripts/test.sh` must be green. Exception: a deliberately red test commit in the TDD flow when the plan calls for it.
- The Python capture harness from S0 is independent of the app. Its tests: `python3 -I -m unittest discover -s scripts/capture -p 'test_*.py' -v`.
- D11 smoke check: `scripts/smoke-spawn.sh` and `CONFIGURATION=Release scripts/smoke-spawn.sh` build the app, check the hardened runtime flag (and no `get-task-allow` in Release) and spawn `/bin/echo` from a copy of the signed bundle via `--spawn-smoke`. Run both before committing changes to signing settings, `Config/`, `App/SpawnSmoke.swift` or `Core/ProcessHosting/`. CI does not run them yet (follow-up on feat/ci).
- Control guard: `scripts/check-control.sh` (run by `scripts/test.sh`) checks that `Core/Control` opens no network sockets and never answers approvals, changes rules or trust, or deletes; `App/` opens no network listener. Never loosen a pattern to make it pass.
- Fixture leak check: `scripts/check-fixtures.sh` (run by `scripts/test.sh`) checks `Tests/Fixtures/` for home and temp paths, e-mail addresses, unredacted UUIDs, the private deny list, probe file names and invalid JSON lines. Never loosen a pattern to make it pass.

## Module layout
| Folder | Target | Contents |
|---|---|---|
| `App/` | `AgentMonitorWhip` (app) | SwiftUI views, app lifecycle. May import anything. |
| `Core/` | `AgentMonitorCore` (framework) | Platform-independent logic: models, protocol parsers, rules, storage. |
| `Core/Claude/` | `AgentMonitorCore` (framework) | Claude Code adapter: stream-json mapper, stdin encoder, launch argv, session. Spec: `docs/spec/claude-adapter.md`. |
| `Core/Support/` | `AgentMonitorCore` (framework) | Small Core helpers without a domain meaning (`Broadcast`, event fan-out, credential redaction, protected folders). |
| `Core/Control/` | `AgentMonitorCore` (framework) | Agent control channel (D17, spec `docs/spec/agent-control.md`): wire protocol, Unix socket server and client, the policy service over `SessionStore`, the `Sylvr ctl` command line, sidebar order of CLI sessions. |
| `Core/Transcript/` | `AgentMonitorCore` (framework) | Chat model folded from the session log: transcript, line diff, Markdown blocks. |
| `Core/Persistence/` | `AgentMonitorCore` (framework) | Session storage: directory and lock, JSONL log, metadata file. Rules: `docs/spec/storage.md`. |
| `App/Model/` | `AgentMonitorWhip` (app) | `AppModel` (view state and commands on `SessionStore`), app environment and data folder. |
| `App/Views/` | `AgentMonitorWhip` (app) | SwiftUI views: sidebar, chat, composer, transcript items, approval and question cards. |
| `App/Notifications/` | `AgentMonitorWhip` (app) | macOS notifications and the Dock badge (`UserNotifications`, App only). |
| `Tests/CoreTests/` | `AgentMonitorCoreTests` | Unit tests for Core with Swift Testing. |
| `Tests/Fixtures/` | no target | Redacted CLI recordings from S0. Tests load them by path relative to `#filePath`. |
| `Config/` | no target | Code-signing entitlements, referenced by `CODE_SIGN_ENTITLEMENTS` (not a synchronized group). |

## Conventions
- **Language:** docs, code comments, docstrings, test names and descriptions, script and tool output, commit messages, issues and PRs are English. Only user-facing app UI text (e.g. in `App/ContentView.swift`) is German.
- **New files** simply go into the matching folder. The folders are synchronized groups; `project.pbxproj` is NOT edited for that.
  - Only new targets or build settings change the pbxproj. Then edit it by hand, continue the IDs in the `A1F0…` scheme and run `plutil -lint` and `xcodebuild -list` afterwards.
- **Swift 6** with strict concurrency, warnings are errors. No `@unchecked Sendable`, `nonisolated(unsafe)` or `@preconcurrency` without a justification in a comment.
- The app target is `@MainActor`-isolated by default, Core is not. Public Core types are `Sendable`.
- **Core imports no UI frameworks** (SwiftUI, SwiftUICore, AppKit, UIKit, Cocoa). `scripts/check-core-imports.sh` enforces this.
  - Platform access is defined as protocols in Core. Implementations that only need Foundation or Darwin (`posix_spawn`, pipes, `FileManager`) may live in Core and are tested there.
  - Implementations that need an app bundle or UI frameworks (UserNotifications, AppKit, SwiftUI) live in App. Core tests run without a host app.
- **Tests are mandatory** for all Core logic. The framework is Swift Testing (`import Testing`, `@Test`, `#expect`), not XCTest.
  - Swift Testing runs tests in parallel. A test that creates files uses its own directory with a UUID in its name and removes it with `defer`. No fixed paths like `/tmp/demo`.
  - Tests that start child processes use only fake children (`/bin/sh -c`, `/bin/cat`, …) and the `.reapsChildProcesses` suite trait, so no process outlives its test. Never start the real `claude` or `agy` in tests.
- **Project paths are canonical (D10):** `Project(directory:)` resolves via `realpath(3)`, never via `URL.resolvingSymlinksInPath()` (that strips `/private`). Stored paths are not normalized again when loaded.
- **No external dependencies:** no SPM packages, no CocoaPods, no Homebrew tools in the build.
- **No App Sandbox.** Signing is ad hoc by default (`AMW_SIGN_IDENTITY = -` in `Config/Signing.xcconfig`), without a team. A local developer may set `AMW_SIGN_IDENTITY` to a keychain certificate in `Config/Local.xcconfig` (not in git; D11 amendment 2026-12-06).
- **Hardened Runtime is on for the app (D11).** The only entitlement is `com.apple.security.cs.disable-library-validation` in `Config/AgentMonitorWhip.entitlements`: without a Team ID, library validation rejects the embedded ad-hoc-signed `AgentMonitorCore.framework` (dyld: "different Team IDs").
  - Debug sets `OTHER_CODE_SIGN_FLAGS = $(inherited) --options=runtime`, because Xcode omits the runtime flag for ad-hoc `-Onone` builds (verified with Xcode 27.2: without it the Debug signature is `flags=0x2(adhoc)`).
  - Release sets `CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO`, so it carries no `get-task-allow` (that would allow `DYLD_*` injection again).
  - Do not add entitlements without amending D11.
- The deployment target is macOS 26.0.
- Never commit files from `.build/` or raw recordings from `$S0_RAW_ROOT`.
