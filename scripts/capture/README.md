# Capture scaffold (S0)

Records the interfaces of Claude Code (`claude -p`, stream-json) and agy (stream-json and acp).
The runs start **only** in the sandbox `$S0_SANDBOX_ROOT`, never in the repo.
Raw data goes to `$S0_RAW_ROOT/` and is never committed.
Unless set, the defaults are `<Temp>/agent-monitor-whip/s0-sandbox` and `<Temp>/agent-monitor-whip/s0-raw`.
`<Temp>` is `tempfile.gettempdir()`, on macOS a folder below `/var/folders/`.
To print the effective values (from the repository root):

```bash
python3 -I -c 'import sys; sys.path.insert(0, "scripts/capture"); import capture; print(capture.SANDBOX_ROOT); print(capture.RAW_ROOT)'
```
The redaction for this is done by `redact.py`.

## Commands

Self-test (without a real CLI, standard library only):

```bash
cd "$(git rev-parse --show-toplevel)" && python3 -I -m unittest discover -s scripts/capture -p 'test_*.py' -v
```

Dry run (shows the argv, starts nothing):

```bash
cd "$(git rev-parse --show-toplevel)" && python3 -I scripts/capture/capture.py --provider claude --scenario permission_allow --dry-run
```

All scenarios of one provider (real CLI, uses subscription quota):

```bash
bash scripts/capture/run_all.sh claude
bash scripts/capture/run_all.sh agy-stream --model MODELL
```

Single run, optionally with `--tag` (file stem `szenario__tag`):

```bash
python3 -I scripts/capture/capture.py --provider claude --scenario permission_allow --tag pc4
```

`run_all.sh` additionally accepts `--only a,b` (filter) and `--budget-cap X`.

## Exit-Codes

| Code | Meaning |
|---|---|
| 0 | All good |
| 2 | Guard: path or name invalid, scenario/provider unknown, `resume` without session ID |
| 3 | Timeout (`--timeout`, default 120 s) |
| 4 | Expected marker missing |
| 5 | Early end: EOF before the end of the turn |
| 6 | Repo was changed during the run (abort of `run_all.sh`) |
| 7 | Harness error (exception in the harness): the process is still terminated and cleaned up |
| 8 | Sign-in missing (`agy acp` reports an auth error at `session/new` or `session/prompt`). `run_all.sh` aborts immediately, without retry, with exit 8 |

With several findings, the first in this order wins: 6, 7, 8, 2, 3, 5, 4, 0.

## Configuration

`scripts/capture/config.json`:

- `budget_cap_usd`: total over one `run_all` run, `0` turns the cap off.
- `max_budget_usd_per_run`: passed as `--max-budget-usd` to `claude`.
- `default_timeout_s`, `max_attempts`: default values for timeout and attempts.

Missing keys are filled with the default values from `capture.py`.

## Notes

- `--extra-arg` works only in the equals form: `--extra-arg=--flag` or `--extra-arg=WERT`.
- Claude approvals run via `--permission-prompts host --permission-prompt-tool stdio`. Without `--permission-prompt-tool stdio`, Claude 2.1.318 rejects the approval directly.
- Claude runs isolated by default (`--setting-sources project --strict-mcp-config --disable-slash-commands`). `--real-config` removes exactly these three flags and is only intended for the comparison run. It thereby bypasses the guard via allow rules from the user settings (`~/.claude/settings.json`), because these rules then apply without isolation. It is intended only for the realcfg probe and not for regular captures.
- `--dangerously-skip-permissions`, `--bare` and `bypassPermissions` never occur. The harness rejects extra arguments with exit 2, also in `--dry-run`, if they match one of these lists:
  - `FORBIDDEN_FLAGS` (exact flag name before the `=`): `--bare`, `--add-dir`, `--settings`, `--mcp-config`, `--allowedTools`, `--allowed-tools`, `--permission-mode`, `--permission-prompt-tool`, `--setting-sources`, `--plugin-dir`, `--agents`, `--mode`, `--strict-mcp-config`, `--disable-slash-commands`, `--max-budget-usd`.
  - `FORBIDDEN_SUBSTRINGS` (anywhere in the argument): `--dangerously`, `--allow-dangerously-skip-permissions`, `bypassPermissions`.
  - Reason: These flags control isolation, approvals and costs. They belong only in `scenarios.json` and in the base argv of `build_argv`, never in `--extra-arg`. The check applies only to `--extra-arg`, not to `scenarios.json`. The list is deliberately narrow: in case of doubt the harness rejects.
- `--ta x` is rejected (argparse, exit 2), because `allow_abbrev` is switched off. Long options must be given in full.
- Note on the probes from Task 5: `--extra-arg=--setting-sources` and `--extra-arg=--permission-mode=...` are no longer possible since Task 5d (exit 2). `--extra-arg=--safe-mode` and `--extra-arg=--model` remain allowed.
- The raw data of `agy-acp` are stored as `.jsonl`, all other providers as `.ndjson`.
- `run_all.sh` rejects `--tag` and `--raw-dir` (exit 2). Single runs with `capture.py` are intended for these.
- `agy-stream` has no approval check in the harness (finding L2 in `docs/research/s0-findings.md`, section “Harness limits”). The approval rules `allow_command` and `acp_allow_kinds` apply only to `claude` and `agy-acp`.
- `redact.py` requires a deny file (default `~/.config/agent-monitor-whip/redact-deny.txt`). Without it, it aborts with exit 1, except with `--no-deny-file`. `--map-file` must not be in the repo (exit 2). Input files with `__` in their name (probe runs with `--tag`) are not accepted as test data (exit 1).
