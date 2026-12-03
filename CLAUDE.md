# agent-monitor-whip – Hinweise für Agents

Native macOS-App (Swift/SwiftUI), die Claude-Code- und agy-Agents als Kindprozesse hostet und überwacht.
- Ziel und Umfang: [docs/intent/agent-monitor-whip.md](docs/intent/agent-monitor-whip.md)
- Verbindliche Entscheidungen D1–D9: [docs/spec/v1-decisions.md](docs/spec/v1-decisions.md). Sie gelten bei Widerspruch zum Intent.
- CLI-Schnittstellen (entsteht in S0): `docs/spec/cli-interfaces.md`

## Bauen und Testen
- Bauen: `scripts/build.sh` (Debug), für Release `CONFIGURATION=Release scripts/build.sh`.
- Testen: `scripts/test.sh`. Eine einzelne Suite: `scripts/test.sh -only-testing:AgentMonitorCoreTests/ProjectTests`.
- Die Ausgabe ist knapp. Bei Fehlern stehen die Fehlerzeilen und der Pfad zum vollen Log (`.build/logs/`) auf stderr.
- Alle Build-Produkte liegen in `.build/` (gitignored). Die App liegt unter `.build/DerivedData/Build/Products/Debug/AgentMonitorWhip.app`.
- Vor jedem Commit müssen `scripts/build.sh && scripts/test.sh` grün sein. Ausnahme: ein bewusst roter Test-Commit im TDD-Ablauf, wenn der Plan ihn vorsieht.
- Der Python-Capture-Harness aus S0 ist unabhängig von der App. Seine Tests: `python3 -I -m unittest discover -s scripts/capture -p 'test_*.py' -v`.

## Modul-Layout
| Ordner | Target | Inhalt |
|---|---|---|
| `App/` | `AgentMonitorWhip` (App) | SwiftUI-Views, App-Lebenszyklus. Darf alles importieren. |
| `Core/` | `AgentMonitorCore` (Framework) | Plattformunabhängige Logik: Modelle, Protokoll-Parser, Regeln, Speicherung. |
| `Tests/CoreTests/` | `AgentMonitorCoreTests` | Unit-Tests für Core mit Swift Testing. |
| `Tests/Fixtures/` | kein Target | Bereinigte CLI-Mitschnitte aus S0. Tests laden sie per Pfad relativ zu `#filePath`. |

## Konventionen
- **Neue Dateien** legst du einfach in den passenden Ordner. Die Ordner sind synchronisierte Gruppen, `project.pbxproj` wird dafür NICHT bearbeitet.
  - Nur neue Targets oder Build-Settings ändern die pbxproj. Dann von Hand, die IDs im Schema `A1F0…` fortführen und danach `plutil -lint` und `xcodebuild -list` ausführen.
- **Swift 6** mit strikter Concurrency, Warnungen gelten als Fehler. Kein `@unchecked Sendable`, `nonisolated(unsafe)` oder `@preconcurrency` ohne Begründung im Kommentar.
- Das App-Target ist standardmäßig `@MainActor`-isoliert, Core nicht. Öffentliche Core-Typen sind `Sendable`.
- **Core importiert keine UI-Frameworks** (SwiftUI, AppKit, UIKit, Cocoa). `scripts/check-core-imports.sh` erzwingt das.
  - Plattformzugriffe stehen als Protokolle in Core. Implementierungen, die nur Foundation brauchen (`Process`, `Pipe`, `FileManager`), dürfen in Core liegen und werden dort getestet.
  - Implementierungen, die ein App-Bundle oder UI-Frameworks brauchen (UserNotifications, AppKit, SwiftUI), liegen in App. Core-Tests laufen ohne Host-App.
- **Tests sind Pflicht** für jede Core-Logik. Framework ist Swift Testing (`import Testing`, `@Test`, `#expect`), nicht XCTest.
- **Keine externen Abhängigkeiten:** keine SPM-Pakete, kein CocoaPods, keine Homebrew-Tools im Build.
- **Keine App Sandbox** und keine Entitlements-Datei. Hardened Runtime ist aus. Signiert wird ad hoc („Sign to Run Locally“, `CODE_SIGN_IDENTITY = "-"`), ohne Team.
- Deployment-Target ist macOS 26.0.
- Doku, Kommentare und Commit-Messages dürfen deutsch sein.
- Nie Dateien aus `.build/` oder Rohmitschnitte aus dem Scratchpad committen.
