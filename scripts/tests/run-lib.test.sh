#!/usr/bin/env bash
# Shell tests for scripts/lib/run.sh: validation of the AMW settings and cleanup of old run directories.
# Every case runs in its own child shell with explicit settings, so no variable leaks between cases.
# Output: RUN-LIB TEST OK (N cases) or RUN-LIB TEST FAILED (...) with exit 1. Details go to stderr.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$ROOT/scripts/lib/run.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cases=0
failed=0

# check <case> <expected> <actual>
check() {
    cases=$((cases + 1))
    if [[ "$2" != "$3" ]]; then
        echo "mismatch in $1: expected [$2], got [$3]" >&2
        failed=$((failed + 1))
    fi
}

# make_old_run <runs-dir> <name>: a run directory whose contents date from 2020.
make_old_run() {
    local d="$1/$2"
    mkdir -p "$d"
    echo "old log" > "$d/test.log"
    touch -t 202001010000 "$d/test.log"
    touch -t 202001010000 "$d"
}

# make_fresh_run <runs-dir> <name>: a run directory with a fresh file inside.
make_fresh_run() {
    local d="$1/$2"
    mkdir -p "$d"
    echo "active log" > "$d/test.log"
}

# list_runs <runs-dir>: sorted names of the run directories.
list_runs() {
    ls -1 "$1" | sort
}

# settings <keep-runs> <lock-timeout>: prints the effective values; the child's stderr goes to $tmp/a.err.
settings() {
    AMW_KEEP_RUNS="$1" AMW_LOCK_TIMEOUT_S="$2" bash -c 'source "$1"; printf "%s %s" "$AMW_KEEP_RUNS" "$AMW_LOCK_TIMEOUT_S"' sh "$LIB" 2>"$tmp/a.err"
}

# (a) Invalid numeric settings fall back to the defaults, with a warning on stderr.
got="$(settings abc x)"
check "(a) validation" "20 900" "$got"
warn_keep=no; grep -q "WARNING: ignoring invalid AMW_KEEP_RUNS" "$tmp/a.err" && warn_keep=yes
warn_lock=no; grep -q "WARNING: ignoring invalid AMW_LOCK_TIMEOUT_S" "$tmp/a.err" && warn_lock=yes
check "(a) warning AMW_KEEP_RUNS" "yes" "$warn_keep"
check "(a) warning AMW_LOCK_TIMEOUT_S" "yes" "$warn_lock"
got="$(settings 5 60)"
check "(a) valid values" "5 60" "$got"
check "(a) no warning for valid values" "" "$(cat "$tmp/a.err")"
got="$(settings 0999 -5)"
check "(a) leading zero and negative" "20 900" "$got"

# (b) With AMW_KEEP_RUNS=1, old run directories beyond the limit are removed, fresh ones are kept.
root_b="$tmp/b"
runs_b="$root_b/.build/runs"
mkdir -p "$runs_b"
make_old_run "$runs_b" "20200101-000000-1-a"
make_old_run "$runs_b" "20200101-000001-2-a"
make_fresh_run "$runs_b" "20990101-000000-3-a"
new_b="$(AMW_KEEP_RUNS=1 AMW_LOCK_TIMEOUT_S=900 bash -c 'source "$1"; amw_new_run_dir "$2" test' sh "$LIB" "$root_b")"
expected_b="$(printf '%s\n' "$(basename "$new_b")" "20990101-000000-3-a" | sort)"
check "(b) cleanup" "$expected_b" "$(list_runs "$runs_b")"

# (c) With AMW_KEEP_RUNS=1, recent run directories are never removed, even beyond the limit.
root_c="$tmp/c"
runs_c="$root_c/.build/runs"
mkdir -p "$runs_c"
make_fresh_run "$runs_c" "20990101-000000-1-a"
make_fresh_run "$runs_c" "20990101-000001-2-a"
make_fresh_run "$runs_c" "20990101-000002-3-a"
new_c="$(AMW_KEEP_RUNS=1 AMW_LOCK_TIMEOUT_S=900 bash -c 'source "$1"; amw_new_run_dir "$2" test' sh "$LIB" "$root_c")"
expected_c="$(printf '%s\n' "$(basename "$new_c")" "20990101-000000-1-a" "20990101-000001-2-a" "20990101-000002-3-a" | sort)"
check "(c) recent kept" "$expected_c" "$(list_runs "$runs_c")"

# (d) With AMW_KEEP_RUNS=1, an active run whose own directory mtime is old is kept: it has a fresh file inside.
root_d="$tmp/d"
runs_d="$root_d/.build/runs"
mkdir -p "$runs_d"
make_old_run "$runs_d" "20200101-000000-1-a"
make_fresh_run "$runs_d" "20200101-000001-2-a"
touch -t 202001010000 "$runs_d/20200101-000001-2-a"
new_d="$(AMW_KEEP_RUNS=1 AMW_LOCK_TIMEOUT_S=900 bash -c 'source "$1"; amw_new_run_dir "$2" test' sh "$LIB" "$root_d")"
expected_d="$(printf '%s\n' "$(basename "$new_d")" "20200101-000001-2-a" | sort)"
check "(d) active run with old dir mtime" "$expected_d" "$(list_runs "$runs_d")"

# (e) amw_count_test_cases counts a test-case line that xcodebuild split with its own message,
# and does not count suite lines.
log_e="$tmp/e.log"
cat >"$log_e" <<'LOG'
Test suite 'LineSplitterTests' started on 'My Mac - xctest (1)'
Test case 'LineSplitterTests/splitsOnNewlineOnly()' passed on 'My Mac - xctest (1)' (0.001 seconds)
Test case 'ChildProcessIOTests/deliversVeryLongLine2026-12-04 11:46:27.375 xcodebuild[1:2] note from xcodebuild
()' passed on 'My Mac - xctest (1)' (0.200 seconds)
Test case 'ProjectTests/decodingKeepsNormalizedPath(stored:)' passed on 'My Mac - xctest (1)' (0.000 seconds)
Test case 'ProjectTests/decodingKeepsNormalizedPath(stored:)' passed on 'My Mac - xctest (1)' (0.000 seconds)
Test case 'AgentKindTests/rawValuesAreStable()' failed on 'My Mac - xctest (1)' (0.000 seconds)
Test suite 'LineSplitterTests' passed on 'My Mac - xctest (1)'
LOG
check "(e) passed count with split line" "4" "$(bash -c 'source "$1"; amw_count_test_cases "$2" passed' sh "$LIB" "$log_e")"
check "(e) failed count" "1" "$(bash -c 'source "$1"; amw_count_test_cases "$2" failed' sh "$LIB" "$log_e")"
check "(e) empty log" "0" "$(bash -c 'source "$1"; amw_count_test_cases "$2" passed' sh "$LIB" /dev/null)"

if [[ $failed -ne 0 ]]; then
    echo "RUN-LIB TEST FAILED ($failed of $cases cases)" >&2
    exit 1
fi
echo "RUN-LIB TEST OK ($cases cases)"
