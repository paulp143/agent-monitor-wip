#!/usr/bin/env bash
# D11 smoke check: builds the app, then checks a private copy of the signed bundle:
# - the code signature carries the hardened runtime flag,
# - Release carries no com.apple.security.get-task-allow,
# - `AgentMonitorWhip --spawn-smoke` spawns /bin/echo through ChildProcess and exits before any UI appears.
# Environment: CONFIGURATION=Debug|Release (default Debug), AMW_LOCK_TIMEOUT_S (default 900).
# Parallel-safe: the bundle is copied under the xcodebuild lock into its own run directory under .build/runs/.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/run.sh
source "$ROOT/scripts/lib/run.sh"
CONFIGURATION="${CONFIGURATION:-Debug}"

# build.sh validates CONFIGURATION (exit 2) and reports its own errors.
CONFIGURATION="$CONFIGURATION" "$ROOT/scripts/build.sh" >/dev/null

RUN_DIR="$(amw_new_run_dir "$ROOT" "smoke-$CONFIGURATION")"
LOG="$RUN_DIR/smoke-$CONFIGURATION.log"
BUILT_APP="$ROOT/.build/DerivedData/Build/Products/$CONFIGURATION/AgentMonitorWhip.app"
APP="$RUN_DIR/AgentMonitorWhip.app"

fail() {
    echo "SMOKE FAILED ($CONFIGURATION): $1" >&2
    echo "Full log: $LOG" >&2
    exit 1
}

# Copy under the lock so a parallel build cannot replace the bundle while it is checked. ditto keeps the signature.
status=0
amw_with_xcode_lock "$ROOT" "$RUN_DIR" /usr/bin/ditto "$BUILT_APP" "$APP" 3>&2 >"$LOG" 2>&1 || status=$?
if amw_lock_missed "$RUN_DIR"; then
    echo "SMOKE FAILED ($CONFIGURATION): xcodebuild lock $ROOT/.build/xcodebuild.lock not free (exit $status)" >&2
    echo "Full log: $LOG" >&2
    exit 75
fi
[[ $status -eq 0 ]] || fail "could not copy $BUILT_APP (exit $status)"

# Capture first: `grep -q` in a pipe would end codesign early and trip pipefail.
signature="$(codesign --display --verbose=2 "$APP" 2>&1)" || fail "codesign --display failed"
printf '%s\n' "$signature" >>"$LOG"
grep -qE '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime[^)]*\)' <<<"$signature" \
    || fail "hardened runtime flag missing in the code signature"

# A failing codesign must fail the check: an empty result would otherwise pass the get-task-allow test.
entitlements="$(codesign --display --entitlements - --xml "$APP" 2>>"$LOG")" || fail "codesign --entitlements failed"
printf '%s\n' "$entitlements" >>"$LOG"
# The single D11 entitlement must be present and true (positive check), so a silently empty, false or
# wrong set is caught. Whitespace is removed because the XML layout of codesign's output may vary.
entitlements_compact="$(tr -d '[:space:]' <<<"$entitlements")"
[[ "$entitlements_compact" == *"<key>com.apple.security.cs.disable-library-validation</key><true/>"* ]] \
    || fail "entitlement com.apple.security.cs.disable-library-validation missing or not true"
# Release carries exactly one entitlement (D11).
if [[ "$CONFIGURATION" == "Release" ]]; then
    key_count="$(grep -o '<key>' <<<"$entitlements_compact" | wc -l | tr -d '[:space:]')"
    [[ "$key_count" == "1" ]] || fail "Release build carries $key_count entitlements, expected exactly 1"
fi
# Release must not be debuggable: get-task-allow would re-enable DYLD_* injection (D11).
if [[ "$CONFIGURATION" == "Release" && "$entitlements" == *"get-task-allow"* ]]; then
    fail "Release build carries com.apple.security.get-task-allow"
fi

status=0
# Keep a possible coverage profile out of the working directory.
output="$(cd "$RUN_DIR" && LLVM_PROFILE_FILE="$RUN_DIR/smoke-%p.profraw" "$APP/Contents/MacOS/AgentMonitorWhip" --spawn-smoke 2>&1)" || status=$?
printf '%s\n' "$output" >>"$LOG"
if [[ $status -ne 0 || "$output" != *"spawn-smoke ok: hello from child"* ]]; then
    printf '%s\n' "$output" | tail -n 20 >&2
    fail "spawn from the signed app failed (exit $status)"
fi

echo "SMOKE OK ($CONFIGURATION): hardened runtime on, child process spawned"
