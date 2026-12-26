#!/usr/bin/env bats

# This repository's release gate runs its suite twice at once (§91): on the
# host, and in the Linux test container. scripts/run-release-gate.sh joins the
# two; scripts/run-tests.sh hands over to it when Manifest's gate calls.
#
# The two suites are stubs here: what is tested is the verdict made from them.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    REPO="$SCRATCH/repo"
    mkdir -p "$REPO/scripts" "$REPO/modules/core" "$REPO/tests" "$SCRATCH/bin"
    cp "$TEST_REPO_ROOT/scripts/run-tests.sh" "$REPO/scripts/real-run-tests.sh"
    cp "$TEST_REPO_ROOT/scripts/run-release-gate.sh" "$REPO/scripts/"
    cp "$TEST_REPO_ROOT/modules/core/manifest-requirements.sh" "$REPO/modules/core/"
    export CALLS="$SCRATCH/calls"
    : > "$CALLS"
    stub_docker 'exit 0'
    stub_suite run-tests.sh host 0
    stub_suite run-tests-container.sh linux 0
    export PATH="$SCRATCH/bin:$PATH"
}

teardown() {
    rm -rf "${SCRATCH:?}"
}

# A docker whose `version` does $1; every call is recorded.
stub_docker() {
    printf '#!/usr/bin/env bash\necho "docker $*" >> "%s"\n[ "$1" = version ] || exit 0\n%s\n' "$CALLS" "$1" > "$SCRATCH/bin/docker"
    chmod +x "$SCRATCH/bin/docker"
}

# stub_suite <file> <label> <exit code> [extra shell line]
stub_suite() {
    local result="ok 1 $2 case"
    [ "$3" -eq 0 ] || result="not ok 1 $2 case"
    {
        echo '#!/usr/bin/env bash'
        printf 'echo "%s args=[$*] ro=[${MANIFEST_CLI_TEST_CONTAINER_READONLY-}] gate=[${MANIFEST_CLI_RELEASE_GATE_RUN-unset}] paths=[${MANIFEST_CLI_TEST_CHANGED_PATHS-}]" >> "%s"\n' "$2" "$CALLS"
        echo "${4:-:}"
        printf 'echo "%s"\nexit %s\n' "$result" "$3"
    } > "$REPO/scripts/$1"
    chmod +x "$REPO/scripts/$1"
}

gate() { run "$REPO/scripts/run-release-gate.sh" --tier full --jobs 7 --no-cache "$@"; }

@test "linux leg: both suites green passes, and the Linux one gets the same selection on a read-only checkout (§91)" {
    MANIFEST_CLI_TEST_CHANGED_PATHS="docs/a.md" gate --changed
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qF 'host args=[--tier full --no-cache --changed --jobs 7]' "$CALLS"
    # The host's job count is not the container's.
    grep -qF 'linux args=[--tier full --no-cache --changed --jobs auto] ro=[1] gate=[unset] paths=[docs/a.md]' "$CALLS"
    [[ "$output" == *"Linux suite passed"* ]]
}

@test "linux leg: the two suites run at the same time (§91)" {
    # Each waits for the other to have started; one after the other never ends well.
    local meet='touch "'"$SCRATCH"'/$(basename "$0")"; for i in $(seq 100); do [ -e "'"$SCRATCH"'/run-tests.sh" ] && [ -e "'"$SCRATCH"'/run-tests-container.sh" ] && break; sleep 0.1; done; [ "$i" -lt 100 ] || exit 9'
    stub_suite run-tests.sh host 0 "$meet"
    stub_suite run-tests-container.sh linux 0 "$meet"
    gate
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "linux leg: a red Linux suite fails the gate and names the test (§91)" {
    stub_suite run-tests-container.sh linux 1
    gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"Linux suite FAILED"* ]]
    [[ "$output" == *"not ok 1 linux case"* ]]
}

@test "linux leg: a red host suite fails the gate, and the Linux verdict is still given (§91)" {
    stub_suite run-tests.sh host 1
    gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"Linux suite passed"* ]]
}

@test "linux leg: docker that does not answer fails at once, before any test runs (§91, §80)" {
    stub_docker 'exec sleep 60'
    SECONDS=0
    MANIFEST_CLI_TEST_GATE_DOCKER_WAIT=1 gate
    [ "$status" -ne 0 ]
    [ "$SECONDS" -lt 20 ]
    [[ "$output" == *"Docker does not answer"* ]]
    refute grep -qE '^(host|linux) ' "$CALLS"
}

@test "linux leg: docker that answers with an error fails at once, before any test runs (§91)" {
    stub_docker 'exit 1'
    gate
    [ "$status" -ne 0 ]
    [[ "$output" == *"Docker does not answer"* ]]
    refute grep -qE '^(host|linux) ' "$CALLS"
}

@test "linux leg: a Linux suite that never ends is stopped, and the gate fails (§91, §80)" {
    stub_suite run-tests-container.sh linux 0 'exec sleep 60'
    SECONDS=0
    MANIFEST_CLI_TEST_GATE_LINUX_WAIT=1 gate
    [ "$status" -ne 0 ]
    [ "$SECONDS" -lt 20 ]
    [[ "$output" == *"did not finish"* ]]
    grep -qE '^docker kill manifest-cli-tests-gate-[0-9]+$' "$CALLS"
}

@test "linux leg: a red Linux suite refuses the ship, through the real gate and the real runner (§91)" {
    load_modules "workflow/manifest-orchestrator.sh"
    # The real runner in place; the host suite behind it is a bats that passes.
    cp "$REPO/scripts/real-run-tests.sh" "$REPO/scripts/run-tests.sh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$REPO/scripts/check-safety-contracts.sh"
    printf '#!/usr/bin/env bash\necho "1..1"; echo "ok 1 host"\n' > "$SCRATCH/bin/bats"
    chmod +x "$SCRATCH/bin/bats"
    export MANIFEST_CLI_PROJECT_ROOT="$REPO" MANIFEST_CLI_RELEASE_GATE=local-tests MANIFEST_CLI_RELEASE_GATE_JOBS=1
    run manifest_release_gate_run pre-bump
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -q '^linux ' "$CALLS"

    stub_suite run-tests-container.sh linux 1
    run manifest_release_gate_run pre-bump
    [ "$status" -ne 0 ]
    [[ "$output" == *"Linux suite FAILED"* ]]
    [[ "$output" == *"No version changes were made"* ]]
}

@test "linux leg: the runner called by hand, not by the gate, starts no container (§91)" {
    cp "$REPO/scripts/real-run-tests.sh" "$REPO/scripts/run-tests.sh"
    unset MANIFEST_CLI_RELEASE_GATE_RUN
    run "$REPO/scripts/run-tests.sh" --jobs 1 --print-cmd
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -s "$CALLS" ]
}
