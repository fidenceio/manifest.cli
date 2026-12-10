#!/usr/bin/env bats
#
# TRACKER §3, uninstall remainders (v) and (vii); FLEET_MANAGER_DESIGN.md,
# "Install, upgrade, uninstall and doctor", rules 1 and 2.
#
# ~/.manifest-cli holds the install (runtime/, current) AND the user's state
# (the global configuration, audit/, trust records, gh-rate/). Before this
# change both uninstall paths removed the whole folder: `./uninstall-cli.sh -y`
# said only "remove dir: …/.manifest-cli" and exit 0, and `manifest uninstall`
# asked about the global configuration after the folder holding it was gone.
#
# Rule 1: uninstall removes the runtime and keeps the user's state unless
# --purge is given, and its preview names every path it keeps and removes.
# Rule 2: nothing a repository tracks is removed, which covers a repository
# rooted at the home folder and a state folder that is itself a repository.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/work"
    export HOME
    unset MANIFEST_CLI_INSTALL_DIR MANIFEST_CLI_INSTALL_LOCATION
    STATE="$HOME/.manifest-cli"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

# The shape measured on 2026-12-05: a §5.7 install plus every kind of state.
make_state_root() {
    mkdir -p "$STATE/runtime/v1.0.0/modules/core" "$STATE/audit" "$STATE/gh-rate" "$STATE/logs"
    printf '# runtime\n' > "$STATE/runtime/v1.0.0/modules/core/manifest-core.sh"
    ln -s runtime/v1.0.0 "$STATE/current"
    printf 'schema_version: 1\n' > "$STATE/manifest.config.global.yaml"
    printf 'entry\n' > "$STATE/audit/apply.log"
    printf 'repo\tcmd\n' > "$STATE/trusted-repo-commands.tsv"
    printf '1700000000\n' > "$STATE/gh-rate/mutation-epochs"
    mkdir -p "$HOME/.local/bin"
    printf '#!/usr/bin/env bash\n# Manifest CLI\n' > "$HOME/.local/bin/manifest"
    chmod +x "$HOME/.local/bin/manifest"
}

assert_state_kept() {
    [ -f "$STATE/manifest.config.global.yaml" ]
    [ -f "$STATE/audit/apply.log" ]
    [ -f "$STATE/trusted-repo-commands.tsv" ]
    [ -f "$STATE/gh-rate/mutation-epochs" ]
}

assert_runtime_gone() {
    [ ! -e "$STATE/runtime" ]
    [ ! -e "$STATE/current" ] && [ ! -L "$STATE/current" ]
    [ ! -e "$HOME/.local/bin/manifest" ]
}

run_manifest() {
    cd "$SCRATCH/work"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" "$@"
}

# The standalone looks for Homebrew and for any `manifest` on PATH, and sweeps
# $TMPDIR/manifest-cli; on a host with a real install those are outside the
# sandbox, the tripwire refuses them, and the run exits 1 for reasons this file
# is not about. Give it a PATH holding git and the base system, and a TMPDIR of
# its own.
run_standalone() {
    mkdir -p "$SCRATCH/bin" "$SCRATCH/tmp"
    ln -sf "$(command -v git)" "$SCRATCH/bin/git"
    cd "$SCRATCH/work"
    run env PATH="$SCRATCH/bin:/usr/bin:/bin" TMPDIR="$SCRATCH/tmp" \
        "$BASH" "$TEST_REPO_ROOT/uninstall-cli.sh" "$@"
}

# The standalone also sweeps the fixed /tmp/manifest-cli, which TMPDIR cannot
# move and the test cannot override (the script loads its module in a new
# process). Where another test left that folder behind — the container leg
# shares /tmp — the sandbox tripwire refuses it and the run exits 1. Accept
# that one cause and no other: every problem line must name that folder.
assert_standalone_succeeded() {
    [ "$status" -eq 0 ] && return 0
    [ "$status" -eq 1 ] && [ -e /tmp/manifest-cli ] || return 1
    grep -qF "refusing destructive rm on '/tmp/manifest-cli'" <<<"$output" || return 1
    ! grep -E "Refused|REFUSE|refusing|Could not|Still present" <<<"$output" | grep -vqF "/tmp/manifest-cli"
}

# --- manifest uninstall --------------------------------------------------------

@test "manifest uninstall -y removes the runtime and keeps the user's state" {
    make_state_root
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    assert_runtime_gone
    assert_state_kept
    grep -qF "Kept $STATE/manifest.config.global.yaml" <<<"$output"
}

@test "manifest uninstall preview names each path it keeps and each it removes" {
    make_state_root
    run_manifest uninstall
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qF "Would remove: $STATE/runtime" <<<"$output"
    grep -qF "Would remove: $STATE/current" <<<"$output"
    grep -qF "Would keep: $STATE/manifest.config.global.yaml" <<<"$output"
    grep -qF "Would keep: $STATE/audit" <<<"$output"
    grep -qF "Would keep: $STATE/trusted-repo-commands.tsv" <<<"$output"
    grep -qF "Would keep: $STATE/gh-rate" <<<"$output"
    refute grep -qF "Would remove installation directory: $STATE" <<<"$output"
    [ -d "$STATE/runtime" ]
}

@test "manifest uninstall --purge -y removes the state as well, and the folder" {
    make_state_root
    run_manifest uninstall --purge --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$STATE" ]
}

@test "manifest uninstall --purge preview names the state as removed" {
    make_state_root
    run_manifest uninstall --purge
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qF "Would remove: $STATE/manifest.config.global.yaml" <<<"$output"
    grep -qF "manifest uninstall --purge -y" <<<"$output"
    [ -f "$STATE/manifest.config.global.yaml" ]
}

@test "manifest uninstall keeps a legacy config file outside the state folder unless --purge" {
    make_state_root
    printf 'x=1\n' > "$HOME/.manifestrc"
    run_manifest uninstall --force -y
    [ "$status" -eq 0 ]
    [ -f "$HOME/.manifestrc" ]
    run_manifest uninstall --purge --force -y
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.manifestrc" ]
}

@test "manifest reinstall's uninstall phase keeps the user's state" {
    make_state_root
    run_manifest reinstall
    echo "$output"
    grep -qF "Would keep: $STATE/manifest.config.global.yaml" <<<"$output"
}

# --- uninstall-cli.sh ----------------------------------------------------------

@test "uninstall-cli.sh -y removes the runtime and keeps the user's state, exit 0" {
    make_state_root
    run_standalone -y
    echo "$output"
    assert_standalone_succeeded
    assert_runtime_gone
    assert_state_kept
    grep -qF "Kept $STATE/manifest.config.global.yaml" <<<"$output"
}

@test "uninstall-cli.sh preview names each path it keeps and each it removes" {
    make_state_root
    run_standalone
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qF "remove:            $STATE/runtime" <<<"$output"
    grep -qF "keep:              $STATE/manifest.config.global.yaml" <<<"$output"
    grep -qF "keep:              $STATE/audit" <<<"$output"
    refute grep -qF "remove dir:        $STATE" <<<"$output"
}

@test "uninstall-cli.sh --purge -y removes the whole state folder" {
    make_state_root
    run_standalone --purge -y
    echo "$output"
    assert_standalone_succeeded
    [ ! -e "$STATE" ]
}

# --- install-cli.sh, switching to (or re-running on) the Homebrew channel ------
#
# cleanup_homebrew_install runs on every Homebrew-channel run of install-cli.sh,
# and ~/.manifest-cli exists on every Homebrew install (create_configuration
# writes the global configuration there), so it is not a one-time migration.
# It removed the whole folder; it now takes the runtime through the same plan.

@test "install-cli.sh cleanup_homebrew_install removes the old runtime and keeps the user's state" {
    make_state_root
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    cleanup_environment_variables() { :; }
    run cleanup_homebrew_install
    echo "$output"
    [ "$status" -eq 0 ]
    assert_runtime_gone
    assert_state_kept
}

@test "install-cli.sh cleanup_homebrew_install says nothing when only the user's state is there" {
    make_state_root
    rm -rf "$STATE/runtime" "$STATE/current" "$HOME/.local/bin/manifest"
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    cleanup_environment_variables() { echo "profiles touched"; }
    run cleanup_homebrew_install
    echo "$output"
    [ "$status" -eq 0 ]
    assert_state_kept
    refute grep -qF "Cleaning up previous manual installation" <<<"$output"
    refute grep -qF "profiles touched" <<<"$output"
}

# --- rule 2: nothing a repository tracks ---------------------------------------

make_home_repo_tracking() {
    git -C "$HOME" init -q
    git -C "$HOME" add -- "$@"
    git -C "$HOME" -c user.email=t@example.com -c user.name=t commit -q -m track
}

@test "a repository rooted at the home folder: --purge leaves the tracked global configuration" {
    make_state_root
    make_home_repo_tracking .manifest-cli/manifest.config.global.yaml
    run_manifest uninstall --purge --force -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -f "$STATE/manifest.config.global.yaml" ]
    grep -qF "tracked by git" <<<"$output"
    # everything untracked still went
    [ ! -e "$STATE/audit" ]
    [ ! -e "$STATE/runtime" ]
}

@test "a repository rooted at the home folder: a tracked runtime entry is refused, not removed" {
    make_state_root
    make_home_repo_tracking .manifest-cli/runtime
    run_standalone -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -f "$STATE/runtime/v1.0.0/modules/core/manifest-core.sh" ]
    grep -qF "tracked by git" <<<"$output"
}

@test "a repository rooted at the home folder: a tracked ~/.manifestrc survives --purge" {
    make_state_root
    printf 'x=1\n' > "$HOME/.manifestrc"
    make_home_repo_tracking .manifestrc
    run_standalone --purge -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -f "$HOME/.manifestrc" ]
    grep -qF "tracked by git" <<<"$output"
}

@test "a state folder that is itself a repository keeps its .git under --purge" {
    make_state_root
    git -C "$STATE" init -q
    run_manifest uninstall --purge --force -y
    echo "$output"
    [ -d "$STATE/.git" ]
    [ ! -e "$STATE/audit" ]
}

@test "positive control: untracked state in a home repository is still removed by --purge" {
    make_state_root
    printf 'other\n' > "$HOME/notes.txt"
    make_home_repo_tracking notes.txt
    run_standalone --purge -y
    echo "$output"
    assert_standalone_succeeded
    [ ! -e "$STATE" ]
    [ -f "$HOME/notes.txt" ]
}

# ==============================================================================
# Steward review r1, 2026-12-09 (TRACKER §3): seven ways the rules above did not
# hold. Each test below failed against the tree as it stood before its fix.
# ==============================================================================

# --- F1: another spelling of the state root ------------------------------------
#
# Both uninstall paths skipped the state root by exact string compare, and the
# ownership test then accepted any other spelling by its payload, so a trailing
# slash reached `rm -rf` of the whole folder while the plan said "keep".

@test "F1: manifest uninstall -y keeps the state when MANIFEST_CLI_INSTALL_DIR spells the state root with a trailing slash" {
    make_state_root
    export MANIFEST_CLI_INSTALL_DIR="$STATE/"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    assert_runtime_gone
    assert_state_kept
    refute grep -qF "Removing installation directory" <<<"$output"
}

@test "F1: uninstall-cli.sh -y keeps the state when MANIFEST_CLI_INSTALL_LOCATION is a link to the state root" {
    make_state_root
    ln -s "$STATE" "$SCRATCH/alias"
    export MANIFEST_CLI_INSTALL_LOCATION="$SCRATCH/alias"
    run_standalone -y
    echo "$output"
    assert_standalone_succeeded
    assert_runtime_gone
    assert_state_kept
    refute grep -qE "remove dir: +($STATE|$SCRATCH/alias)" <<<"$output"
}

@test "F1: the plan skips the state root under another spelling instead of naming it an installation directory" {
    make_state_root
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    find_installation_locations() { printf '%s\n' "$STATE/"; }
    find_cli_binaries()           { :; }
    is_homebrew_installed()       { return 1; }
    run _manifest_uninstall_print_artifact_plan "  "
    echo "$output"
    [ "$status" -eq 0 ]
    refute grep -qF "installation directory: $STATE" <<<"$output"
    # Presence control: the plan is not empty, the state root is still planned.
    grep -qF "Would remove: $STATE/runtime" <<<"$output"
    grep -qF "Would keep: $STATE/manifest.config.global.yaml" <<<"$output"
}

# --- F2: a tracked path that is kept anyway is not a refusal -------------------

@test "F2: manifest uninstall -y exits 0 when a dotfiles repository tracks configuration it keeps" {
    make_state_root
    printf 'x=1\n' > "$HOME/.manifestrc"
    make_home_repo_tracking .manifestrc .manifest-cli/manifest.config.global.yaml
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    refute grep -qF "Refused" <<<"$output"
    grep -qF "Kept $HOME/.manifestrc" <<<"$output"
    grep -qF "Kept $STATE/manifest.config.global.yaml" <<<"$output"
    assert_runtime_gone
    assert_state_kept
}

@test "F2: uninstall-cli.sh -y exits 0 when a dotfiles repository tracks configuration it keeps" {
    make_state_root
    printf 'x=1\n' > "$HOME/.manifestrc"
    make_home_repo_tracking .manifestrc .manifest-cli/manifest.config.global.yaml
    run_standalone -y
    echo "$output"
    assert_standalone_succeeded
    refute grep -qE "Refused|REFUSE" <<<"$output"
    assert_runtime_gone
    [ -f "$HOME/.manifestrc" ]
}

# --- F3: git that cannot find, or cannot open, the repository ------------------
#
# The tracked check asked `git rev-parse` first and read any failure as "not in
# a repository", so the caller's environment, or a repository git would not
# open, turned rule 2 off: tracked files were removed with exit 0.

# $1=VAR $2=value: with it exported, a runtime entry the home repository tracks
# is still refused.
assert_tracked_runtime_refused_with() {
    make_state_root
    make_home_repo_tracking .manifest-cli/runtime
    export "$1=$2"
    run_standalone -y
    unset "$1"
    echo "$output"
    [ "$status" -ne 0 ]
    [ -f "$STATE/runtime/v1.0.0/modules/core/manifest-core.sh" ]
    grep -qE "Refused $STATE/runtime: (it is tracked by git|git could not say)" <<<"$output"
}

@test "F3: GIT_CEILING_DIRECTORIES at the home folder does not hide the repository rooted there" {
    assert_tracked_runtime_refused_with GIT_CEILING_DIRECTORIES "$HOME"
}

@test "F3: a malformed GIT_CONFIG_PARAMETERS does not turn the tracked check off" {
    assert_tracked_runtime_refused_with GIT_CONFIG_PARAMETERS "'broken"
}

@test "F3: GIT_COMMON_DIR aimed elsewhere does not turn the tracked check off" {
    assert_tracked_runtime_refused_with GIT_COMMON_DIR "$SCRATCH/nowhere"
}

@test "F3: GIT_OBJECT_DIRECTORY aimed elsewhere does not turn the tracked check off" {
    assert_tracked_runtime_refused_with GIT_OBJECT_DIRECTORY "$SCRATCH/nowhere"
}

@test "F3: a malformed GIT_CONFIG_COUNT does not turn the tracked check off" {
    assert_tracked_runtime_refused_with GIT_CONFIG_COUNT "not-a-number"
}

@test "F3: a .git above the state folder that git cannot open is a refusal, not 'untracked'" {
    make_state_root
    # A .git file whose git directory is gone: `git rev-parse` exits 128.
    printf 'gitdir: %s\n' "$SCRATCH/missing-git-dir" > "$HOME/.git"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -f "$STATE/runtime/v1.0.0/modules/core/manifest-core.sh" ]
    grep -qF "Refused $STATE/runtime: git could not say whether it is tracked" <<<"$output"
    grep -qF "/.git exists" <<<"$output"
    # What is kept is still kept without a refusal (F2).
    grep -qF "Kept $STATE/manifest.config.global.yaml" <<<"$output"
}

@test "F3: negative control - with no .git above it, a failing rev-parse is 'not in a repository'" {
    make_state_root
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    run manifest_install_paths_git_tracked_reason "$STATE/runtime"
    echo "$output"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

# --- F4: a name the tab-separated plan cannot carry ----------------------------

@test "F4: a newline in a state entry's name adds no line to the plan and removes nothing else" {
    make_state_root
    local odd=$'x\nremove\tvictim'
    : > "$STATE/$odd"
    printf 'mine\n' > "$SCRATCH/work/victim"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ -f "$SCRATCH/work/victim" ]
    [ -e "$STATE/$odd" ]
    grep -qF "Kept $STATE/x?remove?victim" <<<"$output"
    refute grep -qE "(Removed|Could not remove|refusing destructive rm on) '?victim" <<<"$output"
    assert_runtime_gone
}

@test "F4: --purge refuses an entry whose name holds a tab instead of removing a different path" {
    make_state_root
    local odd=$'a\tb'
    : > "$STATE/$odd"
    run_manifest uninstall --purge --force -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -e "$STATE/$odd" ]
    grep -qF "Refused $STATE/a?b: its name holds a tab or a newline" <<<"$output"
    # everything that could be named still went
    [ ! -e "$STATE/audit" ]
    [ ! -e "$STATE/runtime" ]
}

@test "F4: the apply removes only an entry of the state root or a configuration file, whatever the plan says" {
    make_state_root
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    mkdir -p "$SCRATCH/elsewhere" "$STATE/audit/deep"
    printf 'mine\n' > "$SCRATCH/elsewhere/victim"
    printf 'x=1\n' > "$HOME/.manifestrc"
    manifest_install_paths_uninstall_state_plan() {
        printf 'remove\t%s\t%s\n' "$SCRATCH/elsewhere/victim" "forged"
        printf 'remove\t%s\t%s\n' "victim" "forged, relative"
        printf 'remove\t%s\t%s\n' "$STATE/audit/deep" "forged, below an entry"
        printf 'remove\t%s\t%s\n' "$STATE/.." "forged, dot-dot"
        printf 'remove\t%s\t%s\n' "$STATE/runtime" "installed runtime"
        printf 'remove\t%s\t%s\n' "$HOME/.manifestrc" "configuration (--purge)"
    }
    cd "$SCRATCH/elsewhere"
    run manifest_install_paths_uninstall_state_apply true ""
    echo "$output"
    [ "$status" -eq 4 ]
    [ -f "$SCRATCH/elsewhere/victim" ]
    [ -d "$STATE/audit/deep" ]
    [ -d "$HOME" ]
    grep -qF "Refused $SCRATCH/elsewhere/victim: it is not an entry of $STATE" <<<"$output"
    # Positive control: the two legitimate lines were carried out.
    [ ! -e "$STATE/runtime" ]
    [ ! -e "$HOME/.manifestrc" ]
}

# --- F5: a state root that is a symbolic link ----------------------------------

make_linked_state_root() {
    mkdir -p "$SCRATCH/dotfiles/manifest-cli"
    ln -s "$SCRATCH/dotfiles/manifest-cli" "$STATE"
    make_state_root
}

@test "F5: a symlinked state root is planned through the link: runtime removed, state and link kept" {
    make_linked_state_root
    run_manifest uninstall
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qF "Would remove: $STATE/runtime" <<<"$output"
    grep -qF "Would keep: $STATE/manifest.config.global.yaml" <<<"$output"
    grep -qF "Would keep: $STATE (a symbolic link to " <<<"$output"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    assert_runtime_gone
    assert_state_kept
    [ -L "$STATE" ]
}

@test "F5: uninstall-cli.sh --purge -y empties a symlinked state root and leaves the link and its folder" {
    make_linked_state_root
    run_standalone --purge -y
    echo "$output"
    assert_standalone_succeeded
    [ -L "$STATE" ]
    [ -d "$SCRATCH/dotfiles/manifest-cli" ]
    [ -z "$(ls -A "$SCRATCH/dotfiles/manifest-cli")" ]
}

# --- F6: install-cli.sh, the legacy cleanups ------------------------------------

# Call after sourcing install-cli.sh at the test's own level.
stub_installer() {
    cleanup_environment_variables() { :; }
    # The real legacy location is outside the sandbox; aim it at a scratch
    # folder, and let the privileged remove run unprivileged.
    LEGACY="$SCRATCH/legacy-location"
    manifest_install_paths_legacy_install_dir() { echo "$LEGACY"; }
    sudo() { "$@"; }
}

@test "F6: cleanup_legacy_installation leaves a stray-named path the state folder's repository tracks" {
    make_state_root
    mkdir -p "$STATE/docs" "$STATE/modules/core"
    printf 'mine\n' > "$STATE/docs/my-notes.md"
    : > "$STATE/modules/core/manifest-core.sh"
    git -C "$STATE" init -q
    git -C "$STATE" add docs/my-notes.md
    git -C "$STATE" -c user.email=t@example.com -c user.name=t commit -q -m notes
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    stub_installer
    run cleanup_legacy_installation
    echo "$output"
    [ "$status" -eq 0 ]
    [ -f "$STATE/docs/my-notes.md" ]
    grep -qF "Left $STATE/docs in place: it is tracked by git" <<<"$output"
    # Positive control: the untracked stray payload still went.
    [ ! -e "$STATE/modules" ]
}

@test "F6: cleanup_legacy_locations leaves a legacy location that holds a .git, and removes one that does not" {
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    stub_installer
    mkdir -p "$LEGACY/.git" "$LEGACY/src"
    printf 'mine\n' > "$LEGACY/src/work.txt"
    run cleanup_legacy_locations
    echo "$output"
    [ -f "$LEGACY/src/work.txt" ]
    grep -qF "Left $LEGACY in place: it holds a .git" <<<"$output"
    # Positive control: the same folder without the .git is an old install.
    rm -rf "$LEGACY/.git"
    run cleanup_legacy_locations
    echo "$output"
    [ ! -e "$LEGACY" ]
}

@test "F6: cleanup_homebrew_install leaves a legacy location that holds a .git, and removes one that does not" {
    make_state_root
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    stub_installer
    mkdir -p "$LEGACY/.git" "$LEGACY/src"
    printf 'mine\n' > "$LEGACY/src/work.txt"
    run cleanup_homebrew_install
    echo "$output"
    [ "$status" -eq 0 ]
    [ -f "$LEGACY/src/work.txt" ]
    grep -qF "Left $LEGACY in place: it holds a .git" <<<"$output"
    rm -rf "$LEGACY/.git"
    run cleanup_homebrew_install
    echo "$output"
    [ ! -e "$LEGACY" ]
}

# --- F7: ide/ is installer output ----------------------------------------------

@test "F7: uninstall removes the installer-written ide folder with the runtime" {
    make_state_root
    mkdir -p "$STATE/ide"
    printf 'Manifest CLI is installed\n' > "$STATE/ide/commands.md"
    run_manifest uninstall
    echo "$output"
    grep -qF "Would remove: $STATE/ide (installed runtime)" <<<"$output"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$STATE/ide" ]
    assert_state_kept
}

@test "F7: install-cli.sh cleanup_homebrew_install does not take ide alone for a manual install" {
    make_state_root
    rm -rf "$STATE/runtime" "$STATE/current" "$HOME/.local/bin/manifest"
    mkdir -p "$STATE/ide"
    printf 'catalog\n' > "$STATE/ide/commands.md"
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/install-cli.sh"
    stub_installer
    cleanup_environment_variables() { echo "profiles touched"; }
    run cleanup_homebrew_install
    echo "$output"
    [ "$status" -eq 0 ]
    [ -f "$STATE/ide/commands.md" ]
    assert_state_kept
    refute grep -qF "Cleaning up previous manual installation" <<<"$output"
    refute grep -qF "profiles touched" <<<"$output"
}
