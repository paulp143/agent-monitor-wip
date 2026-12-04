#!/usr/bin/env bash
# Builds the app and the Core framework with xcodebuild.
# Output: one line on success; on failure the error lines and the path to the full log.
# Environment: CONFIGURATION=Debug|Release (default Debug), AMW_LOCK_TIMEOUT_S (default 900).
# Parallel-safe: one log per invocation under .build/runs/, xcodebuild under a lock (scripts/lib/run.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/run.sh
source "$ROOT/scripts/lib/run.sh"
CONFIGURATION="${CONFIGURATION:-Debug}"
case "$CONFIGURATION" in
    Debug|Release) ;;
    *)
        echo "ERROR: CONFIGURATION must be Debug or Release, not '$CONFIGURATION'" >&2
        exit 2
        ;;
esac
# Compiler diagnostics with a file path, xcodebuild errors and the result line.
DIAG_PATTERN='^/.+:[0-9]+:[0-9]+: (error|warning): |^(xcodebuild: )?error: |^\*\* .* \*\*$'

"$ROOT/scripts/check-core-imports.sh"

RUN_DIR="$(amw_new_run_dir "$ROOT" "build-$CONFIGURATION")"
LOG="$RUN_DIR/build-$CONFIGURATION.log"

status=0
amw_with_xcode_lock "$ROOT" "$RUN_DIR" xcodebuild \
    -project "$ROOT/AgentMonitorWhip.xcodeproj" \
    -scheme AgentMonitorWhip \
    -configuration "$CONFIGURATION" \
    -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$ROOT/.build/DerivedData" \
    build 3>&2 >"$LOG" 2>&1 || status=$?

if amw_lock_missed "$RUN_DIR"; then
    echo "BUILD FAILED ($CONFIGURATION): xcodebuild lock $ROOT/.build/xcodebuild.lock not free (exit $status)" >&2
    echo "Full log: $LOG" >&2
    exit 75
fi

if [[ $status -ne 0 ]]; then
    echo "BUILD FAILED ($CONFIGURATION, exit $status)" >&2
    grep -aE "$DIAG_PATTERN" "$LOG" | awk 'length($0) < 1000' | head -n 100 >&2 || true
    echo "Full log: $LOG" >&2
    exit "$status"
fi

echo "BUILD OK ($CONFIGURATION) -> $ROOT/.build/DerivedData/Build/Products/$CONFIGURATION/AgentMonitorWhip.app"
