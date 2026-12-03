# Mitschnitt-Gerüst (S0)

Zeichnet die Schnittstellen von Claude Code (`claude -p`, stream-json) und agy (stream-json und acp) auf.
Die Läufe starten **nur** in der Sandbox `$S0_SANDBOX_ROOT`, nie im Repo.
Rohdaten landen in `$S0_RAW_ROOT/` und werden nie committet.
Unless set, the defaults are `<Temp>/agent-monitor-whip/s0-sandbox` and `<Temp>/agent-monitor-whip/s0-raw`.
`<Temp>` is `tempfile.gettempdir()`, on macOS a folder below `/var/folders/`.
To print the effective values (from the repository root):

```bash
python3 -I -c 'import sys; sys.path.insert(0, "scripts/capture"); import capture; print(capture.SANDBOX_ROOT); print(capture.RAW_ROOT)'
```
Die Bereinigung dazu macht `redact.py`.

## Befehle

Selbsttest (ohne echte CLI, nur Standardbibliothek):

```bash
cd "$(git rev-parse --show-toplevel)" && python3 -I -m unittest discover -s scripts/capture -p 'test_*.py' -v
```

Trockenlauf (zeigt die argv, startet nichts):

```bash
cd "$(git rev-parse --show-toplevel)" && python3 -I scripts/capture/capture.py --provider claude --scenario permission_allow --dry-run
```

Alle Szenarien eines Providers (echte CLI, kostet Subscription-Kontingent):

```bash
bash scripts/capture/run_all.sh claude
bash scripts/capture/run_all.sh agy-stream --model MODELL
```

Einzelner Lauf, optional mit `--tag` (Dateistamm `szenario__tag`):

```bash
python3 -I scripts/capture/capture.py --provider claude --scenario permission_allow --tag pc4
```

`run_all.sh` nimmt zusätzlich `--only a,b` (Filter) und `--budget-cap X` entgegen.

## Exit-Codes

| Code | Bedeutung |
|---|---|
| 0 | Alles in Ordnung |
| 2 | Guard: Pfad oder Name ungültig, Szenario/Provider unbekannt, `resume` ohne Session-ID |
| 3 | Timeout (`--timeout`, Standard 120 s) |
| 4 | Erwarteter Marker fehlt |
| 5 | Frühes Ende: EOF vor dem Turn-Ende |
| 6 | Repo wurde während des Laufs verändert (Abbruch von `run_all.sh`) |
| 7 | Harness-Fehler (Exception im Harness): der Prozess wird trotzdem beendet und abgeräumt |
| 8 | Anmeldung fehlt (`agy acp` meldet einen Auth-Fehler bei `session/new` oder `session/prompt`). `run_all.sh` bricht sofort ab, ohne Wiederholung, mit Exit 8 |

Bei mehreren Befunden gewinnt der in dieser Reihenfolge erste: 6, 7, 8, 2, 3, 5, 4, 0.

## Konfiguration

`scripts/capture/config.json`:

- `budget_cap_usd`: Summe über einen `run_all`-Lauf, `0` schaltet die Kappe aus.
- `max_budget_usd_per_run`: wird als `--max-budget-usd` an `claude` übergeben.
- `default_timeout_s`, `max_attempts`: Standardwerte für Timeout und Versuche.

Fehlende Schlüssel werden mit den Standardwerten aus `capture.py` gefüllt.

## Hinweise

- `--extra-arg` funktioniert nur in der Gleichheitsform: `--extra-arg=--flag` bzw. `--extra-arg=WERT`.
- Claude-Freigaben laufen über `--permission-prompts host --permission-prompt-tool stdio`. Ohne `--permission-prompt-tool stdio` lehnt Claude 2.1.318 die Freigabe direkt ab.
- Claude läuft standardmäßig isoliert (`--setting-sources project --strict-mcp-config --disable-slash-commands`). `--real-config` entfernt genau diese drei Flags und ist nur für den vergleichenden Lauf gedacht. Damit umgeht er den Wächter über Allow-Regeln aus den User-Settings (`~/.claude/settings.json`), weil diese Regeln dann ohne Isolation greifen. Er ist nur für die realcfg-Probe gedacht und nicht für reguläre Mitschnitte.
- `--dangerously-skip-permissions`, `--bare` und `bypassPermissions` kommen nie vor. Zusatz-Argumente lehnt der Harness mit Exit 2 ab, auch im `--dry-run`, wenn sie eine dieser Listen treffen:
  - `FORBIDDEN_FLAGS` (exakter Flag-Name vor dem `=`): `--bare`, `--add-dir`, `--settings`, `--mcp-config`, `--allowedTools`, `--allowed-tools`, `--permission-mode`, `--permission-prompt-tool`, `--setting-sources`, `--plugin-dir`, `--agents`, `--mode`, `--strict-mcp-config`, `--disable-slash-commands`, `--max-budget-usd`.
  - `FORBIDDEN_SUBSTRINGS` (irgendwo im Argument): `--dangerously`, `--allow-dangerously-skip-permissions`, `bypassPermissions`.
  - Begründung: Diese Flags steuern Isolation, Freigaben und Kosten. Sie gehören nur in `scenarios.json` und in die Basis-argv von `build_argv`, nie in `--extra-arg`. Die Prüfung gilt nur für `--extra-arg`, nicht für `scenarios.json`. Die Liste ist bewusst eng: im Zweifel lehnt der Harness ab.
- `--ta x` wird abgelehnt (argparse, Exit 2), weil `allow_abbrev` ausgeschaltet ist. Lange Optionen müssen vollständig angegeben werden.
- Hinweis zu den Proben aus Task 5: `--extra-arg=--setting-sources` und `--extra-arg=--permission-mode=...` sind seit Task 5d nicht mehr möglich (Exit 2). `--extra-arg=--safe-mode` und `--extra-arg=--model` bleiben erlaubt.
- Die Rohdaten von `agy-acp` liegen als `.jsonl`, alle anderen Provider als `.ndjson`.
- `run_all.sh` lehnt `--tag` und `--raw-dir` ab (Exit 2). Einzelläufe mit `capture.py` sind dafür gedacht.
- `agy-stream` hat keine Freigabeprüfung im Harness (Befund L2 in `tasks/s0-findings.md`, Abschnitt „Harness-Grenzen“). Die Freigabe-Regeln `allow_command` und `acp_allow_kinds` gelten nur für `claude` und `agy-acp`.
- `redact.py` verlangt eine Deny-Datei (Standard `~/.config/agent-monitor-whip/redact-deny.txt`). Ohne sie bricht es mit Exit 1 ab, außer mit `--no-deny-file`. `--map-file` darf nicht im Repo liegen (Exit 2). Eingabedateien mit `__` im Namen (Probe-Läufe mit `--tag`) werden nicht als Testdaten zugelassen (Exit 1).
