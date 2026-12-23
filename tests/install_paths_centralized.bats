#!/usr/bin/env bats
#
# Lock in the install-paths centralization invariant: install-cli.sh,
# uninstall-cli.sh, and the install/uninstall modules must read every
# canonical filesystem location from modules/system/manifest-install-paths.sh.
# A new caller that hardcodes a path adds a hit to one of these grep
# matches and fails the test, prompting the author to source the paths
# module instead.
#
# Whitelisted exceptions:
#   - manifest-install-paths.sh itself (the source of truth)
#   - uninstall-cli.sh's documented fallback block (used when the modules
#     tree is missing — kept inline by design so the script is usable on
#     broken installs)

bats_require_minimum_version 1.5.0

load 'helpers/setup'

# Count files under the install/uninstall scope that contain a given literal.
# Scope is intentionally narrow: we don't yet attempt to centralize $HOME/.manifest-cli
# uses across runtime modules (manifest-core.sh, manifest-config.sh, etc.) —
# that's separate scope-creep work.
_files_with() {
    local literal="$1"
    grep -lE -- "$literal" \
        "$TEST_REPO_ROOT/install-cli.sh" \
        "$TEST_REPO_ROOT/uninstall-cli.sh" \
        "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh" \
        "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh" \
        2>/dev/null \
        | sort -u
}

@test "global state dir literal appears only in paths module + uninstall-cli.sh fallback" {
    local matches
    matches="$(_files_with '\$HOME/\.manifest-cli')"
    echo "Matches:" >&2
    echo "$matches" >&2
    [ -n "$matches" ]
    grep -q "modules/system/manifest-install-paths.sh$" <<<"$matches"
    # install-cli.sh and uninstall-cli.sh may still reference the literal
    # inside their fallback blocks / comments — capped at 3 total files.
    [ "$(echo "$matches" | wc -l | tr -d ' ')" -le 3 ]
}

@test "user binary literal is centralized (paths module + fallback only)" {
    local matches
    matches="$(_files_with '\$HOME/\.local/bin/manifest')"
    echo "Matches:" >&2
    echo "$matches" >&2
    [ -n "$matches" ]
    grep -q "modules/system/manifest-install-paths.sh$" <<<"$matches"
    # paths module + uninstall-cli.sh fallback
    [ "$(echo "$matches" | wc -l | tr -d ' ')" -le 2 ]
}

@test "legacy install dir literal is centralized (paths module + fallback only)" {
    local matches
    matches="$(_files_with '/usr/local/share/manifest-cli')"
    echo "Matches:" >&2
    echo "$matches" >&2
    [ -n "$matches" ]
    grep -q "modules/system/manifest-install-paths.sh$" <<<"$matches"
    [ "$(echo "$matches" | wc -l | tr -d ' ')" -le 2 ]
}

@test "homebrew formula slug is centralized in paths module" {
    local matches
    matches="$(_files_with 'fidenceio/tap/manifest')"
    echo "Matches:" >&2
    echo "$matches" >&2
    [ -n "$matches" ]
    grep -q "modules/system/manifest-install-paths.sh$" <<<"$matches"
    # Allowed: paths module, install-cli.sh docstring, uninstall-cli.sh fallback +
    # usage banner.
    [ "$(echo "$matches" | wc -l | tr -d ' ')" -le 3 ]
}

@test "homebrew tap slug is centralized in paths module" {
    local matches
    matches="$(_files_with 'fidenceio/tap[^/]')"
    echo "Matches:" >&2
    echo "$matches" >&2
    [ -n "$matches" ]
    grep -q "modules/system/manifest-install-paths.sh$" <<<"$matches"
    [ "$(echo "$matches" | wc -l | tr -d ' ')" -le 3 ]
}

@test "profile-line regex is centralized" {
    # The full canonical regex with the MANIFEST_CLI_ prefix marker.
    local matches
    matches="$(_files_with 'export\[\[:space:\]\]\+MANIFEST_CLI_\[A-Z0-9_\]')"
    echo "Matches:" >&2
    echo "$matches" >&2
    [ -n "$matches" ]
    grep -q "modules/system/manifest-install-paths.sh$" <<<"$matches"
    # paths module + uninstall-cli.sh fallback
    [ "$(echo "$matches" | wc -l | tr -d ' ')" -le 2 ]
}

@test "paths module getters are functions, not exported arrays" {
    # Exported bash arrays don't cross subshells reliably — verify the design
    # contract that all centralizers are stdout-producing functions.
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    declare -F manifest_install_paths_install_dirs >/dev/null
    declare -F manifest_install_paths_binary_candidates >/dev/null
    declare -F manifest_install_paths_config_files >/dev/null
    declare -F manifest_install_paths_plugin_data_dirs >/dev/null
    declare -F manifest_install_paths_cache_dirs >/dev/null
    declare -F manifest_install_paths_shell_profiles >/dev/null
    declare -F manifest_install_paths_profile_line_regex >/dev/null
    declare -F manifest_install_paths_homebrew_formula >/dev/null
    declare -F manifest_install_paths_homebrew_tap >/dev/null
    declare -F manifest_install_paths_user_global_config >/dev/null
    declare -F manifest_install_paths_global_state_dir >/dev/null
    declare -F manifest_install_paths_user_binary >/dev/null
    declare -F manifest_install_paths_user_bin_dir >/dev/null
    declare -F manifest_install_paths_legacy_install_dir >/dev/null

    # And every getter must return a non-empty result for the well-known ones.
    [ -n "$(manifest_install_paths_homebrew_formula)" ]
    [ -n "$(manifest_install_paths_homebrew_tap)" ]
    [ -n "$(manifest_install_paths_global_state_dir)" ]
    [ -n "$(manifest_install_paths_user_global_config)" ]
}

@test "paths module is idempotent under repeated sourcing" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    local before="$_MANIFEST_INSTALL_PATHS_LOADED"
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    local after="$_MANIFEST_INSTALL_PATHS_LOADED"
    [ "$before" = "$after" ]
    [ "$before" = "1" ]
}

# ----- New runtime path helpers (Phase 1 of §5.7) -------------------------

@test "runtime_root resolves under HOME by default" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    unset MANIFEST_CLI_INSTALL_LOCATION
    [ "$(manifest_install_paths_runtime_root)" = "$HOME/.manifest-cli/runtime" ]
}

@test "runtime_root honours MANIFEST_CLI_INSTALL_LOCATION override" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    MANIFEST_CLI_INSTALL_LOCATION="/opt/manifest-cli-alt" \
        run -0 manifest_install_paths_runtime_root
    [ "$output" = "/opt/manifest-cli-alt/runtime" ]
}

@test "current_symlink resolves under HOME by default" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    unset MANIFEST_CLI_INSTALL_LOCATION
    [ "$(manifest_install_paths_current_symlink)" = "$HOME/.manifest-cli/current" ]
}

@test "current_symlink honours MANIFEST_CLI_INSTALL_LOCATION override" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    MANIFEST_CLI_INSTALL_LOCATION="/opt/manifest-cli-alt" \
        run -0 manifest_install_paths_current_symlink
    [ "$output" = "/opt/manifest-cli-alt/current" ]
}

@test "versioned_dir prefixes 'v' when caller omits it" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    unset MANIFEST_CLI_INSTALL_LOCATION
    [ "$(manifest_install_paths_versioned_dir 2.5.0)" = "$HOME/.manifest-cli/runtime/v2.5.0" ]
}

@test "versioned_dir does not double-prefix when caller passes leading v" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    unset MANIFEST_CLI_INSTALL_LOCATION
    [ "$(manifest_install_paths_versioned_dir v2.5.0)" = "$HOME/.manifest-cli/runtime/v2.5.0" ]
}

@test "versioned_dir fails when version is empty" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    run manifest_install_paths_versioned_dir ""
    [ "$status" -ne 0 ]
}

@test "preserved_subdirs lists logs, audit, ide, locks one-per-line" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    local out
    out="$(manifest_install_paths_preserved_subdirs)"
    [ "$(echo "$out" | wc -l | tr -d ' ')" = "4" ]
    grep -qx 'logs' <<<"$out"
    grep -qx 'audit' <<<"$out"
    grep -qx 'ide' <<<"$out"
    grep -qx 'locks' <<<"$out"
}

# ----- Canonical cleanup_profile_entries (Phase 1 of §5.7) ----------------

# Sandbox HOME under BATS_TEST_TMPDIR so the destructive tripwire allows the
# profile rewrite and the test never reaches into the developer's real home.
_setup_seeded_profile_home() {
    SANDBOX_HOME="$BATS_TEST_TMPDIR/sandbox-home"
    mkdir -p "$SANDBOX_HOME"
    HOME="$SANDBOX_HOME"
    cat > "$SANDBOX_HOME/.zshrc" <<'EOF'
# user content above
alias ll='ls -la'
export MANIFEST_CLI_FAKE=oops
export PATH="$HOME/.manifest-cli/bin:$PATH"
# user content below
EOF
}

@test "cleanup_profile_entries removes seeded MANIFEST entry and writes exactly one backup" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    # Restrict scan to the seeded profile only.
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    run -0 manifest_install_paths_cleanup_profile_entries 0 0
    # Seeded MANIFEST line must be gone, unrelated content preserved.
    refute grep -q 'MANIFEST_CLI_FAKE' "$SANDBOX_HOME/.zshrc"
    grep -q "alias ll='ls -la'" "$SANDBOX_HOME/.zshrc"
    # Exactly one backup written for this profile.
    local backups
    backups=$(ls "$SANDBOX_HOME"/.zshrc.manifest-backup-* 2>/dev/null | wc -l | tr -d ' ')
    [ "$backups" = "1" ]
}

# --- §3(g): the profile rewrite lands like every other user-file write --------

@test "cleanup_profile_entries keeps the profile's permission bits (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    chmod 644 "$SANDBOX_HOME/.zshrc"

    run -0 manifest_install_paths_cleanup_profile_entries 0 0
    refute grep -q 'MANIFEST_CLI_FAKE' "$SANDBOX_HOME/.zshrc"
    [ "$(manifest_install_paths_file_mode "$SANDBOX_HOME/.zshrc")" = "644" ]
}

@test "cleanup_profile_entries stages beside the profile, not in the shared scratch dir (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    # A TMPDIR that is a regular file: no scratch directory can be made under
    # it, as root or not. The rewrite must not depend on one.
    : > "$BATS_TEST_TMPDIR/not-a-dir"
    TMPDIR="$BATS_TEST_TMPDIR/not-a-dir" run -0 manifest_install_paths_cleanup_profile_entries 0 0
    refute grep -q 'MANIFEST_CLI_FAKE' "$SANDBOX_HOME/.zshrc"
    grep -q "alias ll='ls -la'" "$SANDBOX_HOME/.zshrc"
    # Nothing staged is left beside it.
    refute ls "$SANDBOX_HOME"/.zshrc.manifest-rewrite.* >/dev/null 2>&1
}

@test "cleanup_profile_entries leaves the profile untouched when the filter fails (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    local before
    before="$(sha256_of "$SANDBOX_HOME/.zshrc")"
    # grep exits 2 on a read or write error. `|| true` used to read that as
    # success, and the partial (here empty) output was renamed over the rc.
    grep() { return 2; }

    run manifest_install_paths_cleanup_profile_entries 0 0
    unset -f grep
    [ "$(sha256_of "$SANDBOX_HOME/.zshrc")" = "$before" ]
    grep -q 'left unchanged' <<<"$output"
    refute ls "$SANDBOX_HOME"/.zshrc.manifest-backup-* >/dev/null 2>&1
}

# The test above now stops at the "anything of ours?" read. This one lets that
# read succeed and fails only the filtering pass, so the refusal after the
# filter is what it exercises.
@test "cleanup_profile_entries leaves the profile untouched when only the filtering pass fails (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    local before
    before="$(sha256_of "$SANDBOX_HOME/.zshrc")"
    grep() {
        if [ "$1" = "-v" ]; then return 2; fi
        command grep "$@"
    }

    run manifest_install_paths_cleanup_profile_entries 0 0
    unset -f grep
    [ "$(sha256_of "$SANDBOX_HOME/.zshrc")" = "$before" ]
    grep -q 'Rewrite of .* failed (grep exit 2) — left unchanged' <<<"$output"
    refute ls "$SANDBOX_HOME"/.zshrc.manifest-backup-* >/dev/null 2>&1
}

@test "cleanup_profile_entries removes the installer's PATH line and keeps the user's own (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    HOME="$SANDBOX_HOME"
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    # Exactly what configure_path in install-cli.sh appends: the directory
    # expanded, $PATH literal.
    local installer_line user_line
    installer_line="export PATH=\"$(manifest_install_paths_user_bin_dir):\$PATH\""
    user_line='export PATH="$HOME/.local/bin:$PATH"'
    {
        printf '%s\n' '# user content'
        printf '%s\n' "$user_line"
        printf '%s\n' 'export PATH="$HOME/.local/bin/pipx:$HOME/.cargo/bin:$PATH"'
        printf '%s\n' "$installer_line"
    } > "$SANDBOX_HOME/.zshrc"

    run -0 manifest_install_paths_cleanup_profile_entries 0 0
    refute grep -qxF -- "$installer_line" "$SANDBOX_HOME/.zshrc"
    grep -qxF -- "$user_line" "$SANDBOX_HOME/.zshrc"
    grep -qxF -- 'export PATH="$HOME/.local/bin/pipx:$HOME/.cargo/bin:$PATH"' "$SANDBOX_HOME/.zshrc"
    grep -qxF -- '# user content' "$SANDBOX_HOME/.zshrc"
}

@test "install-cli.sh's profile cleanup is the module's, not a second copy (TRACKER §3(g))" {
    local body
    body="$(awk '/^cleanup_environment_variables\(\) \{/{s=1} s{print} s&&/^\}/{exit}' "$TEST_REPO_ROOT/install-cli.sh")"
    [ -n "$body" ]
    grep -q 'manifest_install_paths_cleanup_profile_entries' <<<"$body"
    refute grep -q 'grep -v' <<<"$body"
}

# Found by the review of the §3(g) fix. A profile that is a link was replaced
# by a regular file carrying the link's own mode (755 on macOS, 777 on Linux),
# and the line stayed in the file the link points to.
@test "cleanup_profile_entries leaves a profile that is a link alone, and says so (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    mkdir -p "$SANDBOX_HOME/dotfiles"
    mv "$SANDBOX_HOME/.zshrc" "$SANDBOX_HOME/dotfiles/zshrc"
    chmod 644 "$SANDBOX_HOME/dotfiles/zshrc"
    ln -s dotfiles/zshrc "$SANDBOX_HOME/.zshrc"
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    local before; before="$(cat "$SANDBOX_HOME/dotfiles/zshrc")"

    run manifest_install_paths_cleanup_profile_entries 0 0
    [ -L "$SANDBOX_HOME/.zshrc" ]
    [ "$(cat "$SANDBOX_HOME/dotfiles/zshrc")" = "$before" ]
    [ "$(manifest_install_paths_file_mode "$SANDBOX_HOME/dotfiles/zshrc")" = "644" ]
    grep -q "is a link — left unchanged" <<<"$output"
    [ -z "$(find "$SANDBOX_HOME" -maxdepth 1 -name '.zshrc.manifest-*' -print)" ]
}

@test "cleanup_profile_entries does not report a profile with nothing of Manifest's as cleaned (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    SANDBOX_HOME="$BATS_TEST_TMPDIR/sandbox-home"
    mkdir -p "$SANDBOX_HOME"
    HOME="$SANDBOX_HOME"
    # No final newline: grep -v adds one, so the filtered copy differed.
    printf 'alias ll=%s' "'ls -la'" > "$SANDBOX_HOME/.bashrc"
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.bashrc"; }
    local before; before="$(od -c "$SANDBOX_HOME/.bashrc")"

    run manifest_install_paths_cleanup_profile_entries 0 0
    refute grep -q "Cleaned:" <<<"$output"
    [ "$(od -c "$SANDBOX_HOME/.bashrc")" = "$before" ]
    [ -z "$(find "$SANDBOX_HOME" -maxdepth 1 -name '.bashrc.manifest-*' -print)" ]
}

# uninstall-cli.sh runs without the module in a broken or partial checkout, and
# there it builds the pattern itself. That copy kept the broad PATH alternative
# after the module's was narrowed (found by the review of the §3(g) fix).
@test "uninstall-cli.sh's fallback profile pattern is the module's, entry for entry (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    local snippet fallback module
    snippet="$(sed -n '/^    _bin_ere=/,/^    unset _bin_ere/p' "$TEST_REPO_ROOT/uninstall-cli.sh")"
    [ -n "$snippet" ]
    fallback="$(HOME="$BATS_TEST_TMPDIR/home" bash -c "$snippet"$'\n''printf "%s\n" "$PROFILE_LINE_REGEX"')"
    module="$(HOME="$BATS_TEST_TMPDIR/home" manifest_install_paths_profile_line_regex)"
    [ -n "$module" ]
    [ "$fallback" = "$module" ]

    # And what that means for a profile: the installer's line goes, the
    # user's own stays.
    local installer_line="export PATH=\"$BATS_TEST_TMPDIR/home/.local/bin:\$PATH\""
    grep -q -E "$fallback" <<<"$installer_line"
    refute grep -q -E "$fallback" <<<'export PATH="$HOME/.local/bin:$PATH"'
    # No other assignment of the pattern is left in the script's fallback arm.
    [ "$(grep -c 'PROFILE_LINE_REGEX=' "$TEST_REPO_ROOT/uninstall-cli.sh")" -eq 2 ]
}

@test "cleanup_profile_entries refuses to operate outside BATS_TEST_TMPDIR (tripwire armed)" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    # Seed a profile-shaped file OUTSIDE BATS_TEST_TMPDIR.
    local decoy_dir="/tmp/manifest-pathmod-tripwire.$$"
    rm -rf "$decoy_dir" 2>/dev/null || true
    mkdir -p "$decoy_dir"
    local decoy="$decoy_dir/fake-zshrc"
    cat > "$decoy" <<'EOF'
export MANIFEST_CLI_FAKE=oops
alias gs='git status'
EOF
    local original_sum
    original_sum="$(sha256_of "$decoy")"
    manifest_install_paths_shell_profiles() { echo "$decoy"; }
    run manifest_install_paths_cleanup_profile_entries 0 0
    # Tripwire must skip the rewrite; file untouched, no backup written.
    [ -f "$decoy" ]
    [ "$(sha256_of "$decoy")" = "$original_sum" ]
    refute ls "$decoy".manifest-backup-* >/dev/null 2>&1
    rm -rf "$decoy_dir"
}

@test "cleanup_profile_entries with unset_env=1 unsets MANIFEST-prefixed vars in-process" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    export MANIFEST_CLI_TEST_SENTINEL=1
    manifest_install_paths_cleanup_profile_entries 1 1
    [ -z "${MANIFEST_CLI_TEST_SENTINEL:-}" ]
}

@test "cleanup_profile_entries with unset_env=0 leaves MANIFEST-prefixed vars in-process" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    export MANIFEST_CLI_TEST_SENTINEL=1
    manifest_install_paths_cleanup_profile_entries 0 0
    [ "${MANIFEST_CLI_TEST_SENTINEL:-}" = "1" ]
}

# The sweep runs late in `uninstall -y`, after the binary is already gone, and
# the modules loaded around it declare ~70 `readonly MANIFEST_CLI_*` constants
# (`manifest-discovery.sh:20` and friends). `unset` on a readonly returns
# non-zero; under `set -e` that aborted the uninstall between "CLI binary
# removed" and "uninstalled successfully". Measured, not hypothesised: it is
# how an `env | grep`-to-prefix-expansion rewrite failed review (TRACKER §12c).
@test "cleanup_profile_entries survives a readonly MANIFEST_CLI_ constant" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }

    # Two readonlies, because the two filters cover different shapes and a
    # test that only used one would be vacuous against the other. The FIRST
    # draft of this test used only the non-exported form and survived deleting
    # the readonly skip outright — the export filter had already excluded it,
    # so the branch under test never ran.
    readonly MANIFEST_CLI_TEST_RO_LOCAL=5       # the shipped shape: readonly, not exported
    export MANIFEST_CLI_TEST_RO_EXPORT=7
    readonly MANIFEST_CLI_TEST_RO_EXPORT        # declare -rx: reaches the readonly skip

    # PRESENCE CONTROL: an exported sentinel that MUST be gone afterwards. A
    # bare "returned 0" assertion would pass just as well against a sweep that
    # skipped every variable, so the control is what makes the test mean
    # anything — it proves the loop ran and still did its job.
    export MANIFEST_CLI_TEST_SENTINEL=1

    run -0 manifest_install_paths_cleanup_profile_entries 1 1
    refute grep -qi "readonly" <<<"$output"

    manifest_install_paths_cleanup_profile_entries 1 1
    [ -z "${MANIFEST_CLI_TEST_SENTINEL:-}" ]
    [ "${MANIFEST_CLI_TEST_RO_LOCAL:-}" = "5" ]
    [ "${MANIFEST_CLI_TEST_RO_EXPORT:-}" = "7" ]
}

# `env` lists only EXPORTED names, so that was always this sweep's scope. The
# prefix expansion that replaced it sees shell-locals too; keeping the export
# filter is what stops the rewrite from quietly widening what uninstall clears.
@test "cleanup_profile_entries unsets only EXPORTED MANIFEST_CLI_ vars" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }

    MANIFEST_CLI_TEST_SHELL_LOCAL=keep-me      # deliberately not exported
    export MANIFEST_CLI_TEST_SENTINEL=1        # presence control, as above

    manifest_install_paths_cleanup_profile_entries 1 1
    [ -z "${MANIFEST_CLI_TEST_SENTINEL:-}" ]
    [ "${MANIFEST_CLI_TEST_SHELL_LOCAL:-}" = "keep-me" ]
}

@test "cleanup_profile_entries keeps the user's own source lines, and removes one into an install folder (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    cat > "$SANDBOX_HOME/own" <<'LINES'
source ~/dotfiles/manifest-aliases.sh
. "$HOME/work/k8s-manifests/env.sh"
source ~/src/manifest-cli/completions/manifest.bash
source ~/.aliases # see the manifest
source ~/.aliases # replaces ~/.manifest-cli/completions
source ~/.manifest-cli-extras/mine.sh
source ~/dotfiles/.manifest-cli/aliases.sh
source ~/work/opt/manifest-cli/env.sh
LINES
    {
        cat "$SANDBOX_HOME/own"
        printf '%s\n' 'source ~/.manifest-cli/completions/manifest.bash' \
            '. "/usr/local/share/manifest-cli/completions/manifest.bash"' \
            '. "$HOME/.manifest-cli/completions/manifest.bash"' \
            "source $SANDBOX_HOME/.manifest-cli/completions/manifest.bash" \
            'source /opt/manifest-cli/completions/manifest.bash'
    } > "$SANDBOX_HOME/.zshrc"

    run -0 manifest_install_paths_cleanup_profile_entries 0 0
    grep -q "Cleaned:" <<<"$output"
    cmp "$SANDBOX_HOME/own" "$SANDBOX_HOME/.zshrc"
}

# Every Manifest variable is MANIFEST_CLI_*. A name with only the first word of
# that prefix is the user's own, in the profile and in the process.
@test "cleanup_profile_entries clears MANIFEST_CLI_ variables only, digits included (TRACKER §3(g))" {
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
    _setup_seeded_profile_home
    manifest_install_paths_shell_profiles() { echo "$SANDBOX_HOME/.zshrc"; }
    local own="MANIFEST""_PATH"
    printf '%s\n' "export $own=/k8s" 'export MANIFEST_CLI_X2=1' > "$SANDBOX_HOME/.zshrc"
    export "$own=/k8s" MANIFEST_CLI_X2=1

    manifest_install_paths_cleanup_profile_entries 1 1
    [ "$(cat "$SANDBOX_HOME/.zshrc")" = "export $own=/k8s" ]
    [ "${!own:-}" = "/k8s" ]
    [ -z "${MANIFEST_CLI_X2:-}" ]     # control: the sweep ran
}
