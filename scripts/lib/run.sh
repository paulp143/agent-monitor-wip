# shellcheck shell=bash
# Shared helpers for build.sh and test.sh (loaded with `source`, not executed).
# Parallel-safe: every invocation gets its own run directory for log and xcresult.
# xcodebuild runs under a lock because all runs share .build/DerivedData.
# The lock uses lockf(1) from macOS (there is no flock(1) on macOS). It is a kernel lock:
# when the holding process ends, even via kill -9, the lock is released. Stale locks cannot occur.

AMW_LOCK_TIMEOUT_S="${AMW_LOCK_TIMEOUT_S:-900}"
AMW_KEEP_RUNS="${AMW_KEEP_RUNS:-20}"
if ! [[ $AMW_LOCK_TIMEOUT_S =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
    echo "WARNING: ignoring invalid AMW_LOCK_TIMEOUT_S='$AMW_LOCK_TIMEOUT_S', using 900" >&2
    AMW_LOCK_TIMEOUT_S=900
fi
if ! [[ $AMW_KEEP_RUNS =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
    echo "WARNING: ignoring invalid AMW_KEEP_RUNS='$AMW_KEEP_RUNS', using 20" >&2
    AMW_KEEP_RUNS=20
fi

# Creates .build/runs/<YYYYMMDD-hhmmss>-<PID>-<kind>/ and prints its path.
# Keeps the newest AMW_KEEP_RUNS run directories; older ones are removed only if they have been idle
# for longer than the lock timeout, so active runs of parallel invocations are never deleted.
amw_new_run_dir() {
    local root="$1" kind="$2"
    local runs="$root/.build/runs"
    local dir="$runs/$(date +%Y%m%d-%H%M%S)-$$-$kind"
    mkdir -p "$dir"
    local old
    find "$runs" -mindepth 1 -maxdepth 1 -type d | sort -r | tail -n +"$((AMW_KEEP_RUNS + 1))" \
        | while IFS= read -r old; do
            # Remove only if nothing inside changed within the lock timeout (an active run keeps writing its log).
            if [[ -z "$(find "$old" -mmin -"$(( AMW_LOCK_TIMEOUT_S / 60 + 1 ))" 2>/dev/null | head -n 1)" ]]; then rm -rf "$old"; fi
          done
    printf '%s\n' "$dir"
}

# Runs the command under the lock .build/xcodebuild.lock and returns its exit code.
# If the lock is busy, a notice goes to fd 3 (callers use `3>&2 >"$LOG" 2>&1`) and the call waits
# at most AMW_LOCK_TIMEOUT_S seconds. Afterwards amw_lock_missed tells whether the command ran.
# The command itself does not get fd 3, so lingering xcodebuild helper processes cannot keep a pipe open.
amw_with_xcode_lock() {
    local root="$1" run_dir="$2"
    shift 2
    local lock="$root/.build/xcodebuild.lock"
    if ! command -v lockf >/dev/null 2>&1; then
        echo "ERROR: lockf(1) is missing, the scripts only run on macOS" >&3
        return 2
    fi
    if ! lockf -k -s -t 0 "$lock" true; then
        echo "Waiting for the xcodebuild lock (another run is active, at most ${AMW_LOCK_TIMEOUT_S}s) ..." >&3
    fi
    lockf -k -t "$AMW_LOCK_TIMEOUT_S" "$lock" \
        /bin/sh -c ': > "$1"; shift; exec "$@"' sh "$run_dir/.lock-acquired" "$@" 3>&-
}

# Exit 0 if amw_with_xcode_lock could not start the command (lock not free or lockf missing).
amw_lock_missed() {
    [[ ! -e "$1/.lock-acquired" ]]
}

# amw_count_test_cases <log> <passed|failed>: number of Swift Testing cases with that result in the log.
# Counts occurrences of "()' passed on '" instead of lines starting with "Test case": xcodebuild can write
# its own messages into the middle of a test-case line, which splits it so the line no longer starts with
# "Test case" (observed: 429 instead of 430). Test-case names always end with ")"; suite names do not.
amw_count_test_cases() {
    local count
    count="$(grep -aoE "\)' $2 on '" "$1" | wc -l)" || count=0
    printf '%s\n' "$((count))"
}
