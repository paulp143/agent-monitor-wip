#!/usr/bin/env bash
# Builds everything and runs the unit tests (Swift Testing) with xcodebuild test.
# Runs the shell tests of the scripts and the Core import check first.
# Output: a summary on success; on failure the failed tests or compiler errors
# and the path to the full log.
# Extra arguments are passed through to xcodebuild, e.g.
#   scripts/test.sh -only-testing:AgentMonitorCoreTests/ProjectTests
# Parallel-safe: log and xcresult per invocation under .build/runs/, xcodebuild under a lock (scripts/lib/run.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/run.sh
source "$ROOT/scripts/lib/run.sh"
# Compiler diagnostics with a file path, xcodebuild errors and the result line.
DIAG_PATTERN='^/.+:[0-9]+:[0-9]+: (error|warning): |^(xcodebuild: )?error: |^\*\* .* \*\*$'

"$ROOT/scripts/tests/check-core-imports.test.sh" >/dev/null
"$ROOT/scripts/tests/run-lib.test.sh" >/dev/null
"$ROOT/scripts/tests/check-fixtures.test.sh" >/dev/null
"$ROOT/scripts/tests/check-control.test.sh" >/dev/null
"$ROOT/scripts/check-core-imports.sh"
"$ROOT/scripts/check-fixtures.sh"
"$ROOT/scripts/check-control.sh"

RUN_DIR="$(amw_new_run_dir "$ROOT" test)"
LOG="$RUN_DIR/test.log"
RESULT="$RUN_DIR/TestResults.xcresult"

status=0
if [[ -n "${CI:-}" ]]; then
    # TEMPORARY CI probe (not for merge): scheduling jitter and CPU consumers next to the test run.
    mkdir -p "$RUN_DIR/probe"
    { sysctl hw.ncpu hw.activecpu hw.memsize; ulimit -a; } 2>&1 | sed 's/^/PROBE env /'
    python3 -I "$ROOT/scripts/ci-probe/sampler.py" "$RUN_DIR/probe" &
    PROBE_PID=$!
fi
amw_with_xcode_lock "$ROOT" "$RUN_DIR" xcodebuild \
    -project "$ROOT/AgentMonitorWhip.xcodeproj" \
    -scheme AgentMonitorWhip \
    -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$ROOT/.build/DerivedData" \
    -resultBundlePath "$RESULT" \
    "$@" \
    test 3>&2 >"$LOG" 2>&1 || status=$?

if [[ -n "${PROBE_PID:-}" ]]; then
    kill "$PROBE_PID" 2>/dev/null || true
    python3 -I "$ROOT/scripts/ci-probe/summary.py" "$RUN_DIR/probe/sampler.jsonl" >&2 || true
fi

if amw_lock_missed "$RUN_DIR"; then
    echo "TEST FAILED: xcodebuild lock $ROOT/.build/xcodebuild.lock not free (exit $status)" >&2
    echo "Full log: $LOG" >&2
    exit 75
fi

passed="$(amw_count_test_cases "$LOG" passed)"
failed="$(amw_count_test_cases "$LOG" failed)"

if [[ $status -ne 0 ]]; then
    echo "TEST FAILED (exit $status, $passed passed, $failed failed)" >&2
    grep -aE "$DIAG_PATTERN|^Test case .* failed" "$LOG" | awk 'length($0) < 1000' | head -n 100 >&2 || true
    if [[ -d "$RESULT" ]]; then
        # Extra detail only: if python3 is missing or the JSON format changes, this stays silent.
        xcrun xcresulttool get test-results summary --path "$RESULT" --compact 2>/dev/null \
            | python3 -I -c 'import json, sys
for failure in json.load(sys.stdin).get("testFailures", []):
    print("FAIL " + failure["testIdentifierString"] + ": " + failure["failureText"])' >&2 2>/dev/null || true
    fi
    echo "Full log: $LOG" >&2
    exit "$status"
fi

if [[ $passed -eq 0 ]]; then
    echo "TEST FAILED: no tests were run" >&2
    echo "Full log: $LOG" >&2
    exit 1
fi

echo "TEST OK ($passed passed)"
