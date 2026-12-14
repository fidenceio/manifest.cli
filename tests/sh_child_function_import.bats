#!/usr/bin/env bats
#
# A `sh` child of a Manifest process prints nothing about Manifest's functions.
#
# Bash hands every `export -f` function to its children as text. On macOS
# /bin/sh is bash 3.2, which reads that text again at startup and prints
# "error importing function definition" for a body it cannot parse. The lines
# land on standard error of a child that has nothing to do with Manifest: a
# project's own test runner, a `gh` wrapper script, a hook. A reader of that
# output is told a Manifest function is broken, and it was not called.
#
# The body 3.2 could not parse held a heredoc with `case` patterns inside a
# command substitution; it takes the first pattern's `)` as the end of `$(`.
#
# The first two tests need that old shell, so they run where /bin/sh is bash 3
# (the maintainer's gate and the macOS leg) and skip elsewhere: dash and a
# newer bash do not read the functions this way. The third, on the `|| true`
# the fix needs, runs everywhere.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    cd "$SCRATCH"
}

teardown() {
    cd /tmp || true
    rm -rf "$SCRATCH"
}

_needs_bash3_sh() {
    local sh_bash
    sh_bash="$(/bin/sh -c 'printf %s "${BASH_VERSION:-}"' 2>/dev/null || true)"
    [[ "$sh_bash" == 3.* ]] || skip "/bin/sh is not bash 3"
}

@test "control: this /bin/sh reports an exported function it cannot parse" {
    # Declared control: passes before and after the fix. Without it the test
    # below could pass on a host whose sh never reads exported functions.
    _needs_bash3_sh
    run "$BASH" -c '
        unreadable_by_bash3() {
            local text
            text=$(cat <<EOT
case "$1" in
    a) : ;;
esac
EOT
)
        }
        export -f unreadable_by_bash3
        /bin/sh -c ":" 2>&1 >/dev/null
    '
    grep -q "error importing function definition" <<<"$output"
    grep -q "unreadable_by_bash3" <<<"$output"
}

@test "a /bin/sh child of the loaded CLI prints nothing on standard error" {
    _needs_bash3_sh
    run "$BASH" -c '
        export MANIFEST_CLI_CORE_MODULES_DIR="$1/modules"
        # shellcheck disable=SC1091
        source "$1/modules/core/manifest-core.sh" >/dev/null 2>&1 || exit 97
        # The whole CLI exports well over a hundred functions. Fewer means the
        # load stopped early and the child below was shown almost nothing.
        [ "$(declare -Fx | wc -l)" -gt 100 ] || exit 98
        /bin/sh -c ":" 2>&1 >/dev/null
    ' _ "$TEST_REPO_ROOT"
    if [ "$status" -ne 0 ] || [ -n "$output" ]; then
        printf 'status=%s, and the sh child printed:\n%s\n' "$status" "$output" >&2
        return 1
    fi
}

@test "create_default_run_tests finishes under set -e for a project with nothing declared" {
    # read -d '' returns 1 at end of input; only `|| true` keeps errexit from
    # ending the function there. The only caller runs it in a `||` context,
    # where errexit is off, so no other test can see that line fail.
    mkdir -p "$SCRATCH/proj/scripts"
    run "$BASH" -c '
        export MANIFEST_CLI_CORE_MODULES_DIR="$1/modules"
        # shellcheck disable=SC1091
        source "$1/modules/core/manifest-core.sh" >/dev/null 2>&1 || exit 97
        set -e
        create_default_run_tests "$2/scripts/run-tests.sh"
        echo reached-end
    ' _ "$TEST_REPO_ROOT" "$SCRATCH/proj"
    [ "$status" -eq 0 ]
    grep -q reached-end <<<"$output"
    grep -qF 'bootstrap_only=true' "$SCRATCH/proj/scripts/run-tests.sh"
}
