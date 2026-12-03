#!/usr/bin/env bash
# Baut App und Core-Framework per xcodebuild.
# Ausgabe: eine Zeile bei Erfolg; bei Fehlern die Fehlerzeilen und der Pfad zum vollen Log.
# Umgebung: CONFIGURATION=Debug|Release (Standard Debug).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIGURATION="${CONFIGURATION:-Debug}"
LOG_DIR="$ROOT/.build/logs"
LOG="$LOG_DIR/build-$CONFIGURATION.log"
mkdir -p "$LOG_DIR"
# Compiler-Diagnosen mit Dateipfad, xcodebuild-Fehler und die Ergebniszeile.
DIAG_PATTERN='^/.+:[0-9]+:[0-9]+: (error|warning): |^(xcodebuild: )?error: |^\*\* .* \*\*$'

"$ROOT/scripts/check-core-imports.sh"

status=0
xcodebuild \
    -project "$ROOT/AgentMonitorWhip.xcodeproj" \
    -scheme AgentMonitorWhip \
    -configuration "$CONFIGURATION" \
    -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$ROOT/.build/DerivedData" \
    build >"$LOG" 2>&1 || status=$?

if [[ $status -ne 0 ]]; then
    echo "BUILD FAILED ($CONFIGURATION, exit $status)" >&2
    grep -E "$DIAG_PATTERN" "$LOG" | awk 'length($0) < 1000' | head -n 100 >&2 || true
    echo "Volles Log: $LOG" >&2
    exit "$status"
fi

echo "BUILD OK ($CONFIGURATION) -> $ROOT/.build/DerivedData/Build/Products/$CONFIGURATION/AgentMonitorWhip.app"
