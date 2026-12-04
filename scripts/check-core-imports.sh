#!/usr/bin/env bash
# Checks that the Core framework imports no UI frameworks.
# Also catches attributes (@_exported, @preconcurrency, @_spi(X)), access levels (public import ...),
# scoped imports (import struct SwiftUI.Color) and submodules (import AppKit.NSWorkspace).
# Exit 0 = clean, exit 1 = forbidden import found (hits on stderr),
# exit 2 = check not possible (Core/ missing or grep failed).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$ROOT/Core"
ATTRS='(@[A-Za-z_]+(\([^)]*\))?[[:space:]]+)*'
ACCESS='((public|package|internal|fileprivate|private|open)[[:space:]]+)?'
KIND='((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?'
MODULES='(SwiftUI|SwiftUICore|AppKit|UIKit|Cocoa|UserNotifications)'
FORBIDDEN="^[[:space:]]*${ATTRS}${ACCESS}import[[:space:]]+${KIND}${MODULES}([.;[:space:]]|\$)"

if [[ ! -d "$CORE" ]]; then
    echo "ERROR: $CORE is missing, import check not possible" >&2
    exit 2
fi

status=0
hits="$(grep -rnE "$FORBIDDEN" "$CORE" --include='*.swift')" || status=$?
case "$status" in
    0)
        echo "ERROR: Core must not import UI frameworks:" >&2
        echo "$hits" >&2
        exit 1
        ;;
    1)
        exit 0
        ;;
    *)
        echo "ERROR: grep failed (exit $status), import check not possible" >&2
        exit 2
        ;;
esac
