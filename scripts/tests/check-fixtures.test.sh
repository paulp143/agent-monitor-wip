#!/usr/bin/env bash
# Shell test for scripts/check-fixtures.sh.
# Works on fixture trees in a temp directory of its own per invocation (parallel-safe) and checks exit codes 0, 1 and 2.
# Output: one line on success; every mismatch goes to stderr, then exit 1.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-fixtures.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/amw-check-fixtures.XXXXXX")"
trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

# Deny list used by the tests; the real list lives outside the repo and is never read here.
DENY="$WORK/deny.txt"
printf 'exampleprivateword\n' > "$DENY"

failures=0
cases=0

# Creates a fresh fixture tree <WORK>/<n>/ with one clean transcript and prints its path.
new_tree() {
    local tree="$WORK/$cases"
    mkdir -p "$tree/claude"
    printf '{"t": 0, "dir": "in", "line": {"type": "user", "text": "<UUID-1>"}}\n' > "$tree/claude/clean.ndjson"
    printf '# README\n\nPlaceholders such as <HOME> are fine.\n' > "$tree/claude/README.md"
    printf '%s\n' "$tree"
}

# expect <expected exit> <description> <tree>
expect() {
    local want="$1" what="$2" tree="$3" got=0
    cases=$((cases + 1))
    AMW_DENY_FILE="$DENY" "$SCRIPT" "$tree" >/dev/null 2>&1 || got=$?
    if [[ "$got" != "$want" ]]; then
        echo "FAIL: $what: expected exit $want, got $got" >&2
        failures=$((failures + 1))
    fi
}

expect 0 "clean tree" "$(new_tree)"

tree="$(new_tree)"
rm -rf "$tree"
got=0
stderr="$(AMW_DENY_FILE="$DENY" "$SCRIPT" "$tree" 2>&1 >/dev/null)" || got=$?
cases=$((cases + 1))
if [[ "$got" != 0 || "$stderr" != *"no fixtures"* ]]; then
    echo "FAIL: missing directory: expected exit 0 with a note, got exit $got" >&2
    failures=$((failures + 1))
fi

# expect_content <expected exit> <description> <file content>, written to claude/probe.ndjson
expect_content() {
    local tree
    tree="$(new_tree)"
    printf '%s\n' "$3" > "$tree/claude/probe.ndjson"
    expect "$1" "$2" "$tree"
}

expect_content 1 "home path /Users/" '{"cwd": "/Users/exampleuser42/projects"}'
expect_content 1 "home path /home/" '{"cwd": "/home/exampleuser42/projects"}'
expect_content 1 "temp path /private/var/" '{"file": "/private/var/folders/xy/abc"}'
expect_content 1 "temp path /private/tmp/" '{"file": "/private/tmp/claude-123/x"}'
expect_content 1 "e-mail address" '{"contact": "person@example.com"}'
expect_content 1 "unredacted UUID" '{"session_id": "3f2b8c1e-9a4d-4b7e-8c21-0d5e6f7a8b9c"}'
expect_content 1 "deny-list word" '{"text": "exampleprivateword"}'
expect_content 1 "invalid JSON line" '{"t": 0, "dir": "in",'

tree="$(new_tree)"
printf '{"t": 0}\n' > "$tree/claude/probe__tasks_env.ndjson"
expect 1 "file name with __" "$tree"

tree="$(new_tree)"
printf 'not json\n' > "$tree/claude/notes.txt"
expect 0 "non-ndjson text file is only scanned for leaks, not parsed" "$tree"

# Token-shaped strings are reported by pattern name only; the matched text must never appear on stderr.
# The token below is a FAKE placeholder, not a real key.
tree="$(new_tree)"
# Token strings are concatenated at runtime so the committed file holds no complete token-shaped literal.
token="sk-""ant-FAKEFAKEFAKE0000"
printf '{"key": "%s"}\n' "$token" > "$tree/claude/token.ndjson"
cases=$((cases + 1))
got=0
stderr="$(AMW_DENY_FILE="$DENY" "$SCRIPT" "$tree" 2>&1 >/dev/null)" || got=$?
if [[ "$got" != 1 || "$stderr" != *"API key"* || "$stderr" == *"sk-""ant-FAKE"* ]]; then
    echo "FAIL: token-shaped string: expected exit 1 with pattern name 'API key' and no matched text, got exit $got" >&2
    failures=$((failures + 1))
fi

# expect_deny <expected exit> <description> <deny file> <file content>, written to claude/probe.txt
expect_deny() {
    local tree got=0
    tree="$(new_tree)"
    printf '%s\n' "$4" > "$tree/claude/probe.txt"
    cases=$((cases + 1))
    AMW_DENY_FILE="$3" "$SCRIPT" "$tree" >/dev/null 2>&1 || got=$?
    if [[ "$got" != "$1" ]]; then
        echo "FAIL: $2: expected exit $1, got $got" >&2
        failures=$((failures + 1))
    fi
}

# T-F1a: a fake OAuth token is reported under its pattern name, and the matched text is not printed.
tree="$(new_tree)"
oauth="ya""29.FAKE00000000"
printf '{"token": "%s"}\n' "$oauth" > "$tree/claude/oauth.ndjson"
cases=$((cases + 1))
got=0
stderr="$(AMW_DENY_FILE="$DENY" "$SCRIPT" "$tree" 2>&1 >/dev/null)" || got=$?
if [[ "$got" != 1 || "$stderr" != *"OAuth token"* || "$stderr" == *"ya""29.FAKE"* ]]; then
    echo "FAIL: OAuth token: expected exit 1 with pattern name 'OAuth token' and no matched text, got exit $got" >&2
    failures=$((failures + 1))
fi

# T-F1b, T-F1c: encoded home paths (dash form and percent-encoded form) are reported.
expect_content 1 "encoded home path -Users-" '{"cwd": "-Users-exampleuser42-projects"}'
expect_content 1 "encoded home path %2FUsers%2F" '{"cwd": "%2FUsers%2Fexampleuser42%2Fprojects"}'

# T-F2a: a deny-list entry in upper case matches lower-case text (case-insensitive, as in redact.py).
DENY_UPPER="$WORK/deny-upper.txt"
printf 'EXAMPLEUPPERWORD\n' > "$DENY_UPPER"
expect_deny 1 "deny-list entry is case-insensitive" "$DENY_UPPER" "text: exampleupperword"

# T-F2b: a deny-list line that starts with '#' is a comment and is ignored.
DENY_COMMENT="$WORK/deny-comment.txt"
printf '# exampleprivateword\n' > "$DENY_COMMENT"
expect_deny 0 "deny-list comment line is ignored" "$DENY_COMMENT" "# exampleprivateword"

# A directory that cannot be read is a failed check (exit 2), not a clean result.
tree="$(new_tree)"
chmod 000 "$tree/claude"
expect 2 "unreadable directory" "$tree"

if [[ $failures -ne 0 ]]; then
    echo "CHECK-FIXTURES TEST FAILED: $failures of $cases cases" >&2
    exit 1
fi
echo "CHECK-FIXTURES TEST OK ($cases cases)"
