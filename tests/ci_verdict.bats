#!/usr/bin/env bats
# CI verdict binds the ship (tracker §9.27(a)).
#
# The local release gate proves the suite on the shipping host's OS only; the
# two-OS `tests` workflow on origin bound nothing, and the ubuntu leg was red
# across two releases unnoticed. Contract under test:
#
#   - pre-flight: latest COMPLETED `tests` run on origin/<default branch> —
#     failure REFUSES (naming run id + URL), success on the commit that is the
#     branch head on the remote proceeds (naming the run), and EVERY degradation
#     (no gh, unauthenticated, gh error, no completed run, neutral conclusion, a
#     green run for any other commit, a head that cannot be read) is an announced
#     "unverified" skip that proceeds.
#     Announced skip is not a pass (§6: absence is not a verdict).
#   - override: release.require_ci_green=false keeps the query and the printed
#     finding but never refuses.
#   - completion report: after a push, a bounded poll names the run the push
#     triggered, or prints the exact command to find it. Never fails the ship.
#   - wiring: a publishing `ship repo -y` refuses at the ci_verdict step before
#     any mutation; `ship fleet` PREVIEW announces the gate and makes ZERO gh
#     calls.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    export SCRATCH
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/work"
    export HOME

    export MANIFEST_CLI_CORE_MODULES_DIR="$TEST_REPO_ROOT/modules"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-requirements.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-shared-utils.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/git/manifest-git.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/workflow/manifest-orchestrator.sh"
}

teardown() {
    unset MANIFEST_CLI_GH_STUB_LOG MANIFEST_CLI_GH_STUB_EXIT MANIFEST_CLI_GH_STUB_AUTH_EXIT \
        MANIFEST_CLI_GH_STUB_STDOUT MANIFEST_CLI_GH_STUB_STDERR \
        MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT MANIFEST_CLI_GH_STUB_RUN_LIST_EXIT \
        MANIFEST_CLI_GH_STUB_RUN_LIST_JSON
    unset MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN MANIFEST_CLI_GIT_DEFAULT_BRANCH
    unset MANIFEST_CLI_SHIP_CI_REPORT_ATTEMPTS MANIFEST_CLI_SHIP_CI_REPORT_DELAY_SECONDS
    unset MANIFEST_CLI_AUTO_CONFIRM
    unset MANIFEST_CLI_TIME_SERVER1 MANIFEST_CLI_TIME_TIMEOUT MANIFEST_CLI_TIME_RETRIES
    cd /tmp
    rm -rf "$SCRATCH"
}

# Keep the trusted-time step offline and fast for full-CLI runs: one
# unreachable server, 1s timeout, no retries (pattern: fleet_docs_apply.bats).
neutralize_trusted_time() {
    export MANIFEST_CLI_TIME_SERVER1="https://127.0.0.1:9/"
    export MANIFEST_CLI_TIME_TIMEOUT=1
    export MANIFEST_CLI_TIME_RETRIES=1
}

run_manifest() {
    cd "$SCRATCH/work"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" "$@"
}

RED_ROW=$'424242\tfailure\thttps://github.com/acme/svc/actions/runs/424242'

# The row the pre-flight asks for when run 171717 was green on commit $1.
green_row_for() {
    printf '171717\tsuccess\thttps://github.com/acme/svc/actions/runs/171717\t%s' "$1"
}

_ci_commit() {
    git -C "$1" -c user.email=test@example.com -c user.name=test commit -q --allow-empty -m "$2"
}

# A checkout with its own bare origin in which three commits that are easy to
# confuse all differ, so a verdict compared with the wrong one fails a test:
#   TRACKED_SHA      the local origin/<branch> ref, as stale as the last fetch
#   REMOTE_HEAD_SHA  the branch head on the remote, two commits later, pushed by
#                    a second clone; this checkout does not have the commit
#   LOCAL_HEAD_SHA   the local HEAD, an unpushed commit on top of TRACKED_SHA
# Leaves the test inside the checkout.
mk_ci_checkout() {
    local branch="${1:-main}"
    CI_ORIGIN="$SCRATCH/origin.git"
    git init -q --bare "$CI_ORIGIN"
    git -C "$CI_ORIGIN" symbolic-ref HEAD "refs/heads/$branch"
    git init -q "$SCRATCH/work/ci"
    git -C "$SCRATCH/work/ci" symbolic-ref HEAD "refs/heads/$branch"
    git -C "$SCRATCH/work/ci" remote add origin "$CI_ORIGIN"
    _ci_commit "$SCRATCH/work/ci" "first"
    git -C "$SCRATCH/work/ci" push -q origin "$branch"
    git clone -q "$CI_ORIGIN" "$SCRATCH/work/other"
    _ci_commit "$SCRATCH/work/other" "second"
    _ci_commit "$SCRATCH/work/other" "third"
    git -C "$SCRATCH/work/other" push -q origin "$branch"
    _ci_commit "$SCRATCH/work/ci" "unpushed"
    cd "$SCRATCH/work/ci"
    TRACKED_SHA="$(git rev-parse "refs/remotes/origin/$branch")"
    REMOTE_HEAD_SHA="$(git -C "$CI_ORIGIN" rev-parse "refs/heads/$branch")"
    LOCAL_HEAD_SHA="$(git rev-parse HEAD)"
    [ "$TRACKED_SHA" != "$REMOTE_HEAD_SHA" ]
    [ "$TRACKED_SHA" != "$LOCAL_HEAD_SHA" ]
    [ "$REMOTE_HEAD_SHA" != "$LOCAL_HEAD_SHA" ]
    refute git cat-file -e "$REMOTE_HEAD_SHA"
}

# --- pre-flight verdicts -------------------------------------------------------

@test "ci verdict: a red completed run REFUSES, naming the run id and URL" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$RED_ROW"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"CI is red on origin/main: run 424242 concluded failure — fix or override."* ]]
    [[ "$output" == *"https://github.com/acme/svc/actions/runs/424242"* ]]
    [[ "$output" == *"release.require_ci_green=false"* ]]
}

@test "ci verdict: a green run on the remote's branch head proceeds, naming the run" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "$REMOTE_HEAD_SHA")"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI green on origin/main (run 171717)."* ]]
    [[ "$output" != *"unverified"* ]]
}

@test "ci verdict: a green run on an older commit is unverified and says how far behind it is" {
    mk_ci_checkout
    # Bring the commits here without moving the local origin/main ref.
    git fetch -q "$CI_ORIGIN" main
    [ "$(git rev-parse refs/remotes/origin/main)" = "$TRACKED_SHA" ]
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "$TRACKED_SHA")"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — run 171717 was green on ${TRACKED_SHA:0:7}, 2 commits behind origin/main"* ]]
    [[ "$output" != *"CI green"* ]]
}

@test "ci verdict: a green run is unverified when the remote head was never fetched, which is also a head whose own run is still in flight" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "$TRACKED_SHA")"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — run 171717 was green on ${TRACKED_SHA:0:7}, which is not the head of origin/main"* ]]
    [[ "$output" != *"behind"* ]]
    [[ "$output" != *"CI green"* ]]
}

@test "ci verdict: a green run on a commit that is not an ancestor of the head claims no distance" {
    mk_ci_checkout
    git fetch -q "$CI_ORIGIN" main
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "$LOCAL_HEAD_SHA")"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"run 171717 was green on ${LOCAL_HEAD_SHA:0:7}, which is not the head of origin/main"* ]]
    [[ "$output" != *"behind"* ]]
}

@test "ci verdict: a green run is unverified when the head of the branch cannot be read" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "$REMOTE_HEAD_SHA")"
    git remote set-url origin "$SCRATCH/no-such-origin.git"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — run 171717 was green on ${REMOTE_HEAD_SHA:0:7}, and the head of origin/main could not be read"* ]]
    [[ "$output" != *"CI green"* ]]
}

@test "ci verdict: a green row that names no commit is unverified" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "")"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — run 171717 was green, but the commit it tested could not be read"* ]]
    [[ "$output" != *"CI green"* ]]
}

@test "ci verdict: a red run on an older commit still refuses, with a clean URL" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$RED_ROW"$'\t'"$TRACKED_SHA"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"CI is red on origin/main: run 424242 concluded failure — fix or override."* ]]
    grep -qx '   Run: https://github.com/acme/svc/actions/runs/424242' <<<"$output"
}

@test "ci verdict: the remote head is read under a time limit and with git prompts off" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "$REMOTE_HEAD_SHA")"
    export TIMEOUT_LOG="$SCRATCH/timeout.log"
    mkdir -p "$SCRATCH/timeout-bin"
    cat > "$SCRATCH/timeout-bin/timeout" <<'SHIM'
#!/usr/bin/env bash
printf 'prompt=%s limit=%s cmd=%s\n' "${GIT_TERMINAL_PROMPT:-unset}" "$1" "${*:2}" >> "$TIMEOUT_LOG"
exit 124
SHIM
    chmod +x "$SCRATCH/timeout-bin/timeout"
    cp "$SCRATCH/timeout-bin/timeout" "$SCRATCH/timeout-bin/gtimeout"

    PATH="$SCRATCH/timeout-bin:$PATH" run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    # A read that hits the limit is a head that could not be read.
    [[ "$output" == *"the head of origin/main could not be read"* ]]
    grep -qx 'prompt=0 limit=15 cmd=git ls-remote origin refs/heads/main' "$TIMEOUT_LOG"
}

@test "ci verdict: the query names the tests workflow, the configured default branch, completed only, and the run's commit" {
    mk_ci_checkout trunk
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$(green_row_for "$REMOTE_HEAD_SHA")"
    export MANIFEST_CLI_GIT_DEFAULT_BRANCH="trunk"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI green on origin/trunk (run 171717)."* ]]
    local calls
    calls="$(cat "$MANIFEST_CLI_GH_STUB_LOG")"
    grep -q -e $'--workflow\ttests' <<<"$calls"
    grep -q -e $'--branch\ttrunk' <<<"$calls"
    grep -q -e $'--status\tcompleted' <<<"$calls"
    # The stub prints its canned row whatever is asked for, so check the request.
    grep -q -E -e $'--json\t[^\t]*headSha' <<<"$calls"
}

# --- whose run it is ------------------------------------------------------------
# `gh run list --branch main` matches the NAME of a run's head branch, so it also
# returns pull-request runs from a fork whose own branch is called main. Such a
# run says nothing about origin's branch, in either direction (§111(d)).

# One run object: id, event, conclusion, sha.
ci_run() {
    printf '{"databaseId":%s,"event":"%s","conclusion":"%s","headSha":"%s","url":"https://example.invalid/runs/%s"}' \
        "$1" "$2" "$3" "$4" "$1"
}
FORK_SHA="ffffffffffffffffffffffffffffffffffffffff"

@test "ci verdict: a red pull-request run from a fork's main cannot refuse a ship over a green branch" {
    mk_ci_checkout
    gh_stub_install
    local event
    for event in pull_request pull_request_target; do
        export MANIFEST_CLI_GH_STUB_RUN_LIST_JSON="[$(ci_run 902 "$event" failure "$FORK_SHA"),$(ci_run 901 push success "$REMOTE_HEAD_SHA")]"
        run manifest_ship_ci_verdict_preflight
        [ "$status" -eq 0 ]
        [[ "$output" == *"CI green on origin/main (run 901)."* ]]
    done
}

@test "ci verdict: a green pull-request run from a fork's main cannot hide a red branch" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_JSON="[$(ci_run 902 pull_request success "$FORK_SHA"),$(ci_run 901 push failure "$REMOTE_HEAD_SHA")]"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"CI is red on origin/main: run 901 concluded failure"* ]]
}

@test "ci verdict: a page full of pull-request runs cannot push a red branch out of view" {
    mk_ci_checkout
    gh_stub_install
    local runs="" i
    for (( i = 1100; i > 1000; i-- )); do
        runs+="$(ci_run "$i" pull_request success "$FORK_SHA"),"
    done
    export MANIFEST_CLI_GH_STUB_RUN_LIST_JSON="[${runs}$(ci_run 901 push failure "$REMOTE_HEAD_SHA")]"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"CI is red on origin/main: run 901 concluded failure"* ]]
}

@test "ci verdict: a page full of pull-request runs cannot hide a red scheduled run behind a green push" {
    mk_ci_checkout
    gh_stub_install
    local runs="" i
    for (( i = 1100; i > 1000; i-- )); do
        runs+="$(ci_run "$i" pull_request success "$FORK_SHA"),"
    done
    export MANIFEST_CLI_GH_STUB_RUN_LIST_JSON="[${runs}$(ci_run 902 schedule failure "$REMOTE_HEAD_SHA"),$(ci_run 901 push success "$REMOTE_HEAD_SHA")]"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"CI is red on origin/main: run 902 concluded failure"* ]]
}

@test "ci verdict: a red scheduled run newer than a green push still refuses" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_JSON="[$(ci_run 902 schedule failure "$REMOTE_HEAD_SHA"),$(ci_run 901 push success "$REMOTE_HEAD_SHA")]"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"CI is red on origin/main: run 902 concluded failure"* ]]
}

# Looking at one run only would drop the pull request, fall back to push runs
# and call the branch green.
@test "ci verdict: a pull-request run does not hide a red scheduled run behind a green push" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_JSON="[$(ci_run 903 pull_request success "$FORK_SHA"),$(ci_run 902 schedule failure "$REMOTE_HEAD_SHA"),$(ci_run 901 push success "$REMOTE_HEAD_SHA")]"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"CI is red on origin/main: run 902 concluded failure"* ]]
}

@test "ci verdict: only pull-request runs is no completed run on the branch" {
    mk_ci_checkout
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_JSON="[$(ci_run 902 pull_request failure "$FORK_SHA")]"

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — no completed 'tests' workflow run on origin/main yet"* ]]
}

# --- announced degradations (absence is not a verdict, §6) -------------------

@test "ci verdict: no gh on PATH announces the skip as unverified and proceeds" {
    mkdir -p "$SCRATCH/no-gh"

    PATH="$SCRATCH/no-gh" run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — gh (GitHub CLI) is not installed"* ]]
    [[ "$output" != *"green"* ]]
}

@test "ci verdict: unauthenticated gh announces the skip and proceeds" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_AUTH_EXIT=1

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — gh is not authenticated"* ]]
}

@test "ci verdict: a gh listing error (no network / workflow never ran) announces the skip" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT=""
    export MANIFEST_CLI_GH_STUB_RUN_LIST_EXIT=1

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — could not list 'tests' workflow runs on origin/main"* ]]
}

@test "ci verdict: no completed run yet announces the skip, worded unverified not green" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT=""

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict: unverified — no completed 'tests' workflow run on origin/main yet"* ]]
    [[ "$output" != *"green"* ]]
}

@test "ci verdict: a neutral conclusion (cancelled) is unverified, neither refused nor green" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT=$'313131\tcancelled\thttps://github.com/acme/svc/actions/runs/313131'

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"concluded 'cancelled' (run 313131), neither green nor red"* ]]
    [[ "$output" != *"CI green"* ]]
}

# --- override: release.require_ci_green=false -----------------------------------

@test "ci verdict: require_ci_green=false reports the red finding but proceeds" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$RED_ROW"
    export MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN=false

    run manifest_ship_ci_verdict_preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI is red on origin/main: run 424242 concluded failure."* ]]
    [[ "$output" == *"release.require_ci_green=false — proceeding despite the red run"* ]]
}

@test "ci verdict: manifest_ship_require_ci_green defaults on, env var turns it off" {
    run manifest_ship_require_ci_green
    [ "$status" -eq 0 ]
    MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN=false run manifest_ship_require_ci_green
    [ "$status" -ne 0 ]
    # Garbage is not an off-switch: only an explicit falsy value disables it.
    MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN=garbage run manifest_ship_require_ci_green
    [ "$status" -eq 0 ]
}

# --- completion report -----------------------------------------------------------

@test "ci completion: names the run the push triggered, with the Linux-leg warning" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT=$'987654\t\thttps://github.com/acme/svc/actions/runs/987654'

    run manifest_ship_completion_ci_report "abcdef1234567890"
    [ "$status" -eq 0 ]
    [[ "$output" == *"CI run for abcdef1: 987654 — https://github.com/acme/svc/actions/runs/987654"* ]]
    [[ "$output" == *"a green local gate does not cover the Linux leg"* ]]
}

@test "ci completion: run not visible yet prints the exact gh command, after a bounded poll" {
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT=""
    export MANIFEST_CLI_SHIP_CI_REPORT_DELAY_SECONDS=0

    run manifest_ship_completion_ci_report "abcdef1234567890"
    [ "$status" -eq 0 ]
    [[ "$output" == *"not visible yet. Check: gh run list --commit abcdef1234567890 --limit 1"* ]]
    # Bounded: exactly the default 3 attempts, then stop — never an open poll.
    [ "$(grep -c $'\trun\tlist' "$MANIFEST_CLI_GH_STUB_LOG")" -eq 3 ]
}

@test "ci completion: gh unavailable degrades to the check-later hint, never fails" {
    mkdir -p "$SCRATCH/no-gh"

    PATH="$SCRATCH/no-gh" run manifest_ship_completion_ci_report "abcdef1234567890"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unverified (gh unavailable)"* ]]
    [[ "$output" == *"gh run list --commit abcdef1234567890 --limit 1"* ]]
}

# --- wiring: the pre-flight binds a publishing ship -------------------------------

# A publish-mode repo fixture: main branch, one commit, VERSION, an origin URL
# (never contacted — the refusal fires before any remote operation).
_mk_publish_repo() {
    local repo="$SCRATCH/work/repo"
    mkdir -p "$repo"
    git -C "$repo" init -q
    git -C "$repo" symbolic-ref HEAD refs/heads/main
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name test
    echo "1.2.3" > "$repo/VERSION"
    git -C "$repo" -c core.safecrlf=false add VERSION
    git -C "$repo" commit -qm "init 1.2.3"
    git -C "$repo" remote add origin "https://example.invalid/repo.git"
    echo "$repo"
}

@test "ship repo -y (publish): red CI refuses at the ci_verdict step BEFORE any mutation" {
    local repo before
    repo="$(_mk_publish_repo)"
    before="$(git -C "$repo" rev-parse HEAD)"

    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$RED_ROW"
    export MANIFEST_CLI_AUTO_CONFIRM=1
    export MANIFEST_CLI_GIT_DEFAULT_BRANCH=main
    neutralize_trusted_time

    cd "$repo"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" ship repo patch -y

    [ "$status" -ne 0 ]
    [[ "$output" == *"CI is red on origin/main: run 424242 concluded failure — fix or override."* ]]
    [[ "$output" == *"failed step:        ci_verdict"* ]]
    # Nothing mutated: VERSION untouched, no commit, no tag.
    [ "$(cat "$repo/VERSION")" = "1.2.3" ]
    [ "$(git -C "$repo" rev-parse HEAD)" = "$before" ]
    [ -z "$(git -C "$repo" tag)" ]
}

@test "ship repo --local -y: the CI verdict pre-flight never runs (nothing to bind)" {
    local repo
    repo="$(_mk_publish_repo)"

    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$RED_ROW"
    export MANIFEST_CLI_AUTO_CONFIRM=1
    export MANIFEST_CLI_GIT_DEFAULT_BRANCH=main
    neutralize_trusted_time

    cd "$repo"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" ship repo patch --local -y

    # A --local prep pushes nothing, so a red origin cannot refuse it, and the
    # pre-flight query is never even made.
    [[ "$output" != *"CI is red"* ]]
    local calls
    calls="$(cat "$MANIFEST_CLI_GH_STUB_LOG")"
    refute grep -q $'\trun\tlist' <<<"$calls"
}

# --- preview: announce only, zero gh calls ----------------------------------------

_write_fleet_fixture() {
    mkdir -p "$SCRATCH/work/svc"
    git -C "$SCRATCH/work" init -q
    git -C "$SCRATCH/work/svc" init -q
    echo "1.2.3" > "$SCRATCH/work/svc/VERSION"
    cat > "$SCRATCH/work/manifest.fleet.config.yaml" <<'YAML'
fleet:
  name: "test-fleet"
  versioning: "none"
services:
  svc:
    path: "./svc"
    branch: "main"
YAML
    printf 'true\tsvc\t./svc\tfalse\n' > "$SCRATCH/work/manifest.fleet.tsv"
}

@test "ship fleet preview announces the CI verdict gate and makes ZERO gh calls" {
    _write_fleet_fixture
    gh_stub_install
    export MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT="$RED_ROW"

    run_manifest ship fleet patch

    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict gate: latest completed 'tests' workflow run on each member's origin default branch (not queried in preview; apply will refuse a member if CI is red)"* ]]
    # Preview queried NOTHING: the stub log never gained a line.
    [ ! -s "$MANIFEST_CLI_GH_STUB_LOG" ]
}

@test "ship fleet preview announces the require_ci_green=false override instead" {
    _write_fleet_fixture
    gh_stub_install
    export MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN=false

    run_manifest ship fleet patch

    [ "$status" -eq 0 ]
    [[ "$output" == *"CI verdict gate: release.require_ci_green=false — apply reports each member's latest completed 'tests' run without refusing (not queried in preview)"* ]]
    [ ! -s "$MANIFEST_CLI_GH_STUB_LOG" ]
}
