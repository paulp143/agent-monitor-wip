#!/bin/bash
# Runs all scenarios of a provider (see README.md).
# Usage: run_all.sh PROVIDER [--only a,b] [further capture.py arguments, e.g. --model X]
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PROVIDER="${1:-}"
if [ -z "$PROVIDER" ]; then
  echo "Usage: run_all.sh PROVIDER [--only a,b] [--model X] [--budget-cap X]" >&2
  exit 2
fi
shift
ONLY=""
PASS=()
BUDGET_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --tag|--tag=*|--raw-dir|--raw-dir=*) echo "--tag/--raw-dir not allowed with run_all.sh" >&2; exit 2;;
    --only) ONLY="$2"; shift 2;;
    --budget-cap) BUDGET_OVERRIDE="$2"; PASS+=("$1" "$2"); shift 2;;
    *) PASS+=("$1"); shift;;
  esac
done

# Read the configuration via capture.load_config() (defaults included).
cfg_get() {
  python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import capture; print(capture.load_config()[sys.argv[2]])' "$DIR" "$1"
}
MAX_ATTEMPTS="$(cfg_get max_attempts)"
CAP="$(cfg_get budget_cap_usd)"
if [ -n "$BUDGET_OVERRIDE" ]; then CAP="$BUDGET_OVERRIDE"; fi

# Read the cost of a run from the final meta record of the raw file (0 if there is none).
cost_of() {
  python3 -I -c '
import json, sys
last = None
try:
    for line in open(sys.argv[1], encoding="utf-8"):
        r = json.loads(line)
        if r.get("dir") == "meta" and isinstance(r.get("line"), dict) and "cost_usd" in r["line"]:
            last = r["line"]
except OSError:
    pass
print((last or {}).get("cost_usd") or 0)
' "$1"
}

EXT=".ndjson"
if [ "$PROVIDER" = "agy-acp" ]; then EXT=".jsonl"; fi
SCENARIOS="$(python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));print("\n".join(k for k,v in d.items() if sys.argv[2] in v["providers"]))' "$DIR/scenarios.json" "$PROVIDER")"
RAW_DIR="$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import capture; print(capture.RAW_ROOT)' "$DIR")"
TOTAL=0
ROWS=""
RESUME1_RC=""
ABORT=""

over_budget() {
  python3 -I -c 'import sys; t=float(sys.argv[1]); c=float(sys.argv[2]); sys.exit(0 if c > 0 and t >= c else 1)' "$TOTAL" "$CAP"
}

for scn in $SCENARIOS; do
  if [ -n "$ONLY" ]; then
    case ",$ONLY," in *",$scn,"*) ;; *) continue;; esac
  fi
  if [ "$scn" = "resume_2" ] && [ "$RESUME1_RC" != "0" ]; then
    ROWS="$ROWS$scn | 0 | - | - (skipped: resume_1 did not exit 0)\n"
    continue
  fi
  attempts=0
  rc=0
  row_cost=0
  while [ "$attempts" -lt "$MAX_ATTEMPTS" ]; do
    attempts=$((attempts + 1))
    python3 -I "$DIR/capture.py" --provider "$PROVIDER" --scenario "$scn" ${PASS[@]+"${PASS[@]}"}
    rc=$?
    cost="$(cost_of "$RAW_DIR/$PROVIDER/$scn$EXT")"
    row_cost="$(python3 -I -c 'import sys; print(float(sys.argv[1]) + float(sys.argv[2]))' "$row_cost" "$cost")"
    TOTAL="$(python3 -I -c 'import sys; print(float(sys.argv[1]) + float(sys.argv[2]))' "$TOTAL" "$cost")"
    if [ "$rc" = "6" ]; then ABORT="REPO_DIRTY"; break; fi
    if [ "$rc" = "8" ]; then ABORT="AUTH"; break; fi
    if over_budget; then break; fi
    case "$rc" in 3|4|5) ;; *) break;; esac
    # ask_user and thinking: a missing marker is a finding, not a reason to retry.
    if { [ "$scn" = "ask_user" ] || [ "$scn" = "thinking" ]; } && [ "$rc" = "4" ]; then break; fi
  done
  if [ "$scn" = "resume_1" ]; then RESUME1_RC="$rc"; fi
  ROWS="$ROWS$scn | $attempts | $rc | $row_cost\n"
  if [ -n "$ABORT" ]; then break; fi
  if over_budget; then
    echo "BUDGET STOP at $TOTAL USD (cap $CAP USD)" >&2
    break
  fi
done

echo ""
printf "Scenario | Attempts | Exit | cost_usd\n"
printf "%b" "$ROWS"
echo "Total: $TOTAL USD (cap: $CAP USD, 0 = off)"
if [ "$ABORT" = "AUTH" ]; then echo "AUTH: agy acp --login or agy sign-in required" >&2; exit 8; fi
if [ -n "$ABORT" ]; then
  echo "ABORT: $ABORT (exit 6), run stopped."
  exit 6
fi
exit 0
