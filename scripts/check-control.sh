#!/usr/bin/env bash
# Static guard of the agent control channel (D17): local only, no capability beyond the policy.
# Core/Control must not open network sockets, must not answer approvals, change rules or trust, or delete anything.
# App/ must not open network sockets either. Matching is by fixed string.
# Exit 0 = clean (prints "check-control: ok"), exit 1 = forbidden token found (hits on stderr),
# exit 2 = check not possible (Core/Control missing or grep failed).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTROL="$ROOT/Core/Control"
APP="$ROOT/App"

if [[ ! -d "$CONTROL" ]]; then
    echo "ERROR: $CONTROL is missing, control check not possible" >&2
    exit 2
fi

# Core/Control: no TCP or HTTP, no answers to approvals, no rule, trust or blocklist changes, no deletes.
CORE_FORBIDDEN=(
    'AF_INET' 'AF_INET6' 'NWListener' 'import Network' 'URLSession' 'CFSocket'
    '.respond(' '.autoAllow(' '.delete(' '.acknowledge(' 'RuleBook' 'ProjectTrustFile.save' 'confirmBlocklist' '.approve('
)
# App/: no network listener of any kind.
APP_FORBIDDEN=('AF_INET' 'NWListener' 'import Network')

status=0

# Prints the hits of one token in one folder. Exit codes of grep: 0 hit, 1 none, anything else is a failed check.
scan() {
    local folder="$1" token="$2" rc=0 hits
    hits="$(grep -rnF --include='*.swift' -- "$token" "$folder")" || rc=$?
    case "$rc" in
        0)
            echo "ERROR: forbidden \"$token\" in ${folder#"$ROOT"/}:" >&2
            echo "$hits" >&2
            status=1
            ;;
        1)
            ;;
        *)
            echo "ERROR: grep failed (exit $rc), control check not possible" >&2
            exit 2
            ;;
    esac
}

for token in "${CORE_FORBIDDEN[@]}"; do
    scan "$CONTROL" "$token"
done
if [[ -d "$APP" ]]; then
    for token in "${APP_FORBIDDEN[@]}"; do
        scan "$APP" "$token"
    done
fi

if [[ "$status" -eq 0 ]]; then
    echo "check-control: ok"
fi
exit "$status"
