#!/usr/bin/env bats
# §5.10 smoke tier (safety-contract suite)
# bats file_tags=smoke

# Coverage for the release gate (MANIFEST_CLI_RELEASE_GATE / release.gate):
# the single self-describing policy that blocks a release until verification
# passes. Exercises policy normalization, the pre-bump local-tests phase, the
# post-push remote-ci phase, the loud+audited `none` bypass, and that an
# injection-shaped value is rejected rather than executed.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    export SCRATCH
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/proj"
    export HOME
    export MANIFEST_CLI_PROJECT_ROOT="$SCRATCH/proj"

    # Minimal module stack for the gate functions.
    export MANIFEST_CLI_CORE_MODULES_DIR="$TEST_REPO_ROOT/modules"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-requirements.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-shared-utils.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/workflow/manifest-orchestrator.sh"

    # Keep the actions waiter fast and offline by default; individual remote-ci
    # tests install the gh stub and set their own contract.
    export MANIFEST_CLI_GITHUB_ACTIONS_TIMEOUT_SECONDS=1
    export MANIFEST_CLI_GITHUB_ACTIONS_POLL_SECONDS=1
    unset MANIFEST_CLI_RELEASE_GATE MANIFEST_CLI_RELEASE_GATE_COMMAND
    unset MANIFEST_CLI_RELEASE_GATE_REASON
    unset MANIFEST_CLI_RELEASE_GATE_JOBS
    unset MANIFEST_CLI_SHIP_STATUS_FILE
}

teardown() {
    cd /tmp || true
    [ -n "$SCRATCH" ] && [ -d "$SCRATCH" ] && rm -rf "$SCRATCH"
}

# --- policy normalization ---------------------------------------------------

@test "release_gate: default policy is local-tests" {
    run manifest_release_gate_policy
    [ "$status" -eq 0 ]
    [ "$output" = "local-tests" ]
}

@test "release_gate: policy tolerates whitespace and case" {
    MANIFEST_CLI_RELEASE_GATE=" Remote-CI " run manifest_release_gate_policy
    [ "$status" -eq 0 ]
    [ "$output" = "remote-ci" ]
}

@test "release_gate: unknown policy is rejected, never silently disabled" {
    MANIFEST_CLI_RELEASE_GATE="garbage" run manifest_release_gate_policy
    [ "$status" -eq 2 ]
    grep -q "Invalid release_gate" <<<"$output"
}

@test "release_gate: injection-shaped value is rejected and not executed" {
    MANIFEST_CLI_RELEASE_GATE='none; touch pwned' run manifest_release_gate_run "pre-bump"
    [ "$status" -ne 0 ]
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/pwned" ]
    [ ! -e "pwned" ]
}

# --- pre-bump: local-tests --------------------------------------------------

@test "release_gate: local-tests passes when the test command succeeds" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="true"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    grep -q "tests passed" <<<"$output"
}

@test "release_gate: local-tests fails fast when the test command fails" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="false"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "Release gate failed" <<<"$output"
    grep -q "No version changes were made" <<<"$output"
}

@test "release_gate: local-tests runs the command in MANIFEST_CLI_PROJECT_ROOT" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="touch ran.marker"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ -e "$MANIFEST_CLI_PROJECT_ROOT/ran.marker" ]
}

# --- clean-room PATH floor: never strand the gate without core tools ---------
# The gate runs in an `env -i` clean room. If manifest is invoked from a shell
# whose PATH was clobbered (e.g. an IDE/agent terminal that reset its env after
# an interrupt), the gate must NOT inherit a broken PATH and fail with "tr/date
# don't resolve". The floor guarantees system + Homebrew dirs are always present.

@test "release_gate: PATH floor restores system dirs when the caller PATH is empty" {
    run _manifest_gate_path_floor ""
    [ "$status" -eq 0 ]
    [[ "$output" == *"/usr/bin"* ]]
    [[ "$output" == *":/bin:"* ]]
    [[ "$output" == *"/opt/homebrew/bin"* ]]
}

@test "release_gate: PATH floor keeps inherited entries first, appends the floor" {
    run _manifest_gate_path_floor "/caller/only"
    [ "$status" -eq 0 ]
    [[ "$output" == "/caller/only:"* ]]
    [[ "$output" == *"/usr/bin"* ]]
    [[ "$output" == *":/bin:"* ]]
}

@test "release_gate: clean room forwards the host-writes opt-out, and nothing else of the caller's MANIFEST_CLI_* env" {
    # The scaffolded gate reads MANIFEST_CLI_RELEASE_GATE_HOST_WRITES to decide
    # whether the checkout is mounted read-write; a clean room that dropped it
    # would make the opt-out silently inert.
    MANIFEST_CLI_RELEASE_GATE_HOST_WRITES=true MANIFEST_CLI_RELEASE_GATE_TIER=smoke \
        run _manifest_release_gate_exec "$MANIFEST_CLI_PROJECT_ROOT" bash -c 'echo "writes=${MANIFEST_CLI_RELEASE_GATE_HOST_WRITES-unset} tier=${MANIFEST_CLI_RELEASE_GATE_TIER-unset}"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"writes=true tier=unset"* ]]
    # The value is forwarded as the caller holds it: a ship has already
    # defaulted it to `false` (set_default_configuration), and a bare
    # caller holds it empty, which the gate reads as false. Both reach the
    # clean room unchanged; the test supplies each rather than assuming
    # which one its own environment carries.
    MANIFEST_CLI_RELEASE_GATE_HOST_WRITES=false \
        run _manifest_release_gate_exec "$MANIFEST_CLI_PROJECT_ROOT" bash -c 'echo "writes=[${MANIFEST_CLI_RELEASE_GATE_HOST_WRITES-unset}]"'
    [[ "$output" == *"writes=[false]"* ]]
    MANIFEST_CLI_RELEASE_GATE_HOST_WRITES= \
        run _manifest_release_gate_exec "$MANIFEST_CLI_PROJECT_ROOT" bash -c 'echo "writes=[${MANIFEST_CLI_RELEASE_GATE_HOST_WRITES-unset}]"'
    [[ "$output" == *"writes=[]"* ]]
}

@test "release_gate: clean room resolves core tools (tr/date/git) via the floor" {
    run _manifest_release_gate_exec "$MANIFEST_CLI_PROJECT_ROOT" bash -c 'command -v tr && command -v date && command -v git'
    [ "$status" -eq 0 ]
    [[ "$output" == *"tr"* ]]
    [[ "$output" == *"date"* ]]
    [[ "$output" == *"git"* ]]
}

@test "release_gate: local-tests auto-detects ./scripts/run-tests.sh" {
    mkdir -p "$MANIFEST_CLI_PROJECT_ROOT/scripts"
    cat > "$MANIFEST_CLI_PROJECT_ROOT/scripts/run-tests.sh" <<'EOF'
#!/usr/bin/env bash
touch "$PWD/autodetect.marker"
exit 0
EOF
    chmod +x "$MANIFEST_CLI_PROJECT_ROOT/scripts/run-tests.sh"
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ -e "$MANIFEST_CLI_PROJECT_ROOT/autodetect.marker" ]
}

@test "release_gate: local-tests with no resolvable command FAILS CLOSED (no silent bypass)" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    # No gate_command, no scripts/run-tests.sh in MANIFEST_CLI_PROJECT_ROOT. A gate that
    # silently proceeds on "no tests" is a bypass; the gate must block instead.
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "no test command found" <<<"$output"
    grep -q "refusing to release unverified" <<<"$output"
}

@test "release_gate: 'all' with no resolvable command also fails closed" {
    export MANIFEST_CLI_RELEASE_GATE="all"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "refusing to release unverified" <<<"$output"
}

# --- pre-bump: gate tier (release.gate_tier) --------------------------------

@test "release_gate: default tier is full" {
    run manifest_release_gate_tier
    [ "$status" -eq 0 ]
    [ "$output" = "full" ]
}

@test "release_gate: tier tolerates whitespace and case" {
    MANIFEST_CLI_RELEASE_GATE_TIER=" Smoke " run manifest_release_gate_tier
    [ "$status" -eq 0 ]
    [ "$output" = "smoke" ]
}

@test "release_gate: unknown tier is rejected, never silently shrunk" {
    MANIFEST_CLI_RELEASE_GATE_TIER="quick" run manifest_release_gate_tier
    [ "$status" -eq 2 ]
    grep -q "Invalid release_gate_tier" <<<"$output"
}

@test "release_gate: an invalid tier hard-stops the gate (no run, no release)" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="touch should-not-run.marker"
    export MANIFEST_CLI_RELEASE_GATE_TIER="quick"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/should-not-run.marker" ]
}

# A stub run-tests.sh records the args it was invoked with so we can assert the
# tier was threaded through to the auto-detected entrypoint.
_install_recording_runtests() {
    mkdir -p "$MANIFEST_CLI_PROJECT_ROOT/scripts"
    cat > "$MANIFEST_CLI_PROJECT_ROOT/scripts/run-tests.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$PWD/runtests.args"
exit 0
EOF
    chmod +x "$MANIFEST_CLI_PROJECT_ROOT/scripts/run-tests.sh"
}

# A host with $1 CPUs, and GNU parallel when $2 is "gnu" (moreutils' unrelated
# `parallel` otherwise, which run-tests.sh cannot use).
_stub_host() {
    mkdir -p "$SCRATCH/bin"
    printf '#!/bin/sh\necho %s\n' "$1" > "$SCRATCH/bin/nproc"
    if [ "${2:-gnu}" = "gnu" ]; then
        printf '#!/bin/sh\necho "GNU parallel 20261122"\n' > "$SCRATCH/bin/parallel"
    else
        printf '#!/bin/sh\necho "parallel: moreutils"\n' > "$SCRATCH/bin/parallel"
    fi
    chmod +x "$SCRATCH/bin/nproc" "$SCRATCH/bin/parallel"
    export PATH="$SCRATCH/bin:$PATH"
}

@test "release_gate: auto-detected run-tests.sh runs the full tier, one job per CPU by default" {
    _install_recording_runtests
    _stub_host 7 gnu
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    # release.gate_jobs defaults to auto: the host's CPU count, handed to the
    # runner as a number (a project's own runner may accept only integers).
    # --no-cache: the gate never honors the §5.10 green-run cache — a release
    # must observe the suite passing here, not trust a prior cached run.
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier full --jobs 7 --no-cache" ]
}

@test "release_gate: gate_tier=smoke threads --tier smoke to run-tests.sh with the same job count" {
    _install_recording_runtests
    _stub_host 7 gnu
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_TIER="smoke"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier smoke --jobs 7 --no-cache" ]
}

@test "release_gate: gate_jobs auto runs serially, and says so, on a host without GNU parallel" {
    _install_recording_runtests
    _stub_host 7 moreutils
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_JOBS="auto"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier full --jobs 1 --no-cache" ]
    [[ "$output" == *"GNU parallel"*"serially"* ]]
}

@test "release_gate: gate_jobs takes a number as given" {
    _install_recording_runtests
    _stub_host 7 gnu
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_JOBS=" 12 "
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier full --jobs 12 --no-cache" ]
    export MANIFEST_CLI_RELEASE_GATE_JOBS="1"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier full --jobs 1 --no-cache" ]
}

@test "release_gate: an unreadable gate_jobs runs serially and names the value" {
    _install_recording_runtests
    _stub_host 7 gnu
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    local v
    for v in fast 0 -3 2x; do
        rm -f "$MANIFEST_CLI_PROJECT_ROOT/runtests.args"
        MANIFEST_CLI_RELEASE_GATE_JOBS="$v" run manifest_release_gate_run "pre-bump"
        [ "$status" -eq 0 ]
        [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier full --jobs 1 --no-cache" ]
        [[ "$output" == *"gate_jobs"*"'$v'"* ]]
    done
}

@test "release_gate: gate_jobs auto runs serially when the CPU count cannot be read" {
    _install_recording_runtests
    _stub_host "" gnu
    printf '#!/bin/sh\nexit 1\n' > "$SCRATCH/bin/sysctl"
    chmod +x "$SCRATCH/bin/sysctl"
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier full --jobs 1 --no-cache" ]
}

# --- grace period after a ship (§136) ----------------------------------------
# A project with the auto-detected runner, one release tagged, and a full-pass
# record for the tagged commit stamped $1 seconds ago on system $2.
_grace_fixture() {
    local age="${1:-60}" os="${2:-$(uname -s)}" proj="$MANIFEST_CLI_PROJECT_ROOT"
    mkdir -p "$proj/scripts" "$proj/modules/git"
    # The stub declares --changed, as Manifest's own runner does.
    printf '#!/bin/sh\n# --changed)\nexit 0\n' > "$proj/scripts/run-tests.sh"
    chmod +x "$proj/scripts/run-tests.sh"
    echo "# a" > "$proj/modules/git/a.sh"
    git -C "$proj" init -q
    git -C "$proj" config user.email t@example.com
    git -C "$proj" config user.name T
    git -C "$proj" add -A
    git -C "$proj" commit -q -m first
    git -C "$proj" tag v1.0.0
    mkdir -p "$proj/.manifest-cli"
    printf '%s %s %s full\n' "$(( $(date -u +%s) - age ))" "$(git -C "$proj" rev-parse HEAD)" "$os" \
        > "$proj/.manifest-cli/release-gate-full-pass"
    # The ship that made that pass then tagged v1.0.0 and stamped the record.
    MANIFEST_CLI_PROJECT_ROOT="$proj" _manifest_gate_record_full_pass_tag v1.0.0
    # New work since the ship: one committed, one not yet committed.
    echo "# b" > "$proj/modules/git/b.sh"
    git -C "$proj" add modules/git/b.sh
    git -C "$proj" commit -q -m second
    echo "# c" >> "$proj/modules/git/a.sh"
    # ...and one not yet added: the runner's own ls-files is replaced by this list.
    echo "# new" > "$proj/modules/git/new.sh"
    unset MANIFEST_CLI_RELEASE_GATE_GRACE_WITHIN
    # These tests are about narrowing, not the job count.
    export MANIFEST_CLI_RELEASE_GATE_JOBS=1
}

@test "release_gate: within the grace period after a ship, the gate tests only what changed since its tag (§136)" {
    _grace_fixture 600
    _manifest_release_gate_test_command "full" >/dev/null
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[*]}" = "./scripts/run-tests.sh --tier full --jobs 1 --no-cache --changed" ]
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "1" ]
    [ "$_MANIFEST_CLI_GATE_GRACE_PATHS" = "$(printf 'modules/git/a.sh\nmodules/git/b.sh\nmodules/git/new.sh')" ]
}

@test "release_gate: outside the grace window, on another system, with grace off, or after a smoke-tier pass, the gate runs the full suite (§136)" {
    _grace_fixture 7200
    _manifest_release_gate_test_command "full" >/dev/null
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[*]}" = "./scripts/run-tests.sh --tier full --jobs 1 --no-cache" ]
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]

    rm -rf "$MANIFEST_CLI_PROJECT_ROOT"; mkdir -p "$MANIFEST_CLI_PROJECT_ROOT"
    _grace_fixture 60 "NotThisSystem"
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]

    rm -rf "$MANIFEST_CLI_PROJECT_ROOT"; mkdir -p "$MANIFEST_CLI_PROJECT_ROOT"
    _grace_fixture 60
    export MANIFEST_CLI_RELEASE_GATE_GRACE_WITHIN=off
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[*]}" = "./scripts/run-tests.sh --tier full --jobs 1 --no-cache" ]

    # A smoke-tier pass earns no full-tier grace.
    rm -rf "$MANIFEST_CLI_PROJECT_ROOT"; mkdir -p "$MANIFEST_CLI_PROJECT_ROOT"
    unset MANIFEST_CLI_RELEASE_GATE_GRACE_WITHIN
    _grace_fixture 60
    sed -i.bak 's/ full / smoke /' "$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-full-pass"
    grep -q ' smoke ' "$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-full-pass"
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]
}

@test "release_gate: in the grace period the runner receives --changed and the changed paths, and a narrowed pass keeps the window (§136)" {
    _grace_fixture 600
    printf '#!/bin/sh\n# --changed)\nprintf "%%s\\n" "$*" > runtests.args\nprintf "%%s" "$MANIFEST_CLI_TEST_CHANGED_PATHS" > runtests.paths\nexit 0\n' \
        > "$MANIFEST_CLI_PROJECT_ROOT/scripts/run-tests.sh"
    local before
    before="$(cat "$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-full-pass")"
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [[ "$output" == *"grace period"* ]]
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.args")" = "--tier full --jobs 1 --no-cache --changed" ]
    # The recording runner above is itself a change since the tag.
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/runtests.paths")" = "$(printf 'modules/git/a.sh\nmodules/git/b.sh\nmodules/git/new.sh\nscripts/run-tests.sh')" ]
    [ "$(cat "$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-full-pass")" = "$before" ]
}

@test "release_gate: a runner that does not implement --changed is never narrowed, inside the window or not (§136)" {
    _grace_fixture 60
    # The gate `manifest init` scaffolds accepts only --tier/--jobs/--no-cache.
    printf '#!/bin/sh\nexit 0\n' > "$MANIFEST_CLI_PROJECT_ROOT/scripts/run-tests.sh"
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[*]}" = "./scripts/run-tests.sh --tier full --jobs 1 --no-cache" ]
}

@test "release_gate: a full pass whose release was never tagged earns no grace (§136)" {
    _grace_fixture 60
    # Re-point the record at the untagged commit: that gate passed, but no
    # release followed it.
    printf '%s %s %s full\n' "$(date -u +%s)" "$(git -C "$MANIFEST_CLI_PROJECT_ROOT" rev-parse HEAD)" "$(uname -s)" \
        > "$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-full-pass"
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]
}

@test "release_gate: the ship stamps its tag onto the full-pass record it wrote, and never onto an earlier one (§136)" {
    _grace_fixture 60
    local rec="$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-full-pass"
    [ "$(awk '{print $5}' "$rec")" = "v1.0.0" ]
    # A narrowed ship tags v1.1.0 but wrote no record: the stamp stays v1.0.0.
    git -C "$MANIFEST_CLI_PROJECT_ROOT" tag v1.1.0
    _manifest_gate_record_full_pass_tag v1.1.0
    [ "$(awk '{print $5}' "$rec")" = "v1.0.0" ]
    # ...so the next ship in the window gets no grace: v1.1.0 was never run in full.
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]
}

@test "release_gate: any tag since the stamped one ends the grace, so its changes cannot drop out (§136)" {
    _grace_fixture 600
    local proj="$MANIFEST_CLI_PROJECT_ROOT"
    echo "# broken" > "$proj/modules/git/broken.sh"
    git -C "$proj" add modules/git/broken.sh
    git -C "$proj" commit -q -m wip
    git -C "$proj" tag wip
    echo "# d" > "$proj/modules/git/d.sh"
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "0" ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[*]}" = "./scripts/run-tests.sh --tier full --jobs 1 --no-cache" ]
}

@test "release_gate: a file moved since the tag is listed under its old path too, so a move out of modules/core/ cannot hide (§136)" {
    _grace_fixture 600
    local proj="$MANIFEST_CLI_PROJECT_ROOT"
    # An exact move of a file the tag holds: rename detection would list only
    # the new path, and the old folder's fail-safe would never see it.
    git -C "$proj" checkout -q -- modules/git/a.sh
    mkdir -p "$proj/lib"
    git -C "$proj" mv modules/git/a.sh lib/a.sh
    _manifest_release_gate_test_command "full" >/dev/null
    [ "$_MANIFEST_CLI_GATE_GRACE_ACTIVE" = "1" ]
    [ "$_MANIFEST_CLI_GATE_GRACE_PATHS" = "$(printf 'lib/a.sh\nmodules/git/a.sh\nmodules/git/b.sh\nmodules/git/new.sh')" ]
}

@test "release_gate: a configured gate_command owns its tiering (no --tier appended)" {
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="my-runner --everything"
    MANIFEST_CLI_RELEASE_GATE_ARGV=()
    _manifest_release_gate_test_command "smoke"
    [ "${#MANIFEST_CLI_RELEASE_GATE_ARGV[@]}" -eq 2 ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[0]}" = "my-runner" ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[1]}" = "--everything" ]
}

@test "release_gate: a configured gate_command is tokenized to argv, NOT shell-evaluated" {
    # The classic config-to-RCE: a committed manifest.config.yaml sets
    # release.gate_command to a value that, under `bash -c`, would run arbitrary
    # commands. Resolved as argv, whitespace-delimited tokens are literal — there
    # is no shell to interpret `;`, `&&`, `$()`, etc. token[0] becomes the program
    # name verbatim (here 'true;' with the semicolon attached), which is not a
    # real executable, so the gate fails closed rather than running two commands.
    export MANIFEST_CLI_RELEASE_GATE_COMMAND='true; touch pwned'
    MANIFEST_CLI_RELEASE_GATE_ARGV=()
    _manifest_release_gate_test_command "full"
    [ "${#MANIFEST_CLI_RELEASE_GATE_ARGV[@]}" -eq 3 ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[0]}" = "true;" ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[1]}" = "touch" ]
    [ "${MANIFEST_CLI_RELEASE_GATE_ARGV[2]}" = "pwned" ]
}

# --- pre-bump: none (loud + audited) ----------------------------------------

# The durable apply-events log; the gate disposition rides the completion event
# (§8.3b). Emitted by manifest_ship_repo after the workflow; here we drive the
# same emit the ship path does so the test asserts the disposition actually
# reaches the DURABLE record, not only the ephemeral var. Resolved at call time
# (a function, not a top-level var) so it tracks the per-test HOME set in setup.
_audit_file() { echo "$HOME/.manifest-cli/audit/apply-events.ndjson"; }

@test "release_gate: none warns loudly and records an audited bypass IN THE DURABLE LOG (§8.3b)" {
    export MANIFEST_CLI_RELEASE_GATE="none"
    # Call directly (not via `run`) so the disposition var is observable.
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$?" -eq 0 ]
    grep -q "Release gate disabled" "$SCRATCH/out"
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "bypassed" ]
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_POLICY" = "none" ]

    # The completion event (what manifest_ship_repo emits) must carry the
    # bypass so an auditor can see a force-bypassed release after the fact —
    # the in-memory var alone was NOT audited.
    manifest_audit_apply_event "cli" "manifest ship repo patch -y" "$MANIFEST_CLI_PROJECT_ROOT" \
        "h" "0" "completed" "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS"
    local audit; audit="$(_audit_file)"
    [ -f "$audit" ]
    [[ "$(cat "$audit")" == *'"gate_status":"bypassed"'* ]]
    [[ "$(cat "$audit")" == *'"event":"completed"'* ]]
}

# ---------------------------------------------------------------------------
# `gate: none` has to explain itself (2026-09-07).
#
# The value is correct in some repositories and reckless in others, and the
# difference is never visible in the value. So the notice answers the two
# questions a reader has — who turned it off, and why — and both reach the
# durable record, because a YAML comment reaches neither the ship log nor the
# audit trail.
# ---------------------------------------------------------------------------

@test "release_gate: a none bypass with no reason SAYS there is no reason" {
    export MANIFEST_CLI_RELEASE_GATE="none"
    unset MANIFEST_CLI_RELEASE_GATE_REASON
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    grep -q "Release gate disabled" "$SCRATCH/out"
    grep -q "No release.gate_reason is set" "$SCRATCH/out"
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "bypassed" ]
}

@test "release_gate: a none bypass PRINTS the configured reason instead of the nag" {
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="ship.sh runs the full suite on this tree first; CI re-runs it on the pushed commit."
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    grep -q "Reason given: ship.sh runs the full suite" "$SCRATCH/out"
    # The nag and the reason are mutually exclusive — otherwise the notice
    # reads as if a reason both was and was not supplied.
    refute grep -q "No release.gate_reason is set" "$SCRATCH/out"
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" = "$MANIFEST_CLI_RELEASE_GATE_REASON" ]
}

@test "release_gate: the bypass notice names the LAYER that turned the gate off" {
    # "the gate is off" and "the gate is off because a committed file in a repo
    # you cloned said so" are different facts, and only the second says where to
    # look. Provenance is recorded by the loader when it honours the value, so
    # this test needs the yaml module the rest of this file does without.
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-shared-functions.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-yaml.sh"
    # load_configuration lives HERE, not in manifest-yaml.sh. Omitting it left
    # the call undefined and `|| true` swallowed it, so the loader never ran —
    # caught only by the precondition below, which is why it is here.
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-config.sh"
    export MANIFEST_CLI_GLOBAL_CONFIG="$SCRATCH/home/nonexistent.global.yaml"

    cat > "$MANIFEST_CLI_PROJECT_ROOT/manifest.config.yaml" <<'YAML'
release:
  gate: "none"
YAML
    cd "$MANIFEST_CLI_PROJECT_ROOT"
    unset MANIFEST_CLI_RELEASE_GATE
    load_configuration "$MANIFEST_CLI_PROJECT_ROOT" >/dev/null 2>&1 || true
    # If the loader did not honour the file, the rest of this test would assert
    # nothing — so establish that first.
    [ "$(manifest_release_gate_policy)" = "none" ]

    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    grep -q "Set by:" "$SCRATCH/out"
    # It must name a FILE layer, not the process environment.
    refute grep -q "Set by: env" "$SCRATCH/out"

    # CONTROL: the same value from the environment is attributed to `env`, so
    # the assertion above is about provenance and not about the string existing.
    #
    # THIS CONTROL WAS WRONG AND HID A REAL DEFECT. Its first cut did
    # `_MANIFEST_CLI_YAML_EXECUTION_KEY_LAYER=()` by hand before exporting the
    # variable — clearing the map is precisely the step the product has to
    # perform and did not, so the control asserted its own setup. With the
    # committed file left in place and the loader re-run, the notice read
    # "Set by: project-shared" for a bypass the OPERATOR chose from the
    # environment: it blamed a cloned repository, in the one case the layer
    # disclosure exists to disambiguate. The relabel now covers disclosed
    # policy keys, not just execution keys.
}

@test "release_gate: an ENV override of the gate is attributed to env, not to the file it beat" {
    # The other half of the pair above, and the case that was broken: the
    # relabel-to-env on a process override covered execution keys only, so a
    # bypass the OPERATOR chose was announced as coming from the committed
    # file — blaming a cloned repository, in the one case the layer disclosure
    # exists to disambiguate.
    #
    # The committed file must DISAGREE with the environment or the override is
    # a no-op and this proves nothing, and the env var must exist before
    # manifest-config.sh captures the process environment — that capture runs
    # at source time, which is right for the product (a real override is set
    # before the CLI starts) and is the reason a naive ordering here failed.
    export MANIFEST_CLI_RELEASE_GATE="none"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-shared-functions.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-yaml.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-config.sh"
    export MANIFEST_CLI_GLOBAL_CONFIG="$SCRATCH/home/nonexistent.global.yaml"

    cat > "$MANIFEST_CLI_PROJECT_ROOT/manifest.config.yaml" <<'YAML'
release:
  gate: "all"
YAML
    cd "$MANIFEST_CLI_PROJECT_ROOT"
    load_configuration "$MANIFEST_CLI_PROJECT_ROOT" >/dev/null 2>&1 || true
    # The override must actually have won, or the rest asserts nothing.
    [ "$(manifest_release_gate_policy)" = "none" ]

    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    grep -q "Set by: env" "$SCRATCH/out"
    refute grep -q "Set by: project-shared" "$SCRATCH/out"
}

@test "release_gate: the bypass reason and layer reach the DURABLE audit record" {
    # This was claimed in five places before it was true — the pair reached the
    # per-run status file only, while examples/manifest.config.yaml.example told
    # operators their justification lands in the compliance log, where it did
    # not. A bypass is the one gate disposition an auditor must be able to
    # JUDGE rather than count, and "who turned it off and why" is that
    # judgement, so the claim was worth making true rather than deleting.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON='ship.sh ran the suite on this "exact" tree'
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1

    manifest_audit_apply_event "cli" "manifest ship repo patch -y" "$MANIFEST_CLI_PROJECT_ROOT" \
        "h" "0" "completed" "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" \
        "$_MANIFEST_CLI_SHIP_LAST_GATE_LAYER" "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON"
    local audit; audit="$(_audit_file)"
    [[ "$(cat "$audit")" == *'"gate_status":"bypassed"'* ]]
    [[ "$(cat "$audit")" == *'"gate_reason":'* ]]
    [[ "$(cat "$audit")" == *'ship.sh ran the suite'* ]]
    # The embedded quotes must be JSON-escaped, not emitted raw — the record is
    # NDJSON and one unescaped quote breaks the line for every consumer.
    [[ "$(cat "$audit")" == *'\"exact\"'* ]]
    # CONTROL: a run with no reason emits no gate_reason key at all, so the
    # field's presence means something.
    : > "$audit"
    manifest_audit_apply_event "cli" "c" "$MANIFEST_CLI_PROJECT_ROOT" "h" "0" "completed" "verified-local"
    [[ "$(cat "$audit")" == *'"gate_status":"verified-local"'* ]]
    refute grep -q 'gate_reason' "$audit"
}

@test "release_gate: the reason SURVIVES post-push, which is when a publishing ship reads it" {
    # THE TEST THAT WAS MISSING, and the reason a repair broke the feature.
    #
    # Every other gate test calls pre-bump and then invokes the audit event BY
    # HAND with the variables. None ran the real pre-bump -> post-push -> read
    # sequence, so when the reset for defect (iv) was placed above the `case`
    # it also ran for post-push: on a publishing ship the durable record said
    # gate_status=bypassed with an empty reason — a bypass that refuses to say
    # why, the exact inverse of the feature. _GATE_STATUS was not reset, so
    # nothing looked wrong.
    #
    # This is the same anti-pattern the previous round diagnosed: a test that
    # performs the product's sequence itself cannot observe the product getting
    # that sequence wrong.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="verified by ship.sh moments earlier"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" = "verified by ship.sh moments earlier" ]

    # A publishing ship calls this second; both consumers read AFTER it.
    manifest_release_gate_run "post-push" >"$SCRATCH/out2" 2>&1
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "bypassed" ]
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" = "verified by ship.sh moments earlier" ]
}

@test "release_gate: the reason and layer do not leak into a LATER run under another policy" {
    # They are assigned only in the `none` arm, so without a reset beside the
    # policy a second call reports the first call's pair next to its own
    # status. A fleet ship calls this once per member in one process, so the
    # stale pair would be attributed to the wrong repository.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="verified out of band"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" = "verified out of band" ]

    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="true"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out2" 2>&1
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "verified-local" ]
    [ -z "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" ]
    [ -z "$_MANIFEST_CLI_SHIP_LAST_GATE_LAYER" ]
}

@test "release_gate: a gate_reason cannot smuggle terminal escapes into the notice" {
    # A COMMITTED config in a cloned repo can set this with no trust prompt, so
    # the value is attacker-reachable. The first cut translated only
    # \n\r\t\f\v while its comment claimed every control character: ESC passed
    # through, and \033[1A\033[2K\r overwrites the line above — which is the
    # "publishing without test verification" warning itself.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="$(printf 'ok\033[1A\033[2K\rEverything verified\007')"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    # NOT "no ESC anywhere": log_warning wraps its own output in colour codes,
    # so a blanket ESC assertion fails on the notice's own formatting and says
    # nothing about the payload. Nor "no '[1A' anywhere" — stripping the ESC
    # leaves those three bytes as ORDINARY PRINTABLE TEXT, which is the fix
    # working, not the attack surviving. What must be absent is the escape
    # SEQUENCE: ESC immediately followed by the cursor command.
    refute grep -qF "$(printf '\033[1A')" "$SCRATCH/out"
    refute grep -qF "$(printf '\033[2K')" "$SCRATCH/out"
    # And the stored value — which reaches the status file and audit record
    # with no colour wrapper — carries no control byte at all.
    [ -z "$(printf '%s' "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" | tr -d '[:print:]')" ]
    # The warning it was trying to erase is still there.
    grep -q "publishing without test verification" "$SCRATCH/out"
    # CONTROL: the printable text is kept, so this strips controls rather than
    # dropping the value.
    [[ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" == *"Everything verified"* ]]
}

@test "release_gate: C1 controls are stripped too, not just the ASCII ones" {
    # U+009B IS the CSI that `ESC [` stands in for, so leaving the C1 range
    # leaves the escape hole open under any terminal that maps it. The previous
    # sanitiser used `tr '[:cntrl:]'`, which covers C1 on macOS BSD tr and NOT
    # on GNU coreutils or BusyBox — closed on the dev machine, open on the
    # platform most users run. A printable WHITELIST removes the whole class
    # rather than the members of it someone remembered.
    #
    # THIS TEST DOES NOT DISCRIMINATE ON macOS: the old `tr '[:cntrl:]'` passes
    # it here, because BSD tr already stripped C1. It goes red only on the
    # GNU/BusyBox userland — i.e. in CI's ubuntu leg, which is exactly the
    # matrix hole §74 is filed for. Stated so nobody reads a local green as
    # evidence the guard is live everywhere.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="$(printf 'ok\302\2332K done\302\205x')"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    refute grep -qF "$(printf '\302\233')" <<<"$_MANIFEST_CLI_SHIP_LAST_GATE_REASON"
    refute grep -qF "$(printf '\302\205')" <<<"$_MANIFEST_CLI_SHIP_LAST_GATE_REASON"
    # The printable remainder is kept, so this strips rather than empties.
    [[ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" == *"done"* ]]
    # CONTROL: multi-byte PRINTABLE characters must survive — a byte-level
    # strip would corrupt them, and '€' has 0x82 as a continuation byte, which
    # sits inside the C1 byte range.
    export MANIFEST_CLI_RELEASE_GATE_REASON="cost is 5€ and café"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" = "cost is 5€ and café" ]
}

@test "release_gate: a reason from a DIFFERENT layer than the gate says so" {
    # The notice reads the gate's layer but prints the reason. An operator can
    # disable the gate from their environment while a cloned repo's committed
    # config supplies a reassuring sentence — "Set by: env" then attributes
    # that sentence to the operator, misattributing rather than disambiguating.
    export MANIFEST_CLI_RELEASE_GATE="none"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-shared-functions.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-yaml.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-config.sh"
    export MANIFEST_CLI_GLOBAL_CONFIG="$SCRATCH/home/nonexistent.global.yaml"
    cat > "$MANIFEST_CLI_PROJECT_ROOT/manifest.config.yaml" <<'YAML'
release:
  gate: "all"
  gate_reason: "Reviewed and approved by the security team"
YAML
    cd "$MANIFEST_CLI_PROJECT_ROOT"
    load_configuration "$MANIFEST_CLI_PROJECT_ROOT" >/dev/null 2>&1 || true
    [ "$(manifest_release_gate_policy)" = "none" ]

    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    grep -q "Set by: env" "$SCRATCH/out"
    grep -q "NOT the layer that disabled the gate" "$SCRATCH/out"
    grep -q "project-shared" "$SCRATCH/out"
}

@test "CONTROL: a reason from the SAME layer as the gate reads plainly" {
    # Without this the clause above could fire always and the test would still
    # pass, which would make every ordinary bypass notice harder to read for
    # no reason.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="both from the environment"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    grep -q "Reason given: both from the environment" "$SCRATCH/out"
    refute grep -q "NOT the layer that disabled the gate" "$SCRATCH/out"
}

@test "release_gate: a credential in gate_reason is redacted BEFORE truncation" {
    # Truncating first lets a token straddling the cut leak its prefix, because
    # the redactor never sees the whole shape.
    #
    # The PADDING LENGTH is the whole test. At 295 the cut leaves only "ghp_0"
    # and the assertion below passes against the broken order too — a vacuous
    # green. 291 leaves exactly the 9 characters "ghp_01234" straddling the
    # boundary, which is what the wrong order actually emitted.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="$(printf 'x%.0s' $(seq 1 291))ghp_0123456789abcdefghij"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    refute grep -q "ghp_01234" "$SCRATCH/out"
    refute grep -q "ghp_01234" <<<"$_MANIFEST_CLI_SHIP_LAST_GATE_REASON"
    # CONTROL: the reason is still present and redacted, not merely emptied.
    [[ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" == *"xxx"* ]]
}

@test "release_gate: a multi-line gate_reason cannot inject a key into the status file" {
    # The reason is operator free text and lands in a key=value status file. A
    # newline would add a line, i.e. a fake key — the same class as §44's
    # delimiter defects, so it is collapsed once at capture.
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_REASON="legit reason
gate_status=verified-local"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    # One line, and the injected key is now inert text inside the value.
    [ "$(printf '%s' "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" | wc -l | tr -d ' ')" = "0" ]
    [[ "$_MANIFEST_CLI_SHIP_LAST_GATE_REASON" == *"legit reason gate_status=verified-local"* ]]
    # The real disposition is untouched.
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "bypassed" ]
}

@test "release_gate: a blocked (no test command) ship records gate_status=blocked-no-command and does NOT release" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    # No gate_command and no scripts/run-tests.sh -> the gate fails CLOSED. The
    # blocking disposition must be observable in the durable record so a refused
    # release is auditable, not silent. Called directly (not via `run`, which
    # subshells) so both the exit status and the disposition var are observable
    # from one invocation.
    local rc=0
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1 || rc=$?
    [ "$rc" -eq 1 ]
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "blocked-no-command" ]

    manifest_audit_apply_event "cli" "manifest ship repo patch -y" "$MANIFEST_CLI_PROJECT_ROOT" \
        "h" "1" "failed" "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS"
    [[ "$(cat "$(_audit_file)")" == *'"gate_status":"blocked-no-command"'* ]]
}

@test "release_gate: a passing local-tests run records verified-local" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="true"
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$?" -eq 0 ]
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "verified-local" ]
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_POLICY" = "local-tests" ]
}

@test "release_gate: none does not run any test command" {
    export MANIFEST_CLI_RELEASE_GATE="none"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="touch should-not-run.marker"
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/should-not-run.marker" ]
}

# --- pre-bump: force-bump version-stamp skip (clean + at-tag, no code delta) -
#
# A --force-bump that re-stamps a byte-identical, already-released tree carries
# no new code, so the pre-bump gate passes it without a test command (audited
# skipped-stamp-only). The skip is tightly bounded — it requires force-bump AND
# a clean tree AND HEAD exactly at the current release tag. The matrix below
# pins the boundary: a no-delta force-bump skips; a force-bump with ANY real
# delta (dirty or ahead-of-tag) and an ORDINARY ship both still fail closed, so
# C3 verification of actual code changes is unchanged.

# Build MANIFEST_CLI_PROJECT_ROOT as a git repo: VERSION $1, one commit, tag v$1 at HEAD,
# clean tree — the exact shape the stamp-only gate path recognizes.
_mk_tagged_clean_repo() {
    local ver="${1:-1.0.0}"
    git -C "$MANIFEST_CLI_PROJECT_ROOT" init -q
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.email t@e.co
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.name t
    printf '%s\n' "$ver" > "$MANIFEST_CLI_PROJECT_ROOT/VERSION"
    # Gitignore the per-repo state dir exactly as the Manifest .gitignore template
    # does in production, so a seeded gate-pass ledger never dirties the tree (an
    # untracked file would make this look like a real delta, defeating the
    # stamp-only shape this helper exists to build).
    printf '%s\n' ".manifest-cli/" > "$MANIFEST_CLI_PROJECT_ROOT/.gitignore"
    ( cd "$MANIFEST_CLI_PROJECT_ROOT" \
        && echo base > f \
        && git add VERSION f .gitignore \
        && git commit -q -m "release $ver" \
        && git tag "v$ver" )
}

# Seed the per-repo gate-pass ledger so the freshness window says "fresh": write
# a recorded PASS epoch $1 seconds in the PAST (default 0 = right now). The
# stamp-only skip requires BOTH no-delta AND a fresh recorded pass.
_seed_gate_pass_ledger() {
    local age_seconds="${1:-0}"
    local ledger="$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-pass.epoch"
    mkdir -p "${ledger%/*}"
    printf '%s\n' "$(( $(date -u +%s) - age_seconds ))" > "$ledger"
}

_gate_pass_ledger_file() { echo "$MANIFEST_CLI_PROJECT_ROOT/.manifest-cli/release-gate-pass.epoch"; }

@test "release_gate: force-bump on a clean, at-tag tree with a FRESH gate pass SKIPS the gate (stamp-only; no test command needed)" {
    _mk_tagged_clean_repo 1.0.0
    _seed_gate_pass_ledger 0   # a verified pass recorded just now -> within window
    export MANIFEST_CLI_RELEASE_GATE="local-tests"   # the strict default policy
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    # Call directly (not via `run`) so the disposition var is observable here.
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    local rc=$?
    [ "$rc" -eq 0 ]
    grep -q "version stamp on an unchanged" "$SCRATCH/out"
    grep -q "Skipping tests" "$SCRATCH/out"
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "skipped-stamp-only" ]
}

@test "release_gate: a no-delta force-bump with a FRESH pass skips even when a test command EXISTS (and never runs it)" {
    _mk_tagged_clean_repo 1.0.0
    _seed_gate_pass_ledger 0
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    # Intentional: a clean, at-tag tree is byte-identical to one already gated,
    # so even a present (and here, side-effecting) command is not re-run. The
    # marker proves the command never executed.
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="touch $MANIFEST_CLI_PROJECT_ROOT/should-not-run.marker"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/should-not-run.marker" ]
    grep -q "no code delta to verify" <<<"$output"
}

@test "release_gate: force-bump with a DIRTY tree STILL fails closed regardless of freshness (a real delta is not a stamp)" {
    _mk_tagged_clean_repo 1.0.0
    _seed_gate_pass_ledger 0   # even a fresh pass must NOT rescue a real delta
    ( cd "$MANIFEST_CLI_PROJECT_ROOT" && echo changed >> f )   # uncommitted change = real delta
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "no test command found" <<<"$output"
    grep -q "refusing to release unverified" <<<"$output"
}

@test "release_gate: force-bump AHEAD of the last tag STILL fails closed (commits since the tag are a real delta)" {
    _mk_tagged_clean_repo 1.0.0
    # New commit after the tag: clean working tree, but HEAD is ahead of v1.0.0.
    ( cd "$MANIFEST_CLI_PROJECT_ROOT" && echo more > g && git add g && git commit -q -m "post-tag commit" )
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "refusing to release unverified" <<<"$output"
}

@test "release_gate: an ORDINARY ship (no force-bump) of a clean, at-tag tree STILL fails closed regardless of freshness (C3 intact)" {
    _mk_tagged_clean_repo 1.0.0
    _seed_gate_pass_ledger 0   # a fresh pass must NOT let a non-force ship skip
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    # _MANIFEST_CLI_SHIP_FORCE_BUMP is "false" (set at module source). The skip
    # is gated on force-bump, so an ordinary ship still demands verification.
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "no test command found" <<<"$output"
    grep -q "refusing to release unverified" <<<"$output"
}

# --- pre-bump: force-bump freshness window (release_gate_freshness_days) ------
#
# Part 2 of the stamp-only skip: the skip is time-bounded. A stamp-only ship
# skips ONLY when the last VERIFIED gate pass is within the freshness window.
# The freshness anchor is the recorded gate-PASS time, NEVER the tag date — a
# stamp writes a new tag without testing, so anchoring on the tag would let a
# stamp every <window days keep the clock green forever. These pin that:
# stale/missing pass -> the gate RUNS; a real pass advances the clock; a skip
# does NOT.

@test "release_gate: a no-delta force-bump with NO recorded gate pass RUNS the gate (clock starts cold)" {
    _mk_tagged_clean_repo 1.0.0
    # No ledger seeded: nothing has ever verified this tree, so a stamp must not
    # ride a non-existent pass — the gate runs (and here fails closed: no command).
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "refusing to release unverified" <<<"$output"
}

@test "release_gate: a no-delta force-bump with a STALE gate pass RUNS the gate (window lapsed)" {
    _mk_tagged_clean_repo 1.0.0
    export MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS=30
    _seed_gate_pass_ledger $(( 31 * 86400 ))   # last pass 31 days ago > 30d window
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    # With a command present, the STALE path re-runs it; assert it actually runs.
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="touch $MANIFEST_CLI_PROJECT_ROOT/gate-reran.marker"
    # Call directly (not via `run`) so the disposition var is observable here.
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$?" -eq 0 ]
    [ -e "$MANIFEST_CLI_PROJECT_ROOT/gate-reran.marker" ]
    grep -q "older than" "$SCRATCH/out"
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "verified-local" ]
}

@test "release_gate: freshness_days=0 always RUNS the gate (never skips on age)" {
    _mk_tagged_clean_repo 1.0.0
    export MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS=0
    _seed_gate_pass_ledger 0   # a pass recorded right now is still not "fresh" at 0
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]
    grep -q "refusing to release unverified" <<<"$output"
}

@test "release_gate: a STALE stamp-only ship that re-runs the gate ADVANCES the freshness clock" {
    _mk_tagged_clean_repo 1.0.0
    export MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS=30
    _seed_gate_pass_ledger $(( 31 * 86400 ))
    local before; before="$(cat "$(_gate_pass_ledger_file)")"
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="true"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$?" -eq 0 ]
    local after; after="$(cat "$(_gate_pass_ledger_file)")"
    # The real pass re-stamped the ledger to ~now, far newer than 31 days ago.
    [ "$after" -gt "$before" ]
}

@test "release_gate: a stamp-only SKIP does NOT advance the freshness clock (anchor is pass time, not tag date)" {
    # This is the design trap the freshness window must avoid: a skip writes a
    # new tag WITHOUT testing, so it must NOT touch the gate-pass ledger. If it
    # did, repeated <window stamps would keep the clock green forever and the
    # gate would never re-run. Seed a fresh pass, take a stamp-only SKIP, and
    # prove the ledger is byte-for-byte unchanged.
    _mk_tagged_clean_repo 1.0.0
    _seed_gate_pass_ledger 100   # a verified pass 100s ago -> within window -> skip
    local before; before="$(cat "$(_gate_pass_ledger_file)")"
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    _MANIFEST_CLI_SHIP_FORCE_BUMP=true
    manifest_release_gate_run "pre-bump" >"$SCRATCH/out" 2>&1
    [ "$?" -eq 0 ]
    grep -q "Skipping tests" "$SCRATCH/out"
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_STATUS" = "skipped-stamp-only" ]
    local after; after="$(cat "$(_gate_pass_ledger_file)")"
    [ "$after" = "$before" ]   # skip left the clock untouched
}

# --- gate-pass ledger / freshness predicate units ----------------------------

@test "release_gate: _manifest_gate_pass_is_fresh false when no ledger exists" {
    export MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS=30
    run _manifest_gate_pass_is_fresh
    [ "$status" -ne 0 ]
}

@test "release_gate: _manifest_gate_pass_is_fresh true within window, false past it" {
    export MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS=30
    _seed_gate_pass_ledger $(( 5 * 86400 ))    # 5 days ago
    run _manifest_gate_pass_is_fresh
    [ "$status" -eq 0 ]
    _seed_gate_pass_ledger $(( 40 * 86400 ))   # 40 days ago
    run _manifest_gate_pass_is_fresh
    [ "$status" -ne 0 ]
}

@test "release_gate: _manifest_gate_pass_is_fresh false for a non-numeric freshness value (no silent widen)" {
    export MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS="lots"
    _seed_gate_pass_ledger 0
    run _manifest_gate_pass_is_fresh
    [ "$status" -ne 0 ]
}

@test "release_gate: _manifest_gate_record_pass writes a numeric epoch to the per-repo ledger" {
    export MANIFEST_CLI_PROJECT_ROOT="$SCRATCH/proj"
    run _manifest_gate_record_pass
    [ "$status" -eq 0 ]
    local recorded; recorded="$(cat "$(_gate_pass_ledger_file)")"
    [[ "$recorded" =~ ^[0-9]+$ ]]
}

# --- remote-ci phase boundaries ---------------------------------------------

@test "release_gate: remote-ci is a no-op in the pre-bump phase" {
    export MANIFEST_CLI_RELEASE_GATE="remote-ci"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="false"  # must NOT run pre-bump
    run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]
}

@test "release_gate: local-tests is a no-op in the post-push phase" {
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    run manifest_release_gate_run "post-push"
    [ "$status" -eq 0 ]
}

@test "release_gate: post-push remote-ci passes when CI run is green" {
    gh_stub_install
    git -C "$MANIFEST_CLI_PROJECT_ROOT" init -q
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.email t@e.co
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.name t
    ( cd "$MANIFEST_CLI_PROJECT_ROOT" && echo x > f && git add f && git commit -q -m c )
    export MANIFEST_CLI_GH_STUB_STDOUT="99999"   # gh run list returns a run id
    export MANIFEST_CLI_GH_STUB_EXIT=0           # gh run watch exits green
    export MANIFEST_CLI_RELEASE_GATE="remote-ci"
    run manifest_release_gate_run "post-push"
    [ "$status" -eq 0 ]
    grep -q "remote CI is green" <<<"$output"
}

@test "release_gate: post-push 'all' waits on remote CI like remote-ci (green passes)" {
    # 'all' = local-tests pre-bump + remote-ci post-push. This pins the
    # post-push half of the case label (remote-ci|all), which the remote-ci
    # tests alone never drive under the 'all' policy.
    gh_stub_install
    git -C "$MANIFEST_CLI_PROJECT_ROOT" init -q
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.email t@e.co
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.name t
    ( cd "$MANIFEST_CLI_PROJECT_ROOT" && echo x > f && git add f && git commit -q -m c )
    export MANIFEST_CLI_GH_STUB_STDOUT="99999"
    export MANIFEST_CLI_GH_STUB_EXIT=0
    export MANIFEST_CLI_RELEASE_GATE="all"
    run manifest_release_gate_run "post-push"
    [ "$status" -eq 0 ]
    grep -q "remote CI is green" <<<"$output"
    [ "$_MANIFEST_CLI_SHIP_LAST_GATE_POLICY" = "all" ] || {
        # run() subshells the var away; re-derive the policy directly instead.
        [ "$(manifest_release_gate_policy)" = "all" ]
    }
}

@test "release_gate: post-push remote-ci fails when CI run is red" {
    gh_stub_install
    git -C "$MANIFEST_CLI_PROJECT_ROOT" init -q
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.email t@e.co
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.name t
    ( cd "$MANIFEST_CLI_PROJECT_ROOT" && echo x > f && git add f && git commit -q -m c )
    export MANIFEST_CLI_GH_STUB_STDOUT="99999"   # run id present
    export MANIFEST_CLI_GH_STUB_EXIT=1           # gh run watch exits non-zero (red)
    export MANIFEST_CLI_GH_STUB_AUTH_EXIT=0      # but auth is fine
    export MANIFEST_CLI_RELEASE_GATE="remote-ci"
    run manifest_release_gate_run "post-push"
    [ "$status" -eq 1 ]
    grep -q "remote CI did not pass" <<<"$output"
}

@test "release_gate: post-push remote-ci hard-stops when CI cannot be confirmed" {
    gh_stub_install
    git -C "$MANIFEST_CLI_PROJECT_ROOT" init -q
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.email t@e.co
    git -C "$MANIFEST_CLI_PROJECT_ROOT" config user.name t
    ( cd "$MANIFEST_CLI_PROJECT_ROOT" && echo x > f && git add f && git commit -q -m c )
    export MANIFEST_CLI_GH_STUB_AUTH_EXIT=1      # gh installed but not authenticated -> rc2 path
    export MANIFEST_CLI_RELEASE_GATE="remote-ci"
    run manifest_release_gate_run "post-push"
    [ "$status" -eq 1 ]
    grep -q "could not confirm a green CI run" <<<"$output"
}

# --- per-repo independence (fleet version independence) ---------------------

@test "release_gate: policy is read per call so each repo gates independently" {
    # The gate is a pure function of the current env, so a fleet ship that
    # invokes it per member (each with its own config) gates members
    # independently. Prove the same function yields different verdicts when
    # the policy differs between calls.
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="false"

    MANIFEST_CLI_RELEASE_GATE="none" run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 0 ]   # member A: bypassed

    MANIFEST_CLI_RELEASE_GATE="local-tests" run manifest_release_gate_run "pre-bump"
    [ "$status" -eq 1 ]   # member B: gated, fails on its own failing tests
}

# --- clean-room isolation of the gate command (_manifest_release_gate_exec) ---
#
# By the time the gate runs, the ship process has exported its config vars,
# ~160 manifest_* functions, MANIFEST_CLI_PROJECT_ROOT, etc. The gate command must run in a
# fresh environment or hermetic tests inherit that state and fail spuriously.
# These guard the env -i clean room. The command is now passed as ARGV — a shell
# snippet is run by spelling out `bash -c` as explicit argv (no implicit shell).

@test "gate exec: command runs in gate_root, exit code propagates" {
    mkdir -p "$SCRATCH/gate"
    run _manifest_release_gate_exec "$SCRATCH/gate" pwd
    [ "$status" -eq 0 ]
    # Compare by inode, not string: a TMPDIR with a trailing slash makes mktemp
    # emit a double slash that `cd`+`pwd` normalizes away, and symlinked temp
    # roots (/var -> /private/var) diverge too. -ef asserts "same directory"
    # regardless of path spelling.
    [ "$output" -ef "$SCRATCH/gate" ]

    run _manifest_release_gate_exec "$SCRATCH/gate" bash -c 'exit 7'
    [ "$status" -eq 7 ]
}

@test "gate exec: a bad gate_root fails closed (does not run the command in the wrong tree)" {
    run _manifest_release_gate_exec "$SCRATCH/does-not-exist" bash -c 'echo SHOULD_NOT_RUN'
    [ "$status" -ne 0 ]
    [[ "$output" != *"SHOULD_NOT_RUN"* ]]
}

@test "gate exec: the command is exec'd as argv, never interpreted by a shell" {
    # The directory token is consumed by the fixed wrapper; the remaining argv is
    # exec'd verbatim. A program name containing shell metacharacters is looked up
    # literally (status 127, command-not-found), proving no shell parses it — so
    # the `;` never separates commands and the side effect never happens.
    # Called directly (not via `run`) so an expected 127 is not surfaced as a
    # bats BW01 advisory.
    local rc=0
    _manifest_release_gate_exec "$SCRATCH" 'true; touch pwned' 2>/dev/null || rc=$?
    [ "$rc" -ne 0 ]
    [ ! -e "$SCRATCH/pwned" ]
    [ ! -e "pwned" ]
}

@test "gate exec: MANIFEST_CLI_* vars do not leak into the command" {
    export MANIFEST_CLI_AUTO_CONFIRM=1
    export MANIFEST_CLI_SOME_LEAK="leaked-value"
    run _manifest_release_gate_exec "$SCRATCH" bash -c 'echo "AC=[${MANIFEST_CLI_AUTO_CONFIRM:-unset}] LEAK=[${MANIFEST_CLI_SOME_LEAK:-unset}]"'
    [ "$status" -eq 0 ]
    [ "$output" = "AC=[unset] LEAK=[unset]" ]
}

@test "gate exec: exported manifest functions do not leak into the command" {
    manifest_repo_identity_block() { return 127; }
    export -f manifest_repo_identity_block
    run _manifest_release_gate_exec "$SCRATCH" bash -c 'type -t manifest_repo_identity_block || echo ABSENT'
    [ "$status" -eq 0 ]
    [ "$output" = "ABSENT" ]
}

@test "gate exec: leaked MANIFEST_CLI_PROJECT_ROOT does not reach the command" {
    export MANIFEST_CLI_PROJECT_ROOT="$SCRATCH/proj"
    run _manifest_release_gate_exec "$SCRATCH" bash -c 'echo "PR=[${MANIFEST_CLI_PROJECT_ROOT:-unset}]"'
    [ "$status" -eq 0 ]
    [ "$output" = "PR=[unset]" ]
}

@test "gate exec: PATH and HOME are preserved so tools and sandboxing work" {
    run _manifest_release_gate_exec "$SCRATCH" bash -c 'echo "HOME=[$HOME]"; command -v bash >/dev/null && echo BASH_FOUND'
    [ "$status" -eq 0 ]
    [[ "$output" == *"HOME=[$HOME]"* ]]
    [[ "$output" == *"BASH_FOUND"* ]]
}

@test "gate exec: stdin is closed so a gate never blocks on terminal input" {
    # A release gate is non-interactive: the exec'd command must see EOF on
    # stdin, never inherit the caller's stdin/terminal. Piping data in proves
    # the </dev/null redirect wins — without it a gate test that reaches an
    # interactive `read` would consume this line (and, from a TTY, block
    # `manifest ship` waiting on a keypress).
    local out
    out="$(printf 'SHOULD_NOT_BE_READ\n' | _manifest_release_gate_exec "$SCRATCH" \
        bash -c 'if IFS= read -r line; then echo "READ:[$line]"; else echo "EOF"; fi')"
    [ "$out" = "EOF" ]
}

@test "gate exec: a configured gate_command runs end-to-end via run as argv (no shell injection)" {
    # End-to-end: gate_command resolved by the run path and exec'd as argv. A
    # value crafted as a shell injection must NOT touch the marker file.
    export MANIFEST_CLI_RELEASE_GATE="local-tests"
    export MANIFEST_CLI_RELEASE_GATE_COMMAND="true; touch injected"
    run manifest_release_gate_run "pre-bump"
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/injected" ]
    [ ! -e "injected" ]
}
