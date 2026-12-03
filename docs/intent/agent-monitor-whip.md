# Statement of Intent: agent-monitor-whip

Status: bestätigt (explizites "ja" des Users)

## Outcome
Eine native Mac-App (Swift/SwiftUI), die alle laufenden Claude-Code- und Antigravity-(`agy`)-Agents in einer Liste nach Projekt zeigt, den Agent markiert, der den User gerade braucht, und ihn direkt zu diesem Agent bringt. Der User steuert die Agents über eine Chat-Ansicht mit gerendertem Markdown.

## User
Der User selbst, als Solo-Entwickler, der mehrere Agents parallel über verschiedene Projekte laufen lässt.

## Why now
Der User verliert den Überblick über parallele Agents und übersieht, wann ein Agent auf ihn wartet. Übersehen ist schlimmer als ein Fehlalarm.

## Success
- Die App zeigt sofort alle Agents mit Status.
- Bei einer Freigabe-Anfrage kommt eine macOS-Notification. Der User antwortet oder gibt direkt frei.
- Chats bleiben nach dem Schließen der App erhalten und lassen sich fortsetzen.

## Constraint
- Null Setup pro Tool: Der Monitor startet und hostet die Agents selbst (als Kindprozesse im strukturierten Modus, siehe [D1](../spec/v1-decisions.md)), keine Hooks oder Konfiguration pro Tool.
- Gefährliche Aktionen fragen immer nach. Es gibt eine feste Sperrliste, die auch durch Auto-Regeln nicht umgangen wird. Sie ist voreingestellt und nur erweiterbar, nicht verkleinerbar.

## Version 1 Umfang
- Tools: Claude Code und Antigravity (`agy`)
- Ordnung: flache Liste aller Sessions, gruppiert nach Projekt, frei benennbare Chats
- Chat-Ansicht mit gerendertem Markdown. Tool-Aufrufe, Denkschritte, Diffs und Todos sind einklappbar.
- Freigaben per Button, mit optionalen Auto-Regeln pro Agent oder Projekt und fester Sperrliste
- Text an Agents senden, Agents starten und stoppen
- Speichern und Fortsetzen von Sessions
- macOS-Notifications

## Out of scope (Version 1)
- Web-Dashboard auf localhost (folgt später, mit Notifications)
- Pipeline-Automatik (Plan, Review, Build, Launch) und Ticket-Ebene
- Codex
- Gemini CLI (veraltet)
- VS-Code-Extension (folgt später als zweiter Zugang)
- Cloud-Sync, Team-Funktionen

## Offen (für die Spec)
- Genaue Schnittstelle der Antigravity-CLI (`agy`): Ob und wie sie strukturierten Output und Freigaben liefert.
- Konkreter Inhalt der Sperrliste.
- Speicherformat für Sessions und Verlauf.
