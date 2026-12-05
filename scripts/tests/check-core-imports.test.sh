#!/usr/bin/env bash
# Shell test for scripts/check-core-imports.sh.
# Works on copies in a temp directory of its own per invocation (parallel-safe) and checks exit codes 0, 1 and 2.
# Output: one line on success; every mismatch goes to stderr, then exit 1.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-core-imports.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/amw-core-imports.XXXXXX")"
trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

failures=0
cases=0

# Creates a fresh tree <WORK>/<n>/{scripts/check-core-imports.sh,Core/} and prints its root.
new_tree() {
    local tree="$WORK/$cases"
    mkdir -p "$tree/scripts" "$tree/Core"
    cp "$SCRIPT" "$tree/scripts/check-core-imports.sh"
    printf 'import Foundation\n\npublic struct Fine {}\n' > "$tree/Core/Fine.swift"
    printf '%s\n' "$tree"
}

# expect <expected exit> <description> <tree>
expect() {
    local want="$1" what="$2" tree="$3" got=0
    cases=$((cases + 1))
    "$tree/scripts/check-core-imports.sh" >/dev/null 2>&1 || got=$?
    if [[ "$got" != "$want" ]]; then
        echo "FAIL: $what: expected exit $want, got $got" >&2
        failures=$((failures + 1))
    fi
}

# expect_line <expected exit> <Swift line>
expect_line() {
    local tree
    tree="$(new_tree)"
    printf '%s\n' "$2" > "$tree/Core/Probe.swift"
    expect "$1" "line '$2'" "$tree"
}

expect 0 "clean Core" "$(new_tree)"

for line in \
    'import SwiftUI' \
    'import AppKit' \
    'import UIKit' \
    'import Cocoa' \
    'import SwiftUICore' \
    '    import SwiftUI' \
    'import SwiftUI // comment' \
    'import SwiftUI;' \
    'import struct SwiftUI.Color' \
    'import class AppKit.NSWorkspace' \
    'import enum SwiftUI.Edge' \
    'import AppKit.NSWorkspace' \
    '@_exported import AppKit' \
    '@preconcurrency import AppKit' \
    '@_spi(Private) import SwiftUI' \
    'public import SwiftUI' \
    'internal import AppKit' \
    '@preconcurrency public import AppKit' \
    'import UserNotifications' \
    'import struct UserNotifications.UNNotificationRequest'; do
    expect_line 1 "$line"
done

for line in \
    'import Foundation' \
    'import Combine' \
    'import SwiftUIX' \
    'import AppKitty' \
    '// import SwiftUI' \
    'let text = "import SwiftUI"' \
    '#if canImport(AppKit)'; do
    expect_line 0 "$line"
done

tree="$(new_tree)"
rm -rf "$tree/Core"
expect 2 "Core missing" "$tree"

if [[ "$(id -u)" != 0 ]]; then
    tree="$(new_tree)"
    printf 'import Foundation\n' > "$tree/Core/Locked.swift"
    chmod 000 "$tree/Core/Locked.swift"
    expect 2 "unreadable file (grep fails)" "$tree"
fi

if [[ $failures -ne 0 ]]; then
    echo "CHECK-CORE-IMPORTS TEST FAILED ($failures of $cases)" >&2
    exit 1
fi
echo "CHECK-CORE-IMPORTS TEST OK ($cases cases)"
