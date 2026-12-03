#!/bin/bash
# Führt alle Szenarien eines Providers aus (siehe README.md).
# Aufruf: run_all.sh PROVIDER [--only a,b] [weitere capture.py-Argumente, z.B. --model X]
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
PROVIDER="${1:-}"
if [ -z "$PROVIDER" ]; then
  echo "Aufruf: run_all.sh PROVIDER [--only a,b] [--model X] [--budget-cap X]" >&2
  exit 2
fi
shift
ONLY=""
PASS=()
BUDGET_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --tag|--tag=*|--raw-dir|--raw-dir=*) echo "--tag/--raw-dir nicht mit run_all.sh" >&2; exit 2;;
    --only) ONLY="$2"; shift 2;;
    --budget-cap) BUDGET_OVERRIDE="$2"; PASS+=("$1" "$2"); shift 2;;
    *) PASS+=("$1"); shift;;
  esac
done

# Konfiguration über capture.load_config() lesen (Standardwerte inklusive).
cfg_get() {
  python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import capture; print(capture.load_config()[sys.argv[2]])' "$DIR" "$1"
}
MAX_ATTEMPTS="$(cfg_get max_attempts)"
CAP="$(cfg_get budget_cap_usd)"
if [ -n "$BUDGET_OVERRIDE" ]; then CAP="$BUDGET_OVERRIDE"; fi

# Kosten eines Laufs aus dem Schluss-meta der Roh-Datei lesen (0, wenn keine vorhanden).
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
    ROWS="$ROWS$scn | 0 | - | - (übersprungen: resume_1 nicht mit 0)\n"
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
    # ask_user und thinking: ein fehlender Marker ist ein Befund, keine Wiederholung.
    if { [ "$scn" = "ask_user" ] || [ "$scn" = "thinking" ]; } && [ "$rc" = "4" ]; then break; fi
  done
  if [ "$scn" = "resume_1" ]; then RESUME1_RC="$rc"; fi
  ROWS="$ROWS$scn | $attempts | $rc | $row_cost\n"
  if [ -n "$ABORT" ]; then break; fi
  if over_budget; then
    echo "BUDGET-STOPP bei $TOTAL USD (Kappe $CAP USD)" >&2
    break
  fi
done

echo ""
printf "Szenario | Versuche | Exit | cost_usd\n"
printf "%b" "$ROWS"
echo "Gesamtsumme: $TOTAL USD (Kappe: $CAP USD, 0 = aus)"
if [ "$ABORT" = "AUTH" ]; then echo "AUTH: agy acp --login bzw. agy-Anmeldung nötig" >&2; exit 8; fi
if [ -n "$ABORT" ]; then
  echo "ABBRUCH: $ABORT (Exit 6), Lauf gestoppt."
  exit 6
fi
exit 0
