# Mitschnitt-Gerüst (S0)

Zeichnet die Schnittstellen von Claude Code (`claude -p`, stream-json) und agy (stream-json und acp) auf.
Die Läufe starten **nur** in der Sandbox `/private/tmp/claude-NNN/s/000000000000/scratchpad/s0-sandbox`, nie im Repo.
Rohdaten landen in `/private/tmp/claude-NNN/s/000000000000/scratchpad/s0-raw/` und werden nie committet.
Die Bereinigung dazu macht `redact.py`.

## Befehle

Selbsttest (ohne echte CLI, nur Standardbibliothek):

```bash
cd /Users/x/projects/agent-monitor-wip && python3 -I -m unittest discover -s scripts/capture -p 'test_*.py' -v
```

Trockenlauf (zeigt die argv, startet nichts):

```bash
cd /Users/x/projects/agent-monitor-wip && python3 -I scripts/capture/capture.py --provider claude --scenario permission_allow --dry-run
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

Bei mehreren Befunden gewinnt der in dieser Reihenfolge erste: 6, 2, 3, 5, 4, 0.

## Konfiguration

`scripts/capture/config.json`:

- `budget_cap_usd`: Summe über einen `run_all`-Lauf, `0` schaltet die Kappe aus.
- `max_budget_usd_per_run`: wird als `--max-budget-usd` an `claude` übergeben.
- `default_timeout_s`, `max_attempts`: Standardwerte für Timeout und Versuche.

Fehlende Schlüssel werden mit den Standardwerten aus `capture.py` gefüllt.

## Hinweise

- `--extra-arg` funktioniert nur in der Gleichheitsform: `--extra-arg=--flag` bzw. `--extra-arg=WERT`.
- Claude-Freigaben laufen über `--permission-prompts host --permission-prompt-tool stdio`. Ohne `--permission-prompt-tool stdio` lehnt Claude 2.1.318 die Freigabe direkt ab.
- Claude läuft standardmäßig isoliert (`--setting-sources project --strict-mcp-config --disable-slash-commands`). `--real-config` entfernt genau diese drei Flags und ist nur für den vergleichenden Lauf gedacht.
- `--dangerously-skip-permissions`, `--bare` und `bypassPermissions` kommen nie vor.
