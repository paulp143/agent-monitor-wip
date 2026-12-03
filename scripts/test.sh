#!/usr/bin/env bash
# Baut alles und führt die Unit-Tests (Swift Testing) per xcodebuild test aus.
# Ausgabe: Zusammenfassung bei Erfolg; bei Fehlern die fehlgeschlagenen Tests bzw.
# Compiler-Fehler und der Pfad zum vollen Log.
# Zusätzliche Argumente werden an xcodebuild durchgereicht, z. B.
#   scripts/test.sh -only-testing:AgentMonitorCoreTests/ProjectTests
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="$ROOT/.build/logs"
LOG="$LOG_DIR/test.log"
RESULT="$ROOT/.build/TestResults.xcresult"
mkdir -p "$LOG_DIR"
# Compiler-Diagnosen mit Dateipfad, xcodebuild-Fehler und die Ergebniszeile.
DIAG_PATTERN='^/.+:[0-9]+:[0-9]+: (error|warning): |^(xcodebuild: )?error: |^\*\* .* \*\*$'
rm -rf "$RESULT"

"$ROOT/scripts/check-core-imports.sh"

status=0
xcodebuild \
    -project "$ROOT/AgentMonitorWhip.xcodeproj" \
    -scheme AgentMonitorWhip \
    -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$ROOT/.build/DerivedData" \
    -resultBundlePath "$RESULT" \
    "$@" \
    test >"$LOG" 2>&1 || status=$?

passed="$(grep -cE '^Test case .* passed' "$LOG" || true)"
failed="$(grep -cE '^Test case .* failed' "$LOG" || true)"

if [[ $status -ne 0 ]]; then
    echo "TEST FAILED (exit $status, $passed passed, $failed failed)" >&2
    grep -E "$DIAG_PATTERN|^Test case .* failed" "$LOG" | awk 'length($0) < 1000' | head -n 100 >&2 || true
    if [[ -d "$RESULT" ]]; then
        xcrun xcresulttool get test-results summary --path "$RESULT" --compact 2>/dev/null \
            | python3 -I -c 'import json, sys
for failure in json.load(sys.stdin).get("testFailures", []):
    print("FAIL " + failure["testIdentifierString"] + ": " + failure["failureText"])' >&2 || true
    fi
    echo "Volles Log: $LOG" >&2
    exit "$status"
fi

if [[ $passed -eq 0 ]]; then
    echo "TEST FAILED: keine Tests ausgeführt" >&2
    echo "Volles Log: $LOG" >&2
    exit 1
fi

echo "TEST OK ($passed passed)"
