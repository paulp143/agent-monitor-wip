#!/usr/bin/env bash
# Prüft, dass das Core-Framework keine UI-Frameworks importiert.
# Exit 0 = sauber, Exit 1 = verbotener Import gefunden (Fundstellen auf stderr).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FORBIDDEN='^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+(SwiftUI|AppKit|UIKit|Cocoa)\b'

if hits="$(grep -rnE "$FORBIDDEN" "$ROOT/Core" --include='*.swift')"; then
    echo "FEHLER: Core darf keine UI-Frameworks importieren:" >&2
    echo "$hits" >&2
    exit 1
fi
