# agent-monitor-whip – notes for agents

Native macOS app (Swift/SwiftUI) that hosts and monitors Claude Code and agy agents as child processes.
- Goal and scope: [docs/intent/agent-monitor-whip.md](docs/intent/agent-monitor-whip.md)
- Binding decisions D1–D11: [docs/spec/v1-decisions.md](docs/spec/v1-decisions.md). They take precedence over the intent where they conflict.
- CLI interfaces (created in S0): `docs/spec/cli-interfaces.md`

## Build and test
- Build: `scripts/build.sh` (Debug), for Release `CONFIGURATION=Release scripts/build.sh`.
- Test: `scripts/test.sh`. A single suite: `scripts/test.sh -only-testing:AgentMonitorCoreTests/ProjectTests`.
- Output is terse. On failure, the error lines and the path to the full log go to stderr.
  Log and `.xcresult` are stored per invocation under `.build/runs/<time>-<PID>-<kind>/`. The last 20 runs are kept.
- The scripts are parallel-safe: several agents may call `scripts/build.sh` and `scripts/test.sh` at the same time.
  xcodebuild runs under the lock `.build/xcodebuild.lock` (`lockf`). Another run waits at most `AMW_LOCK_TIMEOUT_S` seconds (default 900), otherwise exit 75.
- `scripts/test.sh` first runs the shell tests in `scripts/tests/`. Put new shell tests there and add them to `test.sh`.
- All build products live in `.build/` (gitignored). The app is at `.build/DerivedData/Build/Products/Debug/AgentMonitorWhip.app`.
- Before every commit, `scripts/build.sh && scripts/test.sh` must be green. Exception: a deliberately red test commit in the TDD flow when the plan calls for it.
- The Python capture harness from S0 is independent of the app. Its tests: `python3 -I -m unittest discover -s scripts/capture -p 'test_*.py' -v`.

## Module layout
| Folder | Target | Contents |
|---|---|---|
| `App/` | `AgentMonitorWhip` (app) | SwiftUI views, app lifecycle. May import anything. |
| `Core/` | `AgentMonitorCore` (framework) | Platform-independent logic: models, protocol parsers, rules, storage. |
| `Tests/CoreTests/` | `AgentMonitorCoreTests` | Unit tests for Core with Swift Testing. |
| `Tests/Fixtures/` | no target | Redacted CLI recordings from S0. Tests load them by path relative to `#filePath`. |

## Conventions
- **Language:** docs, code comments, docstrings, test names and descriptions, script and tool output, commit messages, issues and PRs are English. Only user-facing app UI text (e.g. in `App/ContentView.swift`) is German.
- **New files** simply go into the matching folder. The folders are synchronized groups; `project.pbxproj` is NOT edited for that.
  - Only new targets or build settings change the pbxproj. Then edit it by hand, continue the IDs in the `A1F0…` scheme and run `plutil -lint` and `xcodebuild -list` afterwards.
- **Swift 6** with strict concurrency, warnings are errors. No `@unchecked Sendable`, `nonisolated(unsafe)` or `@preconcurrency` without a justification in a comment.
- The app target is `@MainActor`-isolated by default, Core is not. Public Core types are `Sendable`.
- **Core imports no UI frameworks** (SwiftUI, SwiftUICore, AppKit, UIKit, Cocoa). `scripts/check-core-imports.sh` enforces this.
  - Platform access is defined as protocols in Core. Implementations that only need Foundation (`Process`, `Pipe`, `FileManager`) may live in Core and are tested there.
  - Implementations that need an app bundle or UI frameworks (UserNotifications, AppKit, SwiftUI) live in App. Core tests run without a host app.
- **Tests are mandatory** for all Core logic. The framework is Swift Testing (`import Testing`, `@Test`, `#expect`), not XCTest.
  - Swift Testing runs tests in parallel. A test that creates files uses its own directory with a UUID in its name and removes it with `defer`. No fixed paths like `/tmp/demo`.
- **Project paths are canonical (D10):** `Project(directory:)` resolves via `realpath(3)`, never via `URL.resolvingSymlinksInPath()` (that strips `/private`). Stored paths are not normalized again when loaded.
- **No external dependencies:** no SPM packages, no CocoaPods, no Homebrew tools in the build.
- **No App Sandbox** and no entitlements file. Hardened Runtime is off until S3 (D11). Signing is ad hoc ("Sign to Run Locally", `CODE_SIGN_IDENTITY = "-"`), without a team.
- The deployment target is macOS 26.0.
- Never commit files from `.build/` or raw recordings from `$S0_RAW_ROOT`.
