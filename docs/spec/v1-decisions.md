# v1-Entscheidungen: agent-monitor-whip

Ergänzt den Intent ([../intent/agent-monitor-whip.md](../intent/agent-monitor-whip.md)). Bei Widerspruch gilt dieses Dokument, weil es später vom User bestätigt wurde (2026-12-03).

## D1: Anbindung der CLIs über einen strukturierten Modus statt Pseudo-Terminal
Die App startet und hostet jeden Agent selbst als Kindprozess und spricht mit ihm über stdin/stdout im strukturierten Modus (NDJSON). Ein Pseudo-Terminal gibt es nicht. Hooks oder Konfiguration pro Tool braucht es weiterhin nicht.
- Claude Code: `claude -p --input-format stream-json --output-format stream-json`. Freigaben laufen über `--permission-prompts host`.
- Antigravity: `agy -p --input-format stream-json --output-format stream-json` oder `agy acp` (Agent Client Protocol). Welche der beiden Varianten, entscheidet S0 anhand der Frage, wo Freigaben strukturiert ankommen.
- Die genauen Formate werden in S0 verifiziert und dokumentiert, nicht angenommen.

## D2: Sichtbar sind nur Agents, die die App selbst verwaltet
v1 zeigt nur Agents, die die App gestartet oder fortgesetzt hat. Agents, die extern im Terminal gestartet wurden, sind nicht sichtbar.

## D3: Wann ein Agent den User braucht
Der Status „braucht dich“ (Markierung in der Liste und macOS-Notification) wird ausgelöst durch:
- eine Freigabe-Anfrage
- das Ende eines Turns (der Agent wartet auf Eingabe)
- einen Absturz oder Fehler (Prozess unerwartet beendet oder Fehler-Event)
- eine Rückfrage des Agents an den User, sofern die CLI sie strukturiert meldet

## D4: Was ein Projekt ist
Ein Projekt ist das Arbeitsverzeichnis des Agents, sein Anzeigename ist der Ordnername. Den Ordner wählt der User beim Start.

## D5: Verhalten beim Beenden der App
Beim Beenden stoppt die App alle Agents sauber. Beim nächsten Start erscheinen sie als pausiert und lassen sich über die Resume-Funktion der CLI fortsetzen (`claude --resume <id>`, `agy --conversation <id>`).

## D6: Speicherung
- Pro Session eine JSONL-Datei mit den normalisierten Events, dazu Metadaten (Name, Projektpfad, Agent-Typ, Session-ID der CLI, Status).
- Ablageort: `~/Library/Application Support/agent-monitor-whip/`.
- Fortgesetzt wird über die Session-ID der jeweiligen CLI.

## D7: Auto-Regeln
- Eine Regel besteht aus dem Tool-Namen und optional einem Glob-Muster auf Befehl oder Pfad.
- Eine Regel gilt pro Projekt oder pro Agent-Typ.
- Die einzige Aktion einer Regel ist „erlauben“.
- Die Sperrliste wird immer zuerst geprüft und gewinnt: Was auf ihr steht, fragt immer nach.
- Den Inhalt der Sperrliste legt S7 als Entwurf vor, der User bestätigt ihn.

## D8: Technischer Rahmen
- Ab macOS 26, Swift/SwiftUI.
- Xcode-Projekt mit drei Targets: App, Core-Framework, Tests. Gebaut wird per `xcodebuild`.
- Keine externen Abhängigkeiten.
- Keine App Sandbox, weil sie das Starten der CLIs verhindert.
- Lokal signiert, keine Verteilung über den App Store.

## D9: Todos (2026-12-03)
Die Chat-Ansicht zeigt Todos einklappbar an, sofern die jeweilige CLI sie strukturiert liefert, z. B. als ACP-`plan`-Update bei agy.
Claude Code 2.1.318 hat im `-p`/stream-json-Modus kein Todo-Tool; Beleg in `tasks/s0-findings.md`.
Bei Claude bleibt der Todo-Bereich daher leer, bis es eine Quelle gibt.

## D10: Projekt-Identität kanonisch (2026-12-03, ergänzt D4)
Der Projektpfad wird kanonisch über `realpath(3)` bestimmt. Symlinks werden aufgelöst, `/tmp/x` und `/private/tmp/x` sind also dasselbe Projekt. Existiert der Pfad nicht, wird er nur lexikalisch normalisiert.
Grund: Claude Code und agy melden ihr Arbeitsverzeichnis immer als physischen Pfad.
Persistierte Pfade (D6) werden beim Laden nicht erneut normalisiert.

## D11: Hardened Runtime ab S3 (2026-12-03, ergänzt D8)
Die Hardened Runtime wird mit S3 eingeschaltet (`ENABLE_HARDENED_RUNTIME = YES`), dem Schritt, in dem die App erstmals Agent-Prozesse startet.
Das Starten von Kindprozessen bleibt damit möglich. Code-Injection per DYLD wird blockiert.
Hinweis: Agents erben die TCC-Rechte der App, deshalb bekommt die App keinen Full Disk Access.
