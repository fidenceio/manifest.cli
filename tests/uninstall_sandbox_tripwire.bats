#!/usr/bin/env bats
# bats file_tags=smoke

# Verifies the destructive-target sandbox tripwire in
# modules/system/manifest-install-paths.sh. The tripwire's job: when a bats
# process tries to destroy a path that is NOT under $BATS_TEST_TMPDIR, refuse
# loudly instead of nuking the developer's real install footprint.
#
# Adding a bats test that intentionally calls a destructive function against
# a real-shaped path is the safest way to prove the gate works — the gate is
# what stops the call from actually doing anything.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    HOME="$SCRATCH/home"
    mkdir -p "$HOME"
    export HOME
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

@test "predicate refuses empty path" {
    run manifest_install_paths_assert_destructive_target_safe "" "rm"
    [ "$status" -ne 0 ]
    grep -q "empty target path" <<<"$output"
}

@test "predicate refuses '/' and other system roots" {
    for sys in / /Users /home /usr /var /etc /opt /private; do
        run manifest_install_paths_assert_destructive_target_safe "$sys" "rm"
        [ "$status" -ne 0 ]
        grep -q "system path" <<<"$output"
    done
}

@test "predicate refuses bare \$HOME" {
    run manifest_install_paths_assert_destructive_target_safe "$HOME" "rm"
    [ "$status" -ne 0 ]
    grep -q "is \$HOME" <<<"$output"
}

@test "predicate accepts paths under \$BATS_TEST_TMPDIR" {
    run manifest_install_paths_assert_destructive_target_safe "$HOME/.manifest-cli" "rm"
    [ "$status" -eq 0 ]
}

@test "predicate refuses real-home target when bats is active" {
    # Simulate a future test that forgot to redirect HOME — point the candidate
    # at a real-user path while BATS_TEST_TMPDIR is set (which it always is
    # under bats).
    local real_target="/Users/somebody-who-does-not-exist/.manifest-cli"
    run manifest_install_paths_assert_destructive_target_safe "$real_target" "rm"
    [ "$status" -ne 0 ]
    grep -q "running under bats" <<<"$output"
    grep -q "sandbox tripwire" <<<"$output"
    grep -q "MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE" <<<"$output"
}

@test "escape hatch MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1 is honored with warning" {
    local real_target="/Users/somebody-who-does-not-exist/.manifest-cli"
    MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1 run manifest_install_paths_assert_destructive_target_safe "$real_target" "rm"
    [ "$status" -eq 0 ]
    grep -q "permitted by MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1" <<<"$output"
}

@test "brew predicate refuses brew operations under bats" {
    run manifest_install_paths_assert_destructive_brew_safe "brew uninstall manifest"
    [ "$status" -ne 0 ]
    grep -q "refusing brew uninstall manifest" <<<"$output"
}

@test "brew predicate honors escape hatch" {
    MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1 run manifest_install_paths_assert_destructive_brew_safe "brew uninstall manifest"
    [ "$status" -eq 0 ]
    grep -q "permitted by MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1" <<<"$output"
}

# Durable control: the brew guard must also fire for a plain (non-bats)
# invocation whose HOME points into a temp/sandbox tree. Without this, a script
# (or a careless manual repro) that redirects HOME but not brew would remove the
# host's real Homebrew install. Drop the bats marker so only the HOME heuristic
# is exercised.
@test "brew predicate refuses a sandboxed HOME even outside bats" {
    run env -u BATS_TEST_TMPDIR "HOME=${TMPDIR:-/tmp}/manifest-sandbox-home" \
        bash -c 'source "'"$TEST_REPO_ROOT"'/modules/system/manifest-install-paths.sh"; manifest_install_paths_assert_destructive_brew_safe "brew uninstall manifest"'
    [ "$status" -ne 0 ]
    grep -q "refusing brew uninstall manifest" <<<"$output"
}

@test "brew predicate allows a real (non-temp) HOME outside bats" {
    run env -u BATS_TEST_TMPDIR "HOME=/Users/realuser" \
        bash -c 'source "'"$TEST_REPO_ROOT"'/modules/system/manifest-install-paths.sh"; manifest_install_paths_assert_destructive_brew_safe "brew uninstall manifest"'
    [ "$status" -eq 0 ]
}

@test "remove_installation_directory refuses real-home target under bats" {
    # End-to-end: drive the actual destructive function (not the predicate
    # directly) against a real-shaped path. The function MUST refuse and
    # return non-zero without touching the filesystem.
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    # Synthesize a fake target inside SCRATCH but outside what the predicate
    # accepts (give it a sibling path that BATS_TEST_TMPDIR does not cover).
    local outside_target="/Users/nobody-here/.manifest-cli"
    # Don't create the dir — the function early-returns on missing dirs, so
    # plant a real dir at a path that simulates "wrong HOME".
    # Instead: temporarily lie to the function by passing a real-shaped path
    # that does exist on disk but is NOT under BATS_TEST_TMPDIR.
    # The system /tmp directory is guaranteed to exist on macOS/linux and is
    # NOT under BATS_TEST_TMPDIR.
    if [ -d "/tmp/manifest-tripwire-decoy" ]; then
        rm -rf "/tmp/manifest-tripwire-decoy" 2>/dev/null || true
    fi
    # The decoy carries a Manifest payload, so the ownership check passes and
    # the sandbox guard is what refuses. With an empty decoy the ownership
    # check refuses first and this test stays green with the guard deleted -
    # found in review by deleting it. Status 3 is the guard's own answer; the
    # ownership refusal returns 1.
    mkdir -p "/tmp/manifest-tripwire-decoy/modules/core"
    : > "/tmp/manifest-tripwire-decoy/modules/core/manifest-core.sh"
    run remove_installation_directory "/tmp/manifest-tripwire-decoy"
    [ "$status" -eq 3 ]
    # The decoy directory MUST still exist — the tripwire blocked the rm.
    [ -d "/tmp/manifest-tripwire-decoy" ]
    rm -rf "/tmp/manifest-tripwire-decoy"
}

@test "remove_installation_directory proceeds for sandboxed target" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local sandboxed="$SCRATCH/fake-install"
    # A Manifest payload, so the ownership check (below in this file) passes
    # and the sandbox guard is the only thing under test here.
    mkdir -p "$sandboxed/modules/core"
    : > "$sandboxed/modules/core/manifest-core.sh"
    run remove_installation_directory "$sandboxed"
    [ "$status" -eq 0 ]
    [ ! -d "$sandboxed" ]
}

# ============================================================================
# End-to-end coverage: remaining destructive sites in manifest-uninstall.sh
#
# Each test plants a decoy file/dir at a real-home-shaped path OUTSIDE
# $BATS_TEST_TMPDIR, overrides path-yielding helpers so the destructive
# function targets the decoy, then asserts the decoy survives. Filesystem
# state is the decisive check — return codes alone aren't reliable because
# some functions `continue` past refusals without bubbling an error.
# ============================================================================

@test "remove_cli_binary refuses real-home-shaped target end-to-end" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local decoy_dir="/tmp/manifest-tripwire-bin.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy="$decoy_dir/fake-manifest"
    : > "$decoy"
    run remove_cli_binary "$decoy"
    [ "$status" -ne 0 ]
    [ -f "$decoy" ]
    rm -rf "$decoy_dir"
}

@test "cleanup_config_files refuses config-file rm against real-home-shaped target" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local decoy_dir="/tmp/manifest-tripwire-config.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy="$decoy_dir/fake-config.yaml"
    echo "user_settings: keep-me" > "$decoy"
    manifest_install_paths_config_files() { printf '%s\n' "$decoy"; }
    manifest_install_paths_cache_dirs() { :; }
    manifest_install_paths_user_global_config() { echo "$decoy_dir/__nonexistent__"; }
    export -f manifest_install_paths_config_files
    export -f manifest_install_paths_cache_dirs
    export -f manifest_install_paths_user_global_config
    run cleanup_config_files true
    [ -f "$decoy" ]
    [ "$(cat "$decoy")" = "user_settings: keep-me" ]
    rm -rf "$decoy_dir"
}

@test "cleanup_config_files refuses cache-dir rm against real-home-shaped target" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local decoy_dir="/tmp/manifest-tripwire-data.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir/fake-data-dir"
    echo "important data" > "$decoy_dir/fake-data-dir/keep.txt"
    manifest_install_paths_config_files() { :; }
    manifest_install_paths_cache_dirs() { printf '%s\n' "$decoy_dir/fake-data-dir"; }
    manifest_install_paths_user_global_config() { echo "$decoy_dir/__nonexistent__"; }
    export -f manifest_install_paths_config_files
    export -f manifest_install_paths_cache_dirs
    export -f manifest_install_paths_user_global_config
    run cleanup_config_files true
    [ -d "$decoy_dir/fake-data-dir" ]
    [ "$(cat "$decoy_dir/fake-data-dir/keep.txt")" = "important data" ]
    rm -rf "$decoy_dir"
}

@test "cleanup_environment_variables refuses profile rewrite against real-home-shaped target" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local decoy_dir="/tmp/manifest-tripwire-profile.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy="$decoy_dir/fake-zshrc"
    cat > "$decoy" <<'EOF'
# User's real config — must not be touched
export PATH="$HOME/bin:$PATH"
export MANIFEST_CLI_FAKE=oops
alias ll='ls -la'
EOF
    local original_sum
    original_sum="$(sha256_of "$decoy")"
    manifest_install_paths_shell_profiles() { printf '%s\n' "$decoy"; }
    export -f manifest_install_paths_shell_profiles
    manifest_make_scratch_path() { echo "$BATS_TEST_TMPDIR"; }
    export -f manifest_make_scratch_path
    run cleanup_environment_variables
    [ -f "$decoy" ]
    local current_sum
    current_sum="$(sha256_of "$decoy")"
    [ "$current_sum" = "$original_sum" ]
    refute ls "$decoy".manifest-backup-* >/dev/null 2>&1
    rm -rf "$decoy_dir"
}

# ============================================================================
# End-to-end coverage: every destructive site in install-cli.sh
# ============================================================================

@test "install-cli cleanup_homebrew_install refuses user_bin rm against real-home-shaped target" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    local decoy_dir="/tmp/manifest-tripwire-installcli-bin.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy_bin="$decoy_dir/fake-manifest"
    : > "$decoy_bin"
    manifest_install_paths_user_binary() { echo "$decoy_bin"; }
    manifest_install_paths_global_state_dir() { echo "$decoy_dir/__no_state__"; }
    manifest_install_paths_legacy_install_dir() { echo "$decoy_dir/__no_legacy__"; }
    export -f manifest_install_paths_user_binary
    export -f manifest_install_paths_global_state_dir
    export -f manifest_install_paths_legacy_install_dir
    cleanup_environment_variables() { :; }
    export -f cleanup_environment_variables
    run cleanup_homebrew_install
    [ -f "$decoy_bin" ]
    rm -rf "$decoy_dir"
}

@test "install-cli cleanup_homebrew_install refuses state_dir rm against real-home-shaped target" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    local decoy_dir="/tmp/manifest-tripwire-installcli-state.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir/fake-state/runtime/v1"
    echo "important" > "$decoy_dir/fake-state/keep.txt"
    # A runtime entry, which the cleanup does try to remove: user state alone is
    # kept by the plan, so without this the guard would never be reached.
    echo "runtime" > "$decoy_dir/fake-state/runtime/v1/marker"
    manifest_install_paths_user_binary() { echo "$decoy_dir/__no_bin__"; }
    manifest_install_paths_global_state_dir() { echo "$decoy_dir/fake-state"; }
    manifest_install_paths_legacy_install_dir() { echo "$decoy_dir/__no_legacy__"; }
    export -f manifest_install_paths_user_binary
    export -f manifest_install_paths_global_state_dir
    export -f manifest_install_paths_legacy_install_dir
    cleanup_environment_variables() { :; }
    export -f cleanup_environment_variables
    run cleanup_homebrew_install
    [ -d "$decoy_dir/fake-state" ]
    [ "$(cat "$decoy_dir/fake-state/keep.txt")" = "important" ]
    [ "$(cat "$decoy_dir/fake-state/runtime/v1/marker")" = "runtime" ]
    grep -qF "sandbox guard" <<<"$output"
    rm -rf "$decoy_dir"
}

@test "install-cli cleanup_legacy_locations refuses rm against real-home-shaped target" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    local decoy_dir="/tmp/manifest-tripwire-installcli-legacy.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir/fake-legacy"
    echo "important" > "$decoy_dir/fake-legacy/keep.txt"
    manifest_install_paths_legacy_install_dir() { echo "$decoy_dir/fake-legacy"; }
    export -f manifest_install_paths_legacy_install_dir
    run cleanup_legacy_locations
    [ -d "$decoy_dir/fake-legacy" ]
    [ "$(cat "$decoy_dir/fake-legacy/keep.txt")" = "important" ]
    rm -rf "$decoy_dir"
}

@test "install-cli cleanup_environment_variables refuses profile rewrite against real-home-shaped target" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    local decoy_dir="/tmp/manifest-tripwire-installcli-profile.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy="$decoy_dir/fake-bashrc"
    cat > "$decoy" <<'EOF'
# User's real bashrc
export MANIFEST_CLI_GHOST=oops
alias gs='git status'
EOF
    local original_sum
    original_sum="$(sha256_of "$decoy")"
    manifest_install_paths_shell_profiles() { printf '%s\n' "$decoy"; }
    export -f manifest_install_paths_shell_profiles
    run cleanup_environment_variables
    [ -f "$decoy" ]
    local current_sum
    current_sum="$(sha256_of "$decoy")"
    [ "$current_sum" = "$original_sum" ]
    refute ls "$decoy".manifest-backup-* >/dev/null 2>&1
    rm -rf "$decoy_dir"
}

# ============================================================================
# End-to-end coverage: every destructive site in uninstall-cli.sh
#
# remove_path is the chokepoint for install_dirs/binaries/configs/data_dirs
# blocks in apply_plan — one direct test covers all four. Completion rm and
# profile rewrite have their own predicate sites and need their own tests.
# ============================================================================

@test "uninstall-cli remove_path refuses real-home-shaped target" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/uninstall-cli.sh"
    local decoy_dir="/tmp/manifest-tripwire-uninstallcli-path.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir/fake-target"
    echo "important" > "$decoy_dir/fake-target/keep.txt"
    run remove_path "$decoy_dir/fake-target" "no"
    [ "$status" -ne 0 ]
    [ -d "$decoy_dir/fake-target" ]
    [ "$(cat "$decoy_dir/fake-target/keep.txt")" = "important" ]
    rm -rf "$decoy_dir"
}

@test "uninstall-cli completion rm in apply_plan refuses real-home-shaped target" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/uninstall-cli.sh"
    local decoy_dir="/tmp/manifest-tripwire-uninstallcli-completion.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy="$decoy_dir/fake-completion"
    : > "$decoy"
    found_install_dirs()      { :; }
    found_binaries()          { :; }
    found_configs()           { :; }
    found_data_dirs()         { :; }
    found_profile_files()     { :; }
    brew_package_present()    { return 1; }
    brew_tap_present()        { return 1; }
    brew_completion_targets() { printf '%s\n' "$decoy"; }
    export -f found_install_dirs found_binaries found_configs found_data_dirs
    export -f found_profile_files brew_package_present brew_tap_present
    export -f brew_completion_targets
    run apply_plan
    [ -f "$decoy" ]
    rm -rf "$decoy_dir"
}

@test "uninstall-cli profile rewrite in apply_plan refuses real-home-shaped target" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/uninstall-cli.sh"
    local decoy_dir="/tmp/manifest-tripwire-uninstallcli-profile.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy="$decoy_dir/fake-zshrc"
    cat > "$decoy" <<'EOF'
# User's real zshrc
export MANIFEST_CLI_OOPS=1
export PATH="$HOME/.manifest-cli/bin:$PATH"
alias x='echo y'
EOF
    local original_sum
    original_sum="$(sha256_of "$decoy")"
    found_install_dirs()      { :; }
    found_binaries()          { :; }
    found_configs()           { :; }
    found_data_dirs()         { :; }
    brew_completion_targets() { :; }
    brew_package_present()    { return 1; }
    brew_tap_present()        { return 1; }
    found_profile_files()     { printf '%s\n' "$decoy"; }
    export -f found_install_dirs found_binaries found_configs found_data_dirs
    export -f brew_completion_targets brew_package_present brew_tap_present
    export -f found_profile_files
    run apply_plan
    [ -f "$decoy" ]
    local current_sum
    current_sum="$(sha256_of "$decoy")"
    [ "$current_sum" = "$original_sum" ]
    refute ls "$decoy".manifest-backup-* >/dev/null 2>&1
    rm -rf "$decoy_dir"
}

# ============================================================================
# Ownership: `manifest uninstall` removes only a directory that is a Manifest
# install (TRACKER §3).
#
# manifest_install_paths_install_dirs also yields whatever
# MANIFEST_CLI_INSTALL_LOCATION / MANIFEST_CLI_INSTALL_DIR name. The sandbox
# guard above cannot tell a Manifest install from any other directory; these
# tests hold the module to the same evidence uninstall-cli.sh requires. Every
# target sits under $SCRATCH, so the sandbox guard allows it and the ownership
# check is the only thing that can refuse.
# ============================================================================

@test "ownership: remove_installation_directory refuses a directory with no Manifest payload, and keeps its contents" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local foreign="$SCRATCH/someone-elses-data"
    mkdir -p "$foreign/sub"
    echo "irreplaceable" > "$foreign/sub/keep.txt"
    run remove_installation_directory "$foreign"
    [ "$status" -ne 0 ]
    [ "$status" -ne 3 ]
    [ "$(cat "$foreign/sub/keep.txt")" = "irreplaceable" ]
    grep -qF "$foreign" <<<"$output"
    grep -qF "not a Manifest CLI install directory" <<<"$output"
}

@test "ownership: positive control - each payload layout IS removed" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local current="$SCRATCH/custom-current" flat="$SCRATCH/custom-flat"
    local runtime="$SCRATCH/custom-location"
    # The versioned runtime with the installer's `current` link into it. A
    # plain folder named `current` is not a layout either: that too is
    # tests/uninstall_owned_only.bats.
    mkdir -p "$current/runtime/v1.2.3/modules/core" "$flat/modules/core"
    mkdir -p "$runtime/runtime/v1.2.3/modules/core"
    : > "$current/runtime/v1.2.3/modules/core/manifest-core.sh"
    ln -s runtime/v1.2.3 "$current/current"
    : > "$flat/modules/core/manifest-core.sh"
    # What install-cli.sh wrote under a custom MANIFEST_CLI_INSTALL_LOCATION
    # before it refused one: the versioned runtime, with the `current` link
    # made elsewhere.
    : > "$runtime/runtime/v1.2.3/modules/core/manifest-core.sh"
    # A file named manifest.config.global.yaml is not a layout: that is
    # tests/uninstall_owned_only.bats (TRACKER §3 (iv)).
    local dir
    for dir in "$current" "$flat" "$runtime"; do
        run remove_installation_directory "$dir"
        [ "$status" -eq 0 ]
        [ ! -e "$dir" ]
    done
}

# The state root holds the user's state beside the runtime, so it is never
# removed whole: uninstall takes it entry by entry. Until this was refused
# here, any spelling the callers' exact string compare did not catch reached
# `rm -rf` of the folder while the plan said "keep" (TRACKER §3, steward r1 F1).
@test "ownership: the state root is refused whole under every spelling, payload or not" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local state="$HOME/.manifest-cli"
    mkdir -p "$state/current/modules/core"
    : > "$state/current/modules/core/manifest-core.sh"
    : > "$state/manifest.config.global.yaml"
    ln -s "$state" "$SCRATCH/alias"
    local spelling
    for spelling in "$state" "$state/" "$state//" "$HOME/./.manifest-cli" "$SCRATCH/alias"; do
        run remove_installation_directory "$spelling"
        echo "$spelling -> $status: $output"
        [ "$status" -ne 0 ]
        [ "$status" -ne 3 ]
        [ -f "$state/manifest.config.global.yaml" ]
        grep -qF "never removes whole" <<<"$output"
    done
    # A directory that holds the state root is refused for the same reason,
    # even with a payload of its own.
    mkdir -p "$HOME/modules/core"
    : > "$HOME/modules/core/manifest-core.sh"
    run manifest_install_paths_is_owned_install_dir "$HOME"
    [ "$status" -ne 0 ]
}

@test "ownership: the preview names an unowned directory as refused, never as 'Would remove'" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local foreign="$SCRATCH/someone-elses-data" owned="$SCRATCH/custom-flat"
    mkdir -p "$foreign" "$owned/modules/core"
    : > "$owned/modules/core/manifest-core.sh"
    find_cli_binaries()    { :; }
    is_homebrew_installed() { return 1; }
    MANIFEST_CLI_INSTALL_DIR="$foreign" MANIFEST_CLI_INSTALL_LOCATION="$owned" \
        run _manifest_uninstall_print_artifact_plan "  "
    [ "$status" -eq 0 ]
    # Presence control: the owned directory is still planned for removal, so
    # the absence asserted next is not an empty plan.
    grep -qF "Would remove installation directory: $owned" <<<"$output"
    refute grep -qF "Would remove installation directory: $foreign" <<<"$output"
    grep -qF "Would refuse installation directory: $foreign" <<<"$output"
}

@test "ownership: uninstall_manifest with MANIFEST_CLI_INSTALL_DIR aimed at a foreign directory leaves it intact and exits non-zero" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local foreign="$SCRATCH/someone-elses-data"
    mkdir -p "$foreign"
    echo "irreplaceable" > "$foreign/keep.txt"
    find_cli_binaries()      { :; }
    find_completion_files()  { :; }
    is_homebrew_installed()  { return 1; }
    cleanup_config_files()   { :; }
    cleanup_environment_variables() { :; }
    MANIFEST_CLI_INSTALL_DIR="$foreign" run uninstall_manifest "true" "true"
    [ "$status" -ne 0 ]
    [ "$(cat "$foreign/keep.txt")" = "irreplaceable" ]
}

@test "ownership: a git checkout of the Manifest source is never an install, payload or not" {
    # scripts/manifest-cli-wrapper.sh reads MANIFEST_CLI_INSTALL_DIR as a CLI
    # root, so a contributor can have it pointed at their checkout. The
    # checkout carries the flat payload exactly.
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local checkout="$SCRATCH/dev/manifest.cli"
    mkdir -p "$checkout/modules/core"
    : > "$checkout/modules/core/manifest-core.sh"
    git init -q "$checkout"
    echo "uncommitted work" > "$checkout/notes.txt"
    # Presence control: without the .git it IS evidence, so the refusal below
    # is the .git and nothing else.
    local twin="$SCRATCH/dev/flat-install"
    mkdir -p "$twin/modules/core"
    : > "$twin/modules/core/manifest-core.sh"
    run manifest_install_paths_is_owned_install_dir "$twin"
    [ "$status" -eq 0 ]

    run remove_installation_directory "$checkout"
    [ "$status" -eq 1 ]
    [ -d "$checkout/.git" ]
    [ "$(cat "$checkout/notes.txt")" = "uncommitted work" ]
    # The message gives the real reason. "No payload found" about a checkout
    # that has one is a reason nobody can act on.
    grep -q "holds a .git" <<<"$output"
    refute grep -q "no Manifest payload found" <<<"$output"

    # A linked worktree and a --separate-git-dir checkout have a .git FILE, and
    # a link is a third shape; a directory-only test would miss all three.
    local wt="$SCRATCH/dev/worktree-shaped" linked="$SCRATCH/dev/link-shaped"
    mkdir -p "$wt/modules/core" "$linked/modules/core"
    : > "$wt/modules/core/manifest-core.sh"
    : > "$linked/modules/core/manifest-core.sh"
    echo "gitdir: /elsewhere/.git/worktrees/x" > "$wt/.git"
    ln -s /nonexistent/gitdir "$linked/.git"
    run manifest_install_paths_is_owned_install_dir "$wt"
    [ "$status" -ne 0 ]
    run manifest_install_paths_is_owned_install_dir "$linked"
    [ "$status" -ne 0 ]
}

@test "ownership: the standalone uninstall-cli.sh refuses the same directory, in its plan and in its apply" {
    # The standalone script's is_owned_install_dir had no test of its own:
    # forcing it true left every file green. It delegates to the shared
    # predicate when the module is loaded, which is the case here.
    local foreign="$SCRATCH/someone-elses-data" owned="$SCRATCH/custom-flat"
    mkdir -p "$foreign" "$owned/modules/core"
    echo "irreplaceable" > "$foreign/keep.txt"
    : > "$owned/modules/core/manifest-core.sh"
    export MANIFEST_CLI_INSTALL_DIR="$foreign" MANIFEST_CLI_INSTALL_LOCATION="$owned"
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/uninstall-cli.sh"
    found_binaries()          { :; }
    found_configs()           { :; }
    found_data_dirs()         { :; }
    found_profile_files()     { :; }
    brew_completion_targets() { :; }
    brew_package_present()    { return 1; }
    brew_tap_present()        { return 1; }

    run is_owned_install_dir "$foreign"
    [ "$status" -ne 0 ]
    run is_owned_install_dir "$owned"
    [ "$status" -eq 0 ]
    # The standalone gives the shared predicate's answer, not an older copy's:
    # a payload directory with a .git is a checkout. `./uninstall-cli.sh` from
    # a checkout is the documented way to run it, so this is the case that
    # matters most here. Red with the delegation deleted.
    local checkout="$SCRATCH/dev-checkout"
    mkdir -p "$checkout/modules/core"
    : > "$checkout/modules/core/manifest-core.sh"
    : > "$checkout/.git"
    run is_owned_install_dir "$checkout"
    [ "$status" -ne 0 ]

    run print_plan
    grep -qF "REFUSE dir:        $foreign" <<<"$output"
    grep -qF "remove dir:        $owned" <<<"$output"

    run apply_plan
    [ "$status" -ne 0 ]
    [ "$(cat "$foreign/keep.txt")" = "irreplaceable" ]
    [ ! -e "$owned" ]                  # positive control: the apply ran
    unset MANIFEST_CLI_INSTALL_DIR MANIFEST_CLI_INSTALL_LOCATION
}
