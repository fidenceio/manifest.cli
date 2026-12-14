#!/usr/bin/env bats
#
# manifest_install_paths_plugin_data_dirs contract:
#   - scans ${MANIFEST_CLI_CLOUD_DIR:-$HOME/.manifest-cloud}/cli-plugins/ for
#     *.data-dirs files
#   - emits one path per line; literal $HOME is the only allowed substitution
#   - silently drops comments, blank lines, paths that are not written under
#     $HOME/, and paths with a tab or a . or .. component
#   - is a list of the user's state, not of what uninstall removes: the
#     uninstall plan keeps each one unless --purge, and under --purge checks
#     where it really resolves (tests/uninstall_owned_only.bats)

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    export HOME="$SCRATCH/home"
    export MANIFEST_CLI_CLOUD_DIR="$SCRATCH/cloud"
    mkdir -p "$HOME"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/system/manifest-install-paths.sh"
}

_write_manifest() {
    local rel="$1"; shift
    local path="$MANIFEST_CLI_CLOUD_DIR/cli-plugins/$rel"
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$@" > "$path"
}

@test "returns nothing when no plugins dir exists" {
    rm -rf "$MANIFEST_CLI_CLOUD_DIR"
    run manifest_install_paths_plugin_data_dirs
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "returns nothing when plugins dir exists but has no .data-dirs files" {
    mkdir -p "$MANIFEST_CLI_CLOUD_DIR/cli-plugins/cloud"
    echo 'plugin code' > "$MANIFEST_CLI_CLOUD_DIR/cli-plugins/cloud/some-plugin.sh"
    run manifest_install_paths_plugin_data_dirs
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "emits a declared absolute-under-HOME path" {
    _write_manifest "cloud/agent.data-dirs" '$HOME/.manifest-agent'
    run manifest_install_paths_plugin_data_dirs
    [ "$status" -eq 0 ]
    [ "$output" = "$HOME/.manifest-agent" ]
}

@test "expands literal \$HOME substitution" {
    _write_manifest "cloud/x.data-dirs" '$HOME/.foo'
    run manifest_install_paths_plugin_data_dirs
    [ "$output" = "$HOME/.foo" ]
}

@test "ignores '#' line comments and trailing inline comments" {
    _write_manifest "cloud/x.data-dirs" \
        '# header comment' \
        '$HOME/.foo  # inline reason' \
        '   # indented comment' \
        '$HOME/.bar'
    run manifest_install_paths_plugin_data_dirs
    [ "${lines[0]}" = "$HOME/.foo" ]
    [ "${lines[1]}" = "$HOME/.bar" ]
    [ "${#lines[@]}" -eq 2 ]
}

@test "ignores blank and whitespace-only lines" {
    _write_manifest "cloud/x.data-dirs" \
        '' \
        '   ' \
        '$HOME/.foo' \
        ''
    run manifest_install_paths_plugin_data_dirs
    [ "${#lines[@]}" -eq 1 ]
    [ "${lines[0]}" = "$HOME/.foo" ]
}

@test "drops paths that don't resolve under \$HOME/" {
    _write_manifest "cloud/x.data-dirs" \
        '/etc' \
        '/tmp/bad' \
        '$HOME/.ok'
    run manifest_install_paths_plugin_data_dirs
    [ "${#lines[@]}" -eq 1 ]
    [ "${lines[0]}" = "$HOME/.ok" ]
}

@test "drops bare \$HOME (no trailing slash) — must be a subpath" {
    _write_manifest "cloud/x.data-dirs" '$HOME'
    run manifest_install_paths_plugin_data_dirs
    [ -z "$output" ]
}

@test "unions paths across multiple plugins" {
    _write_manifest "cloud/a.data-dirs" '$HOME/.a'
    _write_manifest "workflow/b.data-dirs" '$HOME/.b'
    run manifest_install_paths_plugin_data_dirs
    [ "${#lines[@]}" -eq 2 ]
    # find | sort orders by path, so workflow comes after cloud alphabetically
    grep -qx "$HOME/.a" <<<"$output"
    grep -qx "$HOME/.b" <<<"$output"
}

# `$HOME/../other` begins with "$HOME/", so the prefix test alone passed a
# path outside the home folder (TRACKER §3 (i)).
@test "drops a path with a .. or . component, wherever it sits" {
    _write_manifest "cloud/x.data-dirs" \
        '$HOME/../outside' \
        '$HOME/a/../../outside' \
        '$HOME/a/..' \
        '$HOME/./a' \
        '$HOME/a/.' \
        '$HOME/.ok' \
        '$HOME/..hidden-but-fine'
    run manifest_install_paths_plugin_data_dirs
    [ "${#lines[@]}" -eq 2 ]
    [ "${lines[0]}" = "$HOME/.ok" ]
    [ "${lines[1]}" = "$HOME/..hidden-but-fine" ]
}

@test "drops a path holding a tab, which the uninstall plan's lines cannot carry" {
    _write_manifest "cloud/x.data-dirs" "\$HOME/a"$'\t'"b" '$HOME/.ok'
    run manifest_install_paths_plugin_data_dirs
    [ "${#lines[@]}" -eq 1 ]
    [ "${lines[0]}" = "$HOME/.ok" ]
}

# Nothing sweeps plugin data: the cache list is Manifest's own scratch, and
# uninstall decides plugin data in its state plan (kept unless --purge).
@test "no list mixes plugin data with the cache directories" {
    _write_manifest "cloud/agent.data-dirs" '$HOME/.manifest-agent'
    refute declare -F manifest_install_paths_data_dirs
    run manifest_install_paths_cache_dirs
    [ "$status" -eq 0 ]
    refute grep -qx "$HOME/.manifest-agent" <<<"$output"
}
