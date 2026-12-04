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

# (a) Invalid numeric settings fall back to the defaults.
got="$(AMW_KEEP_RUNS=abc AMW_LOCK_TIMEOUT_S=x bash -c 'source "$1"; printf "%s %s" "$AMW_KEEP_RUNS" "$AMW_LOCK_TIMEOUT_S"' sh "$LIB")"
check "(a) validation" "20 900" "$got"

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

if [[ $failed -ne 0 ]]; then
    echo "RUN-LIB TEST FAILED ($failed of $cases cases)" >&2
    exit 1
fi
echo "RUN-LIB TEST OK ($cases cases)"
