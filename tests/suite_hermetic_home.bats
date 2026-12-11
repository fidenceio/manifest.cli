#!/usr/bin/env bats
#
# No test writes to the home folder of whoever runs the suite.
#
# Half the test files never set HOME, and the code under test writes there.
# tests/ship_resume.bats ran manifest_ship_repo_finish, which opened a ship log
# in the runner's real ~/.manifest-cli/logs and ran its keep-last-20 rotation
# there; a release gate on the maintainer's Mac left a "finish v1.2.3" log among
# their own ship logs (TRACKER §3, 2026-12-10). tests/helpers/setup.bash now gives
# every test a home under BATS_TEST_TMPDIR. These tests deliberately do not set
# HOME themselves: they see what a test that forgot to sees.

load 'helpers/setup'

@test "a test that never sets HOME runs in a home of its own under BATS_TEST_TMPDIR" {
    [ -n "${MANIFEST_CLI_TEST_ORIGINAL_HOME:-}" ]
    [ "$HOME" != "$MANIFEST_CLI_TEST_ORIGINAL_HOME" ]
    [[ "$HOME" == "$BATS_TEST_TMPDIR"/* ]]
    [ -d "$HOME" ]
}

@test "the XDG folders cannot point a tool back at the runner's home" {
    [ -z "${XDG_CONFIG_HOME:-}" ]
    [ -z "${XDG_DATA_HOME:-}" ]
    [ -z "${XDG_STATE_HOME:-}" ]
    [ -z "${XDG_CACHE_HOME:-}" ]
}

@test "a ship log opened by a test lands in the test's home, not the runner's" {
    load_modules "system/manifest-os.sh" "git/manifest-git.sh" "workflow/manifest-orchestrator.sh"
    local before=""
    if [ -d "$MANIFEST_CLI_TEST_ORIGINAL_HOME/.manifest-cli/logs" ]; then
        before="$(ls "$MANIFEST_CLI_TEST_ORIGINAL_HOME/.manifest-cli/logs")"
    fi
    manifest_ship_log_begin "manifest ship repo (hermetic-home guard)" >/dev/null 2>&1
    [ -n "${MANIFEST_CLI_SHIP_LOG_FILE:-}" ]
    [[ "$MANIFEST_CLI_SHIP_LOG_FILE" == "$BATS_TEST_TMPDIR"/* ]]
    grep -qF "hermetic-home guard" "$MANIFEST_CLI_SHIP_LOG_FILE"
    local after=""
    if [ -d "$MANIFEST_CLI_TEST_ORIGINAL_HOME/.manifest-cli/logs" ]; then
        after="$(ls "$MANIFEST_CLI_TEST_ORIGINAL_HOME/.manifest-cli/logs")"
    fi
    [ "$before" = "$after" ]
}
