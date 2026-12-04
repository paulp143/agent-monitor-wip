#!/usr/bin/env bash
# Guards the redacted fixtures against leaks: home and temp paths, e-mail addresses, unredacted UUIDs,
# values from the private deny list (~/.config/agent-monitor-whip/redact-deny.txt, override with AMW_DENY_FILE),
# file names with "__" (probe files) and invalid JSON lines in *.ndjson.
# Usage: scripts/check-fixtures.sh [directory]   (default: Tests/Fixtures)
# Exit 0 = clean (or no fixtures yet, with a note on stderr), exit 1 = leak or invalid JSON (hits on stderr,
# without the matched text), exit 2 = check not possible (directory unreadable, grep or python failed).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${1:-$ROOT/Tests/Fixtures}"
DENY="${AMW_DENY_FILE:-$HOME/.config/agent-monitor-whip/redact-deny.txt}"

if [[ ! -d "$DIR" ]]; then
    echo "NOTE: no fixtures at $DIR, nothing to check" >&2
    exit 0
fi

leaks=0
# Generic patterns: report the pattern name and the file:line only, never the matched text.
PATTERNS=(
    "home path|/Users/"
    "home path|/home/[A-Za-z]"
    "encoded home path|-Users-[A-Za-z0-9._-]+"
    "encoded home path|%2[Ff]Users%2[Ff]"
    "temp path|/private/var/|/var/folders/|/private/tmp/"
    "e-mail address|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+[.][A-Za-z]{2,}"
    "unredacted UUID|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
    "numeric user id in temp name|claude-[0-9]{3,}"
    "API key|sk-ant-[A-Za-z0-9_-]{8,}"
    "OAuth token|ya29\.[A-Za-z0-9_-]{8,}"
    "Google API key|AIza[0-9A-Za-z_-]{20,}"
)

for entry in "${PATTERNS[@]}"; do
    name="${entry%%|*}"
    regex="${entry#*|}"
    status=0
    hits="$(grep -rInE -e "$regex" "$DIR")" || status=$?
    case "$status" in
        0)
            while IFS= read -r hit; do
                echo "LEAK ($name): ${hit%%:*}:$(cut -d: -f2 <<<"$hit")" >&2
            done <<<"$hits"
            leaks=$((leaks + 1))
            ;;
        1) ;;
        *)
            echo "ERROR: grep failed (exit $status) for $DIR, fixture check not possible" >&2
            exit 2
            ;;
    esac
done

# Deny list: literal matches, case-insensitive. Blank lines and lines starting with "#" are not patterns
# (an empty pattern would match every line). This follows redact.py (load_deny_file skips blank and "#" lines,
# _literal_re is case-insensitive).
if [[ -f "$DENY" ]]; then
    status=0
    hits="$(grep -rIniF -f <(grep -v -e '^[[:space:]]*$' -e '^[[:space:]]*#' "$DENY") "$DIR")" || status=$?
    case "$status" in
        0)
            while IFS= read -r hit; do
                echo "LEAK (deny list): ${hit%%:*}:$(cut -d: -f2 <<<"$hit")" >&2
            done <<<"$hits"
            leaks=$((leaks + 1))
            ;;
        1) ;;
        *)
            echo "ERROR: grep failed (exit $status) for the deny list, fixture check not possible" >&2
            exit 2
            ;;
    esac
else
    echo "NOTE: deny list $DENY not found, literal check skipped" >&2
fi

# File names with "__" are probe files from the capture harness.
status=0
probes="$(find "$DIR" -name '*__*' 2>/dev/null)" || status=$?
if [[ "$status" -ne 0 ]]; then
    echo "ERROR: find failed (exit $status) for $DIR, fixture check not possible" >&2
    exit 2
fi
while IFS= read -r probe; do
    [[ -n "$probe" ]] || continue
    echo "LEAK (probe file name): ${probe#"$ROOT"/}" >&2
    leaks=$((leaks + 1))
done <<<"$probes"

# Every line of every *.ndjson must be a complete JSON value.
count=0
while IFS= read -r -d '' file; do
    count=$((count + 1))
    status=0
    python3 -I -c '
import json, sys
bad = 0
with open(sys.argv[1], encoding="utf-8") as handle:
    for number, line in enumerate(handle, 1):
        if not line.strip():
            continue
        try:
            json.loads(line)
        except ValueError:
            print(f"INVALID JSON: {sys.argv[1]}:{number}", file=sys.stderr)
            bad += 1
sys.exit(1 if bad else 0)
' "$file" || status=$?
    case "$status" in
        0) ;;
        1) leaks=$((leaks + 1)) ;;
        *)
            echo "ERROR: python3 failed (exit $status), fixture check not possible" >&2
            exit 2
            ;;
    esac
done < <(find "$DIR" -name '*.ndjson' -print0 2>/dev/null)

if [[ "$leaks" -ne 0 ]]; then
    echo "ERROR: fixture check failed ($leaks finding groups); fix the source, never loosen a pattern" >&2
    exit 1
fi
echo "FIXTURES OK ($count ndjson files)"
