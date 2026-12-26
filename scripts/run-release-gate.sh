#!/usr/bin/env bash
# This repository's release gate: the suite on this host and the suite in the
# Linux test container, at the same time. Both must pass (TRACKER §91).
#
# Why: commits here stay local until a ship, so no CI sees them, and a gate that
# runs on macOS alone cannot see a failure that only Linux has. Measured
# 2026-12-26, 2756 tests a side: 8m05s together, about 12 minutes in turn.
#
# scripts/run-tests.sh hands over to this when Manifest's gate calls it, with the
# gate's own arguments. By hand: ./scripts/run-release-gate.sh --tier full --no-cache
#
# A docker that hangs must not hang a ship (§80), so neither wait on it is open:
#   MANIFEST_CLI_TEST_GATE_DOCKER_WAIT  seconds docker has to answer (15)
#   MANIFEST_CLI_TEST_GATE_LINUX_WAIT   seconds the Linux suite has to end after
#                                       the host suite has (1800)

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset MANIFEST_CLI_RELEASE_GATE_RUN   # or run-tests.sh would hand over again

DOCKER_WAIT="${MANIFEST_CLI_TEST_GATE_DOCKER_WAIT:-15}"
LINUX_WAIT="${MANIFEST_CLI_TEST_GATE_LINUX_WAIT:-1800}"
[[ "$DOCKER_WAIT" =~ ^[0-9]+$ ]] || DOCKER_WAIT=15
[[ "$LINUX_WAIT" =~ ^[0-9]+$ ]] || LINUX_WAIT=1800

# True once process $1 has ended; false if it is still running after $2 seconds.
ended_within() {
    local pid="$1" deadline=$((SECONDS + $2))
    while kill -0 "$pid" 2>/dev/null; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.2
    done
}

docker version >/dev/null 2>&1 &
probe=$!
if ! ended_within "$probe" "$DOCKER_WAIT"; then
    kill -9 "$probe" 2>/dev/null
    wait "$probe" 2>/dev/null
    probe_status=1
else
    wait "$probe"
    probe_status=$?
fi
if [ "$probe_status" -ne 0 ]; then
    echo "❌ Docker does not answer, so the Linux half of this gate cannot run. No tests were started." >&2
    echo "   Start Docker, check it with 'docker version', and run the ship again." >&2
    exit 1
fi

# The container gets the gate's selection, but its own job count: the host's
# CPU count is not the container's.
linux_args=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --jobs|-j) host_jobs=("$1" "${2:-}"); shift; [ "$#" -eq 0 ] || shift ;;
        --jobs=*)  host_jobs=("$1"); shift ;;
        *)         linux_args+=("$1"); shift ;;
    esac
done
host_args=()
[ "${#linux_args[@]}" -eq 0 ] || host_args+=("${linux_args[@]}")
[ -z "${host_jobs+x}" ] || host_args+=("${host_jobs[@]}")
linux_args+=(--jobs auto)

mkdir -p "$REPO_ROOT/.test-cache" || exit 1
linux_log="$REPO_ROOT/.test-cache/release-gate-linux.log"
container="manifest-cli-tests-gate-$$"

echo "🐧 Linux suite started in a container beside this one; its output is in $linux_log"
MANIFEST_CLI_TEST_CONTAINER_NAME="$container" MANIFEST_CLI_TEST_CONTAINER_READONLY=1 \
    "$REPO_ROOT/scripts/run-tests-container.sh" "${linux_args[@]}" > "$linux_log" 2>&1 </dev/null &
linux=$!

# Ctrl-C reaches the host suite but not a background job, and killing the docker
# client does not stop its container, so stop both here on any early exit.
stop_linux() {
    kill -0 "$linux" 2>/dev/null || return 0
    docker kill "$container" >/dev/null 2>&1 &
    ended_within "$!" "$DOCKER_WAIT" || kill -9 "$!" 2>/dev/null
    kill "$linux" 2>/dev/null
}
trap stop_linux EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"$REPO_ROOT/scripts/run-tests.sh" "${host_args[@]}"
host_status=$?

kill -0 "$linux" 2>/dev/null && echo "🐧 The suite on this host has ended; waiting for the Linux suite..."
if ended_within "$linux" "$LINUX_WAIT"; then
    wait "$linux"
    linux_status=$?
    if [ "$linux_status" -eq 0 ]; then
        echo "✅ Linux suite passed: $(grep -c '^ok ' "$linux_log") tests."
    else
        echo "❌ Linux suite FAILED (exit $linux_status). Full output: $linux_log" >&2
        # Name the failures; with none, the end of the log says what went wrong.
        grep -A 12 '^not ok ' "$linux_log" >&2 || tail -n 20 "$linux_log" >&2
    fi
else
    linux_status=1
    echo "❌ The Linux suite did not finish within ${LINUX_WAIT}s of the one on this host, so it was stopped. Output so far: $linux_log" >&2
fi

[ "$host_status" -eq 0 ] || echo "❌ The suite on this host FAILED (exit $host_status)." >&2
[ "$host_status" -eq 0 ] && [ "$linux_status" -eq 0 ]
