#!/bin/bash
# Keep the stage log and last active XCTest even if the runner stalls. The
# workflow's outer timeout leaves a margin for diagnostics and artifact upload.
set -euo pipefail
name=$1
seconds=$2
shift 2
[[ "$name" =~ ^[a-z-]+$ && "$seconds" =~ ^[1-9][0-9]*$ && $# -gt 0 ]]
directory="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/test-diagnostics/$name"
mkdir -p "$directory"
log="$directory/output.log"

# Job control gives this command its own process group. Do not collect command
# arguments, environment variables or unrelated processes in the artifact.
set -m
( set +m; export NSUnbufferedIO=YES; "$@" 2>&1 | tee "$log" ) &
stage=$!
cleanup() {
    if kill -0 -- "-$stage" 2>/dev/null; then
        kill -TERM -- "-$stage" 2>/dev/null || true
        sleep 1
        kill -KILL -- "-$stage" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM
deadline=$((SECONDS + seconds))
while kill -0 "$stage" 2>/dev/null; do
    if (( SECONDS >= deadline )); then
        echo "::error::$name exceeded $seconds seconds"
        grep -E 'Test (Case|Suite) ' "$log" | tail -12 | tee "$directory/last-tests.txt" || true
        ps -axo pid,ppid,pgid,etime,%cpu,rss,comm | awk -v group="$stage" '$3 == group' > "$directory/processes.txt"
        pid=$(awk '/(xctest|swift-test)$/ {print $1;exit}' "$directory/processes.txt")
        if [[ -n "$pid" ]]; then
            /usr/bin/sample "$pid" 2 -file "$directory/xctest.txt" || true
        fi
        exit 124
    fi
    sleep 1
done
status=0
wait "$stage" || status=$?
if (( status != 0 )); then
    cleanup
    trap - EXIT
    exit "$status"
fi
trap - EXIT
case "$name" in
    helper|logic|windows)
        grep -q 'Test Case .* passed ' "$log" || { echo "::error::No passing tests in $name"; exit 1; }
        ;;
esac
