#!/usr/bin/env bash
# Shell test for scripts/check-control.sh.
# Works on copies in a temp directory of its own per invocation (parallel-safe) and checks exit codes 0, 1 and 2.
# Output: one line on success; every mismatch goes to stderr, then exit 1.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-control.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/amw-check-control.XXXXXX")"
trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

failures=0
cases=0

# Creates a fresh tree <WORK>/<n>/{scripts/check-control.sh,Core/Control/,App/} and prints its root.
new_tree() {
    local tree="$WORK/$cases"
    mkdir -p "$tree/scripts" "$tree/Core/Control" "$tree/App"
    cp "$SCRIPT" "$tree/scripts/check-control.sh"
    printf 'import Foundation\n\npublic struct Fine {}\n' > "$tree/Core/Control/Fine.swift"
    printf 'import SwiftUI\n\nstruct Fine {}\n' > "$tree/App/Fine.swift"
    printf '%s\n' "$tree"
}

# expect <expected exit> <description> <tree>
expect() {
    local want="$1" what="$2" tree="$3" got=0
    cases=$((cases + 1))
    "$tree/scripts/check-control.sh" >/dev/null 2>&1 || got=$?
    if [[ "$got" != "$want" ]]; then
        echo "FAIL: $what: expected exit $want, got $got" >&2
        failures=$((failures + 1))
    fi
}

# expect_in <expected exit> <folder: Core|App> <Swift line>
expect_in() {
    local tree
    tree="$(new_tree)"
    if [[ "$2" == "Core" ]]; then
        printf '%s\n' "$3" > "$tree/Core/Control/Probe.swift"
    else
        printf '%s\n' "$3" > "$tree/App/Probe.swift"
    fi
    expect "$1" "$2 line '$3'" "$tree"
}

expect 0 "clean tree" "$(new_tree)"

for token in 'AF_INET' 'AF_INET6' 'NWListener' 'import Network' 'URLSession' 'CFSocket' \
    '.respond(' '.autoAllow(' '.delete(' '.acknowledge(' 'RuleBook' 'ProjectTrustFile.save' \
    'confirmBlocklist' '.approve('; do
    expect_in 1 Core "let x = $token"
done

for token in 'AF_INET' 'NWListener' 'import Network'; do
    expect_in 1 App "let x = $token"
done

# The guard is about Core/Control and App/ only: the same words elsewhere in Core do not fail it.
tree="$(new_tree)"
mkdir -p "$tree/Core/Session"
printf 'let x = RuleBook()\n' > "$tree/Core/Session/Elsewhere.swift"
expect 0 "token outside Core/Control" "$tree"

# A missing Core/Control is a check that cannot run.
tree="$(new_tree)"
rm -rf "$tree/Core/Control"
expect 2 "missing Core/Control" "$tree"

if [[ "$failures" -gt 0 ]]; then
    echo "check-control tests: $failures of $cases failed" >&2
    exit 1
fi
echo "check-control tests: ok ($cases cases)"
