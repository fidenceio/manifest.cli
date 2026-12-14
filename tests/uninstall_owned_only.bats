#!/usr/bin/env bats
# bats file_tags=smoke
#
# TRACKER §3, the uninstall remainders (i) to (vi), and the shared-folder
# instance found while closing them. Each was reproduced on the released tree
# before it was fixed: both uninstall paths removed what was not Manifest's,
# with exit 0.
#
#   (i)   a folder a plugin declares as its data was removed by default, and a
#         declaration could name any folder under the home folder
#   (ii)  a directory the run refused still vouched for a `manifest` inside it
#   (iii) uninstall-cli.sh without its module called guards it did not have
#   (iv)  a file named manifest.config.global.yaml was proof of an install
#   (v)   a working copy under another version-control system, or one whose
#         git directory is kept elsewhere, was taken for an install
#   (vi)  install-cli.sh staged a runtime under a custom
#         MANIFEST_CLI_INSTALL_LOCATION and linked the one in the state root
#   new   a directory named by a variable was removed whole, with whatever
#         else was in it

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/work"
    export HOME
    unset MANIFEST_CLI_INSTALL_DIR MANIFEST_CLI_INSTALL_LOCATION MANIFEST_CLI_CLOUD_DIR
    STATE="$HOME/.manifest-cli"
    PATHS_MODULE="$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

# A §5.7 install in the state root, with the user's configuration beside it.
make_state_root() {
    mkdir -p "$STATE/runtime/v1.0.0/modules/core"
    printf '# runtime\n' > "$STATE/runtime/v1.0.0/modules/core/manifest-core.sh"
    ln -s runtime/v1.0.0 "$STATE/current"
    printf 'schema_version: 1\n' > "$STATE/manifest.config.global.yaml"
}

# $1 = folder a plugin declares, written as the declaration's own text.
declare_plugin_data() {
    mkdir -p "$HOME/.manifest-cloud/cli-plugins/cloud"
    printf '%s\n' "$1" > "$HOME/.manifest-cloud/cli-plugins/cloud/agent.data-dirs"
    DECLARED_IN="$HOME/.manifest-cloud/cli-plugins/cloud/agent.data-dirs"
}

flat_payload() {
    mkdir -p "$1/modules/core"
    printf '# core\n' > "$1/modules/core/manifest-core.sh"
}

run_manifest() {
    cd "$SCRATCH/work"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" "$@"
}

# The standalone looks for Homebrew and for any `manifest` on PATH, and sweeps
# $TMPDIR/manifest-cli. Give it a PATH holding git and the base system, and a
# TMPDIR of its own. $STANDALONE_PATH_FIRST, when set, goes ahead of them, and
# $STANDALONE_SCRIPT replaces the script in the checkout.
run_standalone() {
    mkdir -p "$SCRATCH/bin" "$SCRATCH/tmp"
    ln -sf "$(command -v git)" "$SCRATCH/bin/git"
    cd "$SCRATCH/work"
    run env PATH="${STANDALONE_PATH_FIRST:+$STANDALONE_PATH_FIRST:}$SCRATCH/bin:/usr/bin:/bin" TMPDIR="$SCRATCH/tmp" \
        "$BASH" "${STANDALONE_SCRIPT:-$TEST_REPO_ROOT/uninstall-cli.sh}" "$@"
}

# The standalone also sweeps the fixed /tmp/manifest-cli, which another test
# may have left behind where /tmp is shared; the sandbox guard refuses it and
# the run exits 1. Accept that one cause and no other.
assert_standalone_succeeded() {
    [ "$status" -eq 0 ] && return 0
    [ "$status" -eq 1 ] && [ -e /tmp/manifest-cli ] || return 1
    grep -qF "refusing destructive rm on '/tmp/manifest-cli'" <<<"$output" || return 1
    ! grep -E "Refused|REFUSE|refusing|Could not|Still present" <<<"$output" | grep -vqF "/tmp/manifest-cli"
}

# =============================================================================
# (i) What a plugin declares as its data is the user's state
# =============================================================================

@test "(i) manifest uninstall -y keeps a folder a plugin declares as its data" {
    make_state_root
    mkdir -p "$HOME/Documents"; echo thesis > "$HOME/Documents/thesis.txt"
    declare_plugin_data '$HOME/Documents'
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/Documents/thesis.txt")" = "thesis" ]
    grep -qF "Kept $HOME/Documents (plugin data declared in $DECLARED_IN" <<<"$output"
    [ ! -e "$STATE/runtime" ]          # positive control: the uninstall ran
}

@test "(i) uninstall-cli.sh -y keeps a folder a plugin declares as its data" {
    make_state_root
    mkdir -p "$HOME/Documents"; echo thesis > "$HOME/Documents/thesis.txt"
    declare_plugin_data '$HOME/Documents'
    run_standalone -y
    echo "$output"
    assert_standalone_succeeded
    [ "$(cat "$HOME/Documents/thesis.txt")" = "thesis" ]
    grep -qF "Kept $HOME/Documents (plugin data declared in $DECLARED_IN" <<<"$output"
    [ ! -e "$STATE/runtime" ]
}

@test "(i) both previews name the declared folder as kept, and under --purge as removed with the file that declares it" {
    make_state_root
    mkdir -p "$HOME/.manifest-agent"
    declare_plugin_data '$HOME/.manifest-agent'
    run_manifest uninstall
    [ "$status" -eq 0 ]
    grep -qF "Would keep: $HOME/.manifest-agent (plugin data declared in $DECLARED_IN; removed only with --purge)" <<<"$output"
    refute grep -qF "Would remove data directory" <<<"$output"
    run_manifest uninstall --purge
    [ "$status" -eq 0 ]
    grep -qF "Would remove: $HOME/.manifest-agent (plugin data declared in $DECLARED_IN (--purge))" <<<"$output"
    run_standalone
    grep -qE "keep: +$HOME/.manifest-agent \(plugin data declared in" <<<"$output"
    run_standalone --purge
    grep -qE "remove: +$HOME/.manifest-agent \(plugin data declared in" <<<"$output"
    [ -d "$HOME/.manifest-agent" ]     # four previews wrote nothing
}

@test "(i) positive control: --purge -y removes a declared folder inside the home folder, on both paths" {
    make_state_root
    mkdir -p "$HOME/.manifest-agent"; echo x > "$HOME/.manifest-agent/x"
    declare_plugin_data '$HOME/.manifest-agent'
    run_manifest uninstall --purge --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.manifest-agent" ]

    make_state_root
    mkdir -p "$HOME/.manifest-agent"; echo x > "$HOME/.manifest-agent/x"
    run_standalone --purge -y
    echo "$output"
    assert_standalone_succeeded
    [ ! -e "$HOME/.manifest-agent" ]
}

@test "(i) --purge refuses a declared path that leaves the home folder through a link" {
    make_state_root
    mkdir -p "$SCRATCH/outside/data"; echo theirs > "$SCRATCH/outside/data/keep.txt"
    ln -s "$SCRATCH/outside" "$HOME/link"
    declare_plugin_data '$HOME/link/data'
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    run manifest_install_paths_uninstall_state_plan true
    grep -qE "^refuse"$'\t'"$HOME/link/data"$'\t'".*not inside your home folder" <<<"$output"
    refute grep -qE "^remove"$'\t'"$HOME/link/data"$'\t' <<<"$output"

    run_manifest uninstall --purge --force -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$SCRATCH/outside/data/keep.txt")" = "theirs" ]
    grep -qF "Refused $HOME/link/data" <<<"$output"
}

@test "(i) --purge refuses a declared folder that git tracks, and one that holds the state folder" {
    # The state folder lives in a vault the plugin then claims.
    mkdir -p "$HOME/vault/state/runtime/v1.0.0/modules/core"
    printf '# runtime\n' > "$HOME/vault/state/runtime/v1.0.0/modules/core/manifest-core.sh"
    ln -s vault/state "$STATE"
    mkdir -p "$HOME/dotfiles/data"; echo tracked > "$HOME/dotfiles/data/f"
    git init -q "$HOME/dotfiles"
    git -C "$HOME/dotfiles" add -A
    git -C "$HOME/dotfiles" -c user.email=t@example.invalid -c user.name=t commit -qm init
    mkdir -p "$HOME/.manifest-cloud/cli-plugins/cloud"
    printf '%s\n' '$HOME/vault' '$HOME/dotfiles/data' > "$HOME/.manifest-cloud/cli-plugins/cloud/agent.data-dirs"
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    run manifest_install_paths_uninstall_state_plan true
    echo "$output"
    grep -qE "^refuse"$'\t'"$HOME/vault"$'\t'".*but holds $STATE" <<<"$output"
    grep -qE "^refuse"$'\t'"$HOME/dotfiles/data"$'\t'"it is tracked by git" <<<"$output"
    # Without --purge neither is a refusal: both are kept, and git is not asked.
    run manifest_install_paths_uninstall_state_plan false
    grep -qE "^keep"$'\t'"$HOME/vault"$'\t' <<<"$output"
    grep -qE "^keep"$'\t'"$HOME/dotfiles/data"$'\t' <<<"$output"
    refute grep -qE "^refuse" <<<"$output"
}

@test "(i) the removal allow-list admits a plugin's declared folder and no other path" {
    make_state_root
    mkdir -p "$HOME/.manifest-agent" "$HOME/victim"
    declare_plugin_data '$HOME/.manifest-agent'
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    run _manifest_install_paths_uninstall_state_may_remove "$HOME/.manifest-agent" "$STATE"
    [ "$status" -eq 0 ]
    run _manifest_install_paths_uninstall_state_may_remove "$HOME/victim" "$STATE"
    [ "$status" -ne 0 ]
}

# =============================================================================
# (ii) A refused directory vouches for nothing inside it
# =============================================================================

@test "(ii) manifest uninstall leaves an unrelated manifest binary under a directory it refuses" {
    make_state_root
    local foreign="$HOME/notmanifest"
    mkdir -p "$foreign"
    printf '#!/bin/sh\necho unrelated tool\n' > "$foreign/manifest"; chmod +x "$foreign/manifest"
    cd "$SCRATCH/work"
    MANIFEST_CLI_INSTALL_DIR="$foreign" PATH="$foreign:$PATH" \
        run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" uninstall --force -y
    echo "$output"
    [ "$status" -ne 0 ]                # the directory is refused, which is an error
    [ -x "$foreign/manifest" ]
    refute grep -qF "Removing CLI binary: $foreign/manifest" <<<"$output"
    grep -qF "Refusing to remove $foreign" <<<"$output"
}

@test "(ii) uninstall-cli.sh leaves an unrelated manifest binary under a directory it refuses" {
    make_state_root
    # The physical path: the standalone resolves the binary before comparing it,
    # and on macOS a scratch folder under /var is reached through a link.
    local foreign; foreign="$(cd "$HOME" && pwd -P)/notmanifest"
    mkdir -p "$foreign"
    printf '#!/bin/sh\necho unrelated tool\n' > "$foreign/manifest"; chmod +x "$foreign/manifest"
    export MANIFEST_CLI_INSTALL_DIR="$foreign"
    STANDALONE_PATH_FIRST="$foreign" run_standalone -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -x "$foreign/manifest" ]
    refute grep -qF "remove binary:     $foreign/manifest" <<<"$output"
}

@test "(ii) positive control: a binary under a directory that IS an install is still Manifest's, on both paths" {
    # Physical paths, for the reason given in the test above.
    local base; base="$(cd "$SCRATCH" && pwd -P)"
    local owned="$base/old-install"
    flat_payload "$owned"
    mkdir -p "$owned/bin"
    printf '#!/bin/sh\necho no marker here\n' > "$owned/bin/manifest"
    local foreign="$base/notmanifest"
    mkdir -p "$foreign"
    printf '#!/bin/sh\necho no marker here\n' > "$foreign/manifest"
    export MANIFEST_CLI_INSTALL_DIR="$owned" MANIFEST_CLI_INSTALL_LOCATION="$foreign"
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    run _manifest_uninstall_binary_is_owned "$owned/bin/manifest"
    [ "$status" -eq 0 ]
    run _manifest_uninstall_binary_is_owned "$foreign/manifest"
    [ "$status" -ne 0 ]
    set --
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/uninstall-cli.sh" >/dev/null
    run is_owned_binary "$owned/bin/manifest"
    [ "$status" -eq 0 ]
    run is_owned_binary "$foreign/manifest"
    [ "$status" -ne 0 ]
}

# =============================================================================
# (iii) uninstall-cli.sh with no module beside it
# =============================================================================

@test "(iii) uninstall-cli.sh alone, with no modules beside it, removes the command link instead of failing on a missing guard" {
    mkdir -p "$SCRATCH/solo" "$HOME/.local/bin"
    cp "$TEST_REPO_ROOT/uninstall-cli.sh" "$SCRATCH/solo/uninstall-cli.sh"
    printf '#!/usr/bin/env bash\n# Manifest CLI\n' > "$HOME/.local/bin/manifest"
    chmod +x "$HOME/.local/bin/manifest"
    STANDALONE_SCRIPT="$SCRATCH/solo/uninstall-cli.sh" run_standalone -y
    echo "$output"
    refute grep -qF "command not found" <<<"$output"
    assert_standalone_succeeded
    [ ! -e "$HOME/.local/bin/manifest" ]
}

@test "(iii) alone, it still refuses the state folder and keeps a plugin's declared folder" {
    make_state_root
    mkdir -p "$SCRATCH/solo" "$HOME/.manifest-agent"
    cp "$TEST_REPO_ROOT/uninstall-cli.sh" "$SCRATCH/solo/uninstall-cli.sh"
    declare_plugin_data '$HOME/.manifest-agent'
    STANDALONE_SCRIPT="$SCRATCH/solo/uninstall-cli.sh" run_standalone --purge -y
    echo "$output"
    [ "$status" -eq 1 ]
    refute grep -qF "command not found" <<<"$output"
    [ -f "$STATE/manifest.config.global.yaml" ]
    [ -d "$HOME/.manifest-agent" ]
    grep -qF "Refused $STATE" <<<"$output"
}

# The fallback copies exist so the script works alone. A copy that drifts is a
# second rule, so the definitions are compared and not merely both exercised.
@test "(iii) the standalone's three fallback guards are the module's, body for body" {
    mkdir -p "$SCRATCH/solo"
    cp "$TEST_REPO_ROOT/uninstall-cli.sh" "$SCRATCH/solo/uninstall-cli.sh"
    local fn module_def fallback_def
    for fn in manifest_install_paths_assert_destructive_target_safe \
              manifest_install_paths_home_looks_sandboxed \
              manifest_install_paths_assert_destructive_brew_safe; do
        module_def="$("$BASH" -c 'source "$1"; declare -f "$2"' _ "$PATHS_MODULE" "$fn")"
        fallback_def="$("$BASH" -c 'f="$1"; fn="$2"; set --; source "$f" >/dev/null 2>&1; declare -f "$fn"' _ "$SCRATCH/solo/uninstall-cli.sh" "$fn")"
        [ -n "$module_def" ]
        if [ "$module_def" != "$fallback_def" ]; then
            echo "$fn differs between the module and uninstall-cli.sh's fallback"
            diff <(printf '%s\n' "$module_def") <(printf '%s\n' "$fallback_def") || true
            return 1
        fi
    done
}

# =============================================================================
# (iv) A file's name is not an install
# =============================================================================

@test "(iv) a directory whose only evidence is a file named manifest.config.global.yaml is refused, on both paths" {
    make_state_root
    local project="$HOME/projects/thing"
    mkdir -p "$project"
    echo 'x: 1' > "$project/manifest.config.global.yaml"
    echo work > "$project/important.txt"
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    run manifest_install_paths_is_owned_install_dir "$project"
    [ "$status" -ne 0 ]

    export MANIFEST_CLI_INSTALL_DIR="$project"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$project/important.txt")" = "work" ]
    grep -qF "Refusing to remove $project" <<<"$output"

    run_standalone -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$project/important.txt")" = "work" ]
    grep -qF "REFUSE dir:        $project" <<<"$output"
}

# =============================================================================
# (v) A working copy is not an install
# =============================================================================

@test "(v) a payload directory holding any version-control system's entry, or a source tree's dot files, is not an install" {
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    local name dir
    for name in .git .jj .hg .svn .bzr .sl .pijul _darcs .fslckout _FOSSIL_ CVS \
                .gitignore .gitattributes .github; do
        dir="$SCRATCH/wc-$name"
        flat_payload "$dir"
        # Presence control: the same directory is owned until the entry is there.
        run manifest_install_paths_is_owned_install_dir "$dir"
        [ "$status" -eq 0 ]
        mkdir "$dir/$name"
        run manifest_install_paths_is_owned_install_dir "$dir"
        [ "$status" -ne 0 ]
        run manifest_install_paths_install_dir_refusal_reason "$dir"
        [ "$output" = "it holds a $name, so it is a source checkout and not an install" ]
    done
}

@test "(v) a work tree whose git directory is kept elsewhere, and one under jj, survive both uninstall paths" {
    make_state_root
    local wt="$HOME/src/manifest.cli" jj="$HOME/src/jj-copy"
    flat_payload "$wt"
    echo 'node_modules' > "$wt/.gitignore"
    echo "uncommitted work" > "$wt/work.txt"
    git --git-dir="$SCRATCH/gitdir" --work-tree="$wt" init -q
    [ ! -e "$wt/.git" ]                # the shape under test: no .git entry
    flat_payload "$jj"
    mkdir -p "$jj/.jj/repo"
    echo "uncommitted work" > "$jj/work.txt"

    local dir
    for dir in "$wt" "$jj"; do
        export MANIFEST_CLI_INSTALL_DIR="$dir"
        run_manifest uninstall --force -y
        echo "$output"
        [ "$status" -ne 0 ]
        [ "$(cat "$dir/work.txt")" = "uncommitted work" ]
        [ -f "$dir/modules/core/manifest-core.sh" ]
        grep -qF "Refusing to remove $dir" <<<"$output"
        grep -qF "so it is a source checkout and not an install" <<<"$output"
        run_standalone -y
        echo "$output"
        [ "$status" -ne 0 ]
        [ "$(cat "$dir/work.txt")" = "uncommitted work" ]
        [ -f "$dir/modules/core/manifest-core.sh" ]
    done
}

# =============================================================================
# new: a directory named by a variable is emptied, never removed whole
# =============================================================================

make_shared_folder() {
    SHARED="$HOME/tools"
    mkdir -p "$SHARED/runtime/v1.0.0/modules/core" "$SHARED/othertool" "$SHARED/docs"
    printf '# runtime\n' > "$SHARED/runtime/v1.0.0/modules/core/manifest-core.sh"
    echo mine > "$SHARED/othertool/data.txt"
    echo mine > "$SHARED/docs/notes.md"
    export MANIFEST_CLI_INSTALL_DIR="$SHARED"
}

@test "new: manifest uninstall -y removes the runtime from a shared folder and keeps everything else in it" {
    make_state_root
    make_shared_folder
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$SHARED/runtime" ]
    [ "$(cat "$SHARED/othertool/data.txt")" = "mine" ]
    # `docs` is the installer's only beside the flat layout's marker.
    [ "$(cat "$SHARED/docs/notes.md")" = "mine" ]
    grep -qF "Kept $SHARED: it also holds what Manifest did not install (docs, othertool)" <<<"$output"
}

@test "new: uninstall-cli.sh -y does the same, exits 0, and does not report the kept folder as left over" {
    make_state_root
    make_shared_folder
    run_standalone -y
    echo "$output"
    assert_standalone_succeeded
    [ ! -e "$SHARED/runtime" ]
    [ "$(cat "$SHARED/othertool/data.txt")" = "mine" ]
    [ "$(cat "$SHARED/docs/notes.md")" = "mine" ]
    grep -qF "Kept $SHARED: it also holds what Manifest did not install (docs, othertool)" <<<"$output"
    refute grep -qF "Still present: $SHARED" <<<"$output"
}

@test "new: both previews name the entries that go and the folder that stays" {
    make_state_root
    make_shared_folder
    run_manifest uninstall
    [ "$status" -eq 0 ]
    grep -qF "Would remove: $SHARED/runtime (installed runtime)" <<<"$output"
    grep -qF "Would keep: $SHARED (it also holds what Manifest did not install: docs, othertool)" <<<"$output"
    refute grep -qF "Would remove installation directory: $SHARED" <<<"$output"
    run_standalone
    grep -qE "remove: +$SHARED/runtime \(installed runtime\)" <<<"$output"
    grep -qE "keep: +$SHARED \(it also holds what Manifest did not install: docs, othertool\)" <<<"$output"
    refute grep -qF "remove dir:        $SHARED" <<<"$output"
    [ -d "$SHARED/runtime" ]           # previews wrote nothing
}

@test "new: a flat install with a stranger's file in it loses the payload and keeps the file; with nothing else in it the folder goes" {
    # shellcheck disable=SC1090
    source "$TEST_REPO_ROOT/modules/system/manifest-uninstall.sh"
    local mixed="$SCRATCH/flat-mixed" clean="$SCRATCH/flat-clean"
    flat_payload "$mixed"; flat_payload "$clean"
    mkdir -p "$mixed/docs" "$clean/docs"
    echo 69.0.0 > "$mixed/VERSION"
    echo "not ours" > "$mixed/notes.txt"
    run remove_installation_directory "$mixed"
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$mixed/modules" ] && [ ! -e "$mixed/docs" ] && [ ! -e "$mixed/VERSION" ]
    [ "$(cat "$mixed/notes.txt")" = "not ours" ]
    run remove_installation_directory "$clean"
    [ "$status" -eq 0 ]
    [ ! -e "$clean" ]
}

@test "new: a name with a newline in a shared folder is shown, kept, and removes nothing else" {
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    make_shared_folder
    mkdir -p "$SCRATCH/work/victim"
    : > "$SHARED/x"$'\n'"victim"
    cd "$SCRATCH/work"
    run manifest_install_paths_install_dir_apply "$SHARED"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -d "$SCRATCH/work/victim" ]
    [ -e "$SHARED/x"$'\n'"victim" ]
    grep -qF "x?victim" <<<"$output"
}

# =============================================================================
# (vi) install-cli.sh and a custom install location
# =============================================================================

# The harness tests/install_cli_e2e.bats uses: real git/yq/bash/timeout, a
# docker that answers, and no brew, so the source-install branch runs.
setup_installer_tools() {
    command -v yq >/dev/null 2>&1 || skip "yq not installed on host"
    mkdir -p "$HOME/.local/bin" "$SCRATCH/tools"
    local tool resolved
    for tool in git yq gtimeout timeout bash curl; do
        resolved="$(PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin command -v "$tool" 2>/dev/null || true)"
        [ -n "$resolved" ] && ln -sf "$resolved" "$SCRATCH/tools/$tool"
    done
    printf '#!/usr/bin/env bash\nexit 0\n' > "$SCRATCH/tools/docker"
    chmod +x "$SCRATCH/tools/docker"
    INSTALLER_PATH="$HOME/.local/bin:$SCRATCH/tools:/usr/bin:/bin"
}

@test "(vi) install-cli.sh refuses a custom MANIFEST_CLI_INSTALL_LOCATION before it writes anything" {
    setup_installer_tools
    cd "$TEST_REPO_ROOT"
    OSTYPE=linux-gnu run env HOME="$HOME" PATH="$INSTALLER_PATH" OSTYPE=linux-gnu \
        MANIFEST_CLI_INSTALL_LOCATION="$HOME/custom" \
        bash "$TEST_REPO_ROOT/install-cli.sh" < /dev/null
    echo "$output"
    [ "$status" -eq 1 ]
    grep -qF "The install location is set to $HOME/custom" <<<"$output"
    grep -qF "Manifest wrote nothing" <<<"$output"
    [ ! -e "$HOME/custom" ]
    [ ! -e "$STATE" ]
    [ ! -e "$HOME/.local/bin/manifest" ]
}

@test "(vi) positive control: the same variable spelling the state folder, trailing slash included, installs" {
    setup_installer_tools
    cd "$TEST_REPO_ROOT"
    OSTYPE=linux-gnu run env HOME="$HOME" PATH="$INSTALLER_PATH" OSTYPE=linux-gnu \
        MANIFEST_CLI_INSTALL_LOCATION="$HOME/.manifest-cli/" \
        bash "$TEST_REPO_ROOT/install-cli.sh" < /dev/null
    if [ "$status" -ne 0 ]; then echo "$output"; fi
    [ "$status" -eq 0 ]
    [ -f "$STATE/current/modules/core/manifest-core.sh" ]
    [ -x "$HOME/.local/bin/manifest" ]
}

# =============================================================================
# Found by the release's review: what the fixes above still let through
# =============================================================================

@test "review: a named directory that is a link into a folder git tracks is refused, on both paths" {
    make_state_root
    local repo="$HOME/proj"
    flat_payload "$repo/vendor/mcli"
    mkdir -p "$repo/vendor/mcli/docs"; echo tracked > "$repo/vendor/mcli/docs/d.md"
    git init -q "$repo"
    git -C "$repo" add -A
    git -C "$repo" -c user.email=t@example.invalid -c user.name=t commit -qm init
    ln -s "$repo/vendor/mcli" "$HOME/mcli-link"
    # Presence control: named directly, the same folder is already refused.
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    run manifest_install_paths_is_owned_install_dir "$repo/vendor/mcli"
    [ "$status" -ne 0 ]
    run manifest_install_paths_is_owned_install_dir "$HOME/mcli-link"
    [ "$status" -ne 0 ]
    run manifest_install_paths_install_dir_refusal_reason "$HOME/mcli-link"
    grep -qF "it is tracked by git" <<<"$output"

    export MANIFEST_CLI_INSTALL_DIR="$HOME/mcli-link"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -z "$(git -C "$repo" status --porcelain)" ]
    run_standalone -y
    echo "$output"
    [ "$status" -ne 0 ]
    [ -z "$(git -C "$repo" status --porcelain)" ]
    [ -f "$repo/vendor/mcli/modules/core/manifest-core.sh" ]
}

@test "review: uninstall-cli.sh alone with --purge refuses the configuration files it cannot check against git" {
    mkdir -p "$SCRATCH/solo" "$HOME/.config/manifest-cli"
    cp "$TEST_REPO_ROOT/uninstall-cli.sh" "$SCRATCH/solo/uninstall-cli.sh"
    echo 'x=1' > "$HOME/.manifestrc"
    echo 'y=1' > "$HOME/.config/manifest-cli/settings"
    git init -q "$HOME"
    git -C "$HOME" add .manifestrc .config
    git -C "$HOME" -c user.email=t@example.invalid -c user.name=t commit -qm dotfiles
    STANDALONE_SCRIPT="$SCRATCH/solo/uninstall-cli.sh" run_standalone --purge -y
    echo "$output"
    [ "$status" -eq 1 ]
    [ -z "$(git -C "$HOME" status --porcelain -- .manifestrc .config)" ]
    grep -qF "Refused $HOME/.manifestrc" <<<"$output"
    grep -qF "Refused $HOME/.config/manifest-cli" <<<"$output"
    # Without --purge the same files are kept, and that is not an error.
    STANDALONE_SCRIPT="$SCRATCH/solo/uninstall-cli.sh" run_standalone -y
    echo "$output"
    assert_standalone_succeeded
    grep -qF "Kept $HOME/.manifestrc" <<<"$output"
}

@test "review: in a named directory a current or current.new that is not the installer's link into runtime/ is kept" {
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    local dir="$SCRATCH/named"
    mkdir -p "$dir/runtime/v1.0.0/modules/core" "$dir/current.new" "$SCRATCH/elsewhere"
    printf '# runtime\n' > "$dir/runtime/v1.0.0/modules/core/manifest-core.sh"
    echo mine > "$dir/current.new/mine.txt"
    echo theirs > "$SCRATCH/elsewhere/f"
    ln -s "$SCRATCH/elsewhere" "$dir/current"
    run manifest_install_paths_install_dir_apply "$dir"
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$dir/runtime" ]
    [ -L "$dir/current" ]
    [ "$(cat "$dir/current.new/mine.txt")" = "mine" ]
    [ "$(cat "$SCRATCH/elsewhere/f")" = "theirs" ]
    grep -qF "Kept $dir: it also holds what Manifest did not install (current, current.new)" <<<"$output"
}

@test "review: positive control - the installer's own current and current.new links go with the runtime, and the directory with them" {
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    local dir="$SCRATCH/named"
    mkdir -p "$dir/runtime/v1.0.0/modules/core" "$dir/runtime/v1.0.1"
    printf '# runtime\n' > "$dir/runtime/v1.0.0/modules/core/manifest-core.sh"
    ln -s runtime/v1.0.0 "$dir/current"
    ln -s "$dir/runtime/v1.0.1" "$dir/current.new"
    run manifest_install_paths_install_dir_apply "$dir"
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$dir" ] && [ ! -L "$dir/current" ]
}

@test "review: manifest uninstall removes the runtime from a named directory with a space in its name" {
    make_state_root
    local dir="$HOME/my tools"
    mkdir -p "$dir/runtime/v1.0.0/modules/core"
    printf '# runtime\n' > "$dir/runtime/v1.0.0/modules/core/manifest-core.sh"
    export MANIFEST_CLI_INSTALL_DIR="$dir"
    run_manifest uninstall --force -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$dir" ]
}

@test "review: the installer's refusal comes before its Docker step, and names every setting that can carry the location" {
    setup_installer_tools
    rm -f "$SCRATCH/tools/docker"
    cd "$TEST_REPO_ROOT"
    OSTYPE=linux-gnu run env HOME="$HOME" PATH="$INSTALLER_PATH" OSTYPE=linux-gnu \
        MANIFEST_CLI_INSTALL_LOCATION="$HOME/custom" \
        bash "$TEST_REPO_ROOT/install-cli.sh" --manual < /dev/null
    echo "$output"
    [ "$status" -eq 1 ]
    grep -qF "The install location is set to $HOME/custom" <<<"$output"
    grep -qF "MANIFEST_CLI_INSTALL_DIR" <<<"$output"
    grep -qF "install.dir" <<<"$output"
    refute grep -qi "docker" <<<"$output"
    [ ! -e "$HOME/custom" ] && [ ! -e "$STATE" ]
}

@test "review: a folder named current that holds modules is not evidence of an install; the installer's link into runtime/ is covered by the runtime" {
    # shellcheck disable=SC1090
    source "$PATHS_MODULE"
    local plain="$SCRATCH/plain-current" linked="$SCRATCH/linked-current"
    mkdir -p "$plain/current/modules/core" "$linked/runtime/v1.0.0/modules/core"
    : > "$plain/current/modules/core/manifest-core.sh"
    echo mine > "$plain/current/notes.txt"
    : > "$linked/runtime/v1.0.0/modules/core/manifest-core.sh"
    ln -s runtime/v1.0.0 "$linked/current"
    run manifest_install_paths_is_owned_install_dir "$plain"
    [ "$status" -ne 0 ]
    run manifest_install_paths_is_owned_install_dir "$linked"
    [ "$status" -eq 0 ]
    # What the check calls an install, the removal empties: the two agree.
    run manifest_install_paths_install_dir_apply "$linked"
    [ "$status" -eq 0 ]
    [ ! -e "$linked" ]
    [ "$(cat "$plain/current/notes.txt")" = "mine" ]
}
