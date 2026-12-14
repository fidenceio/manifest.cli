#!/bin/bash

# Manifest Uninstall Module
# Handles complete removal of Manifest CLI installation

# Uninstall module - uses MANIFEST_CLI_PROJECT_ROOT from core module

# Source the install-paths module so this module never hardcodes filesystem
# locations. Required dependency — the module must be present alongside this
# file in any complete checkout.
# shellcheck source=manifest-install-paths.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/manifest-install-paths.sh"

# Check if manifest was installed via Homebrew. Thin alias over the canonical
# provenance predicate (install-paths is sourced above) so this module shares
# the one definition with the installer, doctor reinstall, and self-upgrade.
is_homebrew_installed() {
    manifest_install_paths_is_brew_managed
}

# Function to find all possible installation locations
find_installation_locations() {
    local locations=() location
    while IFS= read -r location; do
        [ -n "$location" ] || continue
        if [ -d "$location" ]; then
            locations+=("$location")
        fi
    done < <(manifest_install_paths_install_dirs)
    printf '%s\n' "${locations[@]}"
}

# Function to find CLI binary locations
_manifest_uninstall_resolve_path() {
    local path="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath "$path" 2>/dev/null && return 0
    fi
    echo "$path"
}

_manifest_uninstall_binary_is_owned() {
    local binary_path="$1"
    [ -f "$binary_path" ] || return 1

    # Fast-path: if the candidate matches one of the canonical install paths
    # (or the configured binary location), trust it without marker grep.
    local candidate
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        if [ "$binary_path" = "$candidate" ]; then
            return 0
        fi
    done < <(manifest_install_paths_binary_candidates)
    local configured_bin="${MANIFEST_CLI_CORE_BINARY_LOCATION:-}/manifest"
    if [ -n "${MANIFEST_CLI_CORE_BINARY_LOCATION:-}" ] && [ "$binary_path" = "$configured_bin" ]; then
        return 0
    fi

    local resolved_binary
    resolved_binary="$(_manifest_uninstall_resolve_path "$binary_path")"

    # Only a directory that is itself Manifest's vouches for what is in it: the
    # state root, or one the ownership check accepts. Every listed directory
    # used to count, so with MANIFEST_CLI_INSTALL_DIR naming a folder the run
    # refused, an unrelated `manifest` inside it was removed (TRACKER §3 (ii)).
    local install_location resolved_location
    while IFS= read -r install_location; do
        [ -n "$install_location" ] || continue
        manifest_install_paths_is_state_root "$install_location" \
            || manifest_install_paths_is_owned_install_dir "$install_location" \
            || continue
        resolved_location="$(_manifest_uninstall_resolve_path "$install_location")"
        case "$resolved_binary" in
            "$resolved_location"/*)
                return 0
                ;;
        esac
    done < <(find_installation_locations)

    # Homebrew/manual wrappers are text scripts with Manifest-specific markers.
    # Avoid deleting unrelated runner/system tools that only share the name.
    grep -a -E 'Manifest CLI|manifest-cli|MANIFEST_CLI' "$binary_path" >/dev/null 2>&1
}

find_cli_binaries() {
    local binaries=() binary
    while IFS= read -r binary; do
        [ -n "$binary" ] || continue
        if _manifest_uninstall_binary_is_owned "$binary"; then
            binaries+=("$binary")
        fi
    done < <(manifest_install_paths_binary_candidates)

    # Include resolved PATH binary when available (e.g., Homebrew /opt/homebrew/bin/manifest)
    local resolved_manifest=""
    resolved_manifest="$(command -v manifest 2>/dev/null || echo "")"
    if [ -n "$resolved_manifest" ] && _manifest_uninstall_binary_is_owned "$resolved_manifest"; then
        local seen=false
        local existing=""
        for existing in "${binaries[@]}"; do
            if [ "$existing" = "$resolved_manifest" ]; then
                seen=true
                break
            fi
        done
        if [ "$seen" = "false" ]; then
            binaries+=("$resolved_manifest")
        fi
    fi
    
    # Return found binaries
    printf '%s\n' "${binaries[@]}"
}

# Shell-completion files (manual + brew + legacy) that currently exist on disk.
# Sweeping these is what makes uninstall remove "everything, brew or manual" —
# the manual completion symlinks in particular were previously left behind.
find_completion_files() {
    local target
    while IFS= read -r target; do
        [ -n "$target" ] || continue
        # -L catches a broken symlink too (manual completions are symlinks whose
        # source tree may already be gone); -e catches regular files / live links.
        if [ -e "$target" ] || [ -L "$target" ]; then echo "$target"; fi
    done < <(manifest_install_paths_completion_targets)
}

_manifest_uninstall_print_artifact_plan() {
    local indent="${1:-  }"
    local purge="${2:-false}"
    local install_locations=($(find_installation_locations))
    local cli_binaries=($(find_cli_binaries))
    local homebrew_installed=false
    if is_homebrew_installed; then
        homebrew_installed=true
    fi

    local profile_regex
    profile_regex="$(manifest_install_paths_profile_line_regex)"

    local found=0
    if [ "$homebrew_installed" = "true" ]; then
        echo "${indent}Would uninstall Homebrew package: $(manifest_install_paths_homebrew_formula)"
        echo "${indent}Would untap Homebrew tap: $(manifest_install_paths_homebrew_tap)"
        found=1
    fi

    local location binary data_dir profile_file action path reason foreign entry
    for location in "${install_locations[@]}"; do
        # The state root is taken entry by entry below, never removed whole.
        # Under any spelling: a trailing slash or a link to it is the same
        # folder, and an exact string compare let those through (steward r1 F1).
        manifest_install_paths_is_state_root "$location" && continue
        # Say in the preview what the apply will do: a directory that is not a
        # Manifest install is refused there, so it is not promised here, and a
        # directory that holds other things too loses only the installer's
        # entries.
        if manifest_install_paths_is_owned_install_dir "$location"; then
            foreign=""
            manifest_install_paths_install_dir_goes_whole "$location" \
                || foreign="$(manifest_install_paths_install_dir_foreign_names "$location")"
            if [ -z "$foreign" ]; then
                echo "${indent}Would remove installation directory: $location"
            else
                while IFS= read -r entry; do
                    [ -n "$entry" ] && echo "${indent}Would remove: $entry (installed runtime)"
                done < <(manifest_install_paths_install_dir_owned_entries "$location")
                echo "${indent}Would keep: $location (it also holds what Manifest did not install: $foreign)"
            fi
        else
            echo "${indent}Would refuse installation directory: $location ($(manifest_install_paths_install_dir_refusal_reason "$location"); left untouched, and the run exits non-zero)"
        fi
        found=1
    done
    for binary in "${cli_binaries[@]}"; do
        echo "${indent}Would remove CLI binary: $binary"
        found=1
    done
    # The runtime in the state root, the user's state beside it, and the
    # configuration files outside it: every path named, kept or removed
    # (FLEET_MANAGER_DESIGN.md rule 1). One plan, shared with uninstall-cli.sh.
    while IFS=$'\t' read -r action path reason; do
        [ -n "$path" ] || continue
        case "$action" in
            remove) echo "${indent}Would remove: $path ($reason)" ;;
            keep)   echo "${indent}Would keep: $path ($reason)" ;;
            refuse) echo "${indent}Would refuse: $path ($reason; left untouched, and the run exits non-zero)" ;;
        esac
        found=1
    done < <(manifest_install_paths_uninstall_state_plan "$purge")
    # Manifest's own scratch and cache. What a plugin declares as its data is
    # in the plan above, kept unless --purge.
    while IFS= read -r data_dir; do
        [ -n "$data_dir" ] || continue
        if [ -d "$data_dir" ]; then
            echo "${indent}Would remove cache directory: $data_dir"
            found=1
        fi
    done < <(manifest_install_paths_cache_dirs)
    while IFS= read -r profile_file; do
        [ -n "$profile_file" ] || continue
        if [ -f "$profile_file" ] && grep -q -E "$profile_regex" "$profile_file"; then
            echo "${indent}Would remove Manifest entries from shell profile: $profile_file"
            found=1
        fi
    done < <(manifest_install_paths_shell_profiles)

    if [ "$found" -eq 0 ]; then
        echo "${indent}No Manifest CLI installation artifacts detected."
    fi
}

preview_uninstall_manifest() {
    local replay_command="${1:-manifest uninstall -y}"
    local purge="${2:-false}"

    if type manifest_execution_preview_header >/dev/null 2>&1; then
        manifest_execution_preview_header "manifest uninstall"
    else
        echo "Preview - no changes written: manifest uninstall"
    fi
    _manifest_uninstall_print_artifact_plan "  " "$purge"
    if type manifest_execution_footer >/dev/null 2>&1; then
        manifest_execution_footer "$replay_command"
    else
        echo ""
        echo "No changes written. Re-run with -y to apply this plan:"
        echo "  $replay_command"
    fi
}

preview_reinstall_manifest() {
    local replay_command="${1:-manifest reinstall -y}"

    if type manifest_execution_preview_header >/dev/null 2>&1; then
        manifest_execution_preview_header "manifest reinstall"
    else
        echo "Preview - no changes written: manifest reinstall"
    fi
    echo "Would run uninstall cleanup phase:"
    _manifest_uninstall_print_artifact_plan "  "
    echo ""
    if command -v brew >/dev/null 2>&1; then
        echo "Would reinstall through Homebrew:"
        echo "  brew tap $(manifest_install_paths_homebrew_tap)"
        echo "  brew reinstall $(manifest_install_paths_homebrew_formula) || brew reinstall manifest"
    else
        echo "Would reinstall through the manual installer if the Manifest Cloud installer module is available."
    fi
    if type manifest_execution_footer >/dev/null 2>&1; then
        manifest_execution_footer "$replay_command"
    else
        echo ""
        echo "No changes written. Re-run with -y to apply this plan:"
        echo "  $replay_command"
    fi
}

# Function to remove installation directory
remove_installation_directory() {
    local install_dir="$1"

    if [ -d "$install_dir" ]; then
        # Ownership before the recursive remove. The list this function is fed
        # includes whatever MANIFEST_CLI_INSTALL_LOCATION / _INSTALL_DIR name,
        # and the guard below only blocks system roots and $HOME itself, so a
        # variable aimed at any other directory reached `rm -rf` (TRACKER §3).
        # A refusal is an error, not a skip: the caller counts it and the run
        # exits non-zero, the same answer uninstall-cli.sh gives.
        if ! manifest_install_paths_is_owned_install_dir "$install_dir"; then
            echo "❌ Refusing to remove $install_dir: not a Manifest CLI install directory ($(manifest_install_paths_install_dir_refusal_reason "$install_dir")). Remove it by hand if you are certain."
            return 1
        fi
        manifest_install_paths_assert_destructive_target_safe "$install_dir" "rm install-dir"
        case $? in
            0) ;;
            3) echo "⚠️  Skipping installation directory $install_dir — sandbox guard; left untouched."; return 3 ;;
            *) return 1 ;;
        esac
        echo "Removing installation directory: $install_dir"
        # A directory a variable named is emptied of the installer's entries
        # and goes only when nothing else is left in it; the legacy location,
        # which the installer made itself, goes whole.
        if ! manifest_install_paths_install_dir_goes_whole "$install_dir"; then
            if manifest_install_paths_install_dir_apply "$install_dir"; then
                if [ -d "$install_dir" ]; then
                    echo "📌 Installation directory kept, with what Manifest did not install: $install_dir"
                else
                    echo "✅ Installation directory removed: $install_dir"
                fi
                return 0
            fi
            echo "❌ Failed to remove installation directory: $install_dir"
            return 1
        fi
        if rm -rf "$install_dir"; then
            echo "✅ Installation directory removed: $install_dir"
            return 0
        else
            echo "❌ Failed to remove installation directory: $install_dir"
            return 1
        fi
    else
        echo "No installation directory found at: $install_dir"
        return 0
    fi
}

# Function to remove CLI binary
remove_cli_binary() {
    local binary_path="$1"

    if [ -f "$binary_path" ]; then
        manifest_install_paths_assert_destructive_target_safe "$binary_path" "rm cli-binary"
        case $? in
            0) ;;
            3) echo "⚠️  Skipping CLI binary $binary_path — sandbox guard; left untouched."; return 3 ;;
            *) return 1 ;;
        esac
        echo "Removing CLI binary: $binary_path"
        if rm -f "$binary_path"; then
            echo "✅ CLI binary removed: $binary_path"
            return 0
        else
            echo "❌ Failed to remove CLI binary: $binary_path"
            return 1
        fi
    else
        echo "No CLI binary found at: $binary_path"
        return 0
    fi
}

# Remove one shell-completion file/symlink. Same sandbox-guard contract as the
# binary/dir removers: rc 3 (guard skip) is propagated, not treated as failure.
remove_completion_file() {
    local target="$1"
    [ -e "$target" ] || [ -L "$target" ] || { echo "No completion file at: $target"; return 0; }
    manifest_install_paths_assert_destructive_target_safe "$target" "rm completion"
    case $? in
        0) ;;
        3) echo "⚠️  Skipping completion $target — sandbox guard; left untouched."; return 3 ;;
        *) return 1 ;;
    esac
    if rm -f "$target"; then
        echo "✅ Completion removed: $target"
        return 0
    fi
    echo "❌ Failed to remove completion: $target"
    return 1
}

# The runtime in the state root, the user's state, the configuration files,
# what plugins declare as their data, and the cache directories. All but the
# last are one shared plan (manifest_install_paths_uninstall_state_plan): the
# runtime goes, the state, configuration and plugin data stay unless $2 is
# "true" (--purge), and nothing git tracks is removed. Returns the number of
# paths refused or not removed, so the caller can exit non-zero.
cleanup_config_files() {
    local skip_confirmations="${1:-false}"
    local purge="${2:-false}"
    local global_yaml
    global_yaml="$(manifest_install_paths_user_global_config)"

    # Under --purge the global configuration goes too, so ask before the state
    # folder is touched: the question used to sit after the removal of the
    # folder holding the file, where `[ -f ]` was already false, so it was
    # never asked (TRACKER §3 (vii)).
    local keep_path=""
    if [ "$purge" = "true" ] && [ -f "$global_yaml" ] && [ "$skip_confirmations" != "true" ]; then
        if type _confirm_global_config_write &>/dev/null; then
            if ! _confirm_global_config_write "delete" "$global_yaml" "uninstall --purge removing user-customized global config"; then
                echo "ℹ️  Preserving global config: $global_yaml"
                keep_path="$global_yaml"
            fi
        fi
    fi

    local problems=0
    manifest_install_paths_uninstall_state_apply "$purge" "$keep_path" || problems=$?

    local cleaned=0 data_dir
    while IFS= read -r data_dir; do
        [ -n "$data_dir" ] || continue
        if [ -d "$data_dir" ]; then
            if ! manifest_install_paths_assert_destructive_target_safe "$data_dir" "rm cache-dir"; then
                continue
            fi
            echo "Removing cache directory: $data_dir"
            if rm -rf "$data_dir"; then
                echo "✅ Cache directory removed: $data_dir"
                ((cleaned+=1))
            else
                echo "❌ Failed to remove cache directory: $data_dir"
            fi
        fi
    done < <(manifest_install_paths_cache_dirs)

    if [ $cleaned -eq 0 ]; then
        echo "No cache directories found to clean up"
    fi
    return "$problems"
}

# Function to clean up environment variables AND shell-profile entries.
# Uninstall runs in its own process so unsetting in-memory MANIFEST_CLI_*
# vars affects nothing user-visible — but stripping any leftover lines from
# shell profiles is real cleanup the user benefits from.
cleanup_environment_variables() {
    echo "🧹 Cleaning up Manifest CLI shell-profile entries..."
    manifest_install_paths_cleanup_profile_entries 1 1
}

# Main uninstall function
uninstall_manifest() {
    local skip_confirmations="${1:-false}"  # true = skip confirmation prompts
    local non_interactive="${2:-false}"    # true = run without user interaction
    local purge="${3:-false}"              # true = remove the user's state too

    echo "Starting Manifest CLI uninstall process..."
    
    # Find all installation locations
    # One entry per line: a path with a space in it is one path. Split on
    # whitespace, a directory named "my tools" became two that did not exist
    # and its runtime was left behind with exit 0.
    local -a install_locations=() cli_binaries=() completion_files=()
    mapfile -t install_locations < <(find_installation_locations)
    mapfile -t cli_binaries < <(find_cli_binaries)
    mapfile -t completion_files < <(find_completion_files)
    local homebrew_installed=false
    if is_homebrew_installed; then
        homebrew_installed=true
    fi

    # Check if anything is installed
    if [ ${#install_locations[@]} -eq 0 ] && [ ${#cli_binaries[@]} -eq 0 ] && [ ${#completion_files[@]} -eq 0 ] && [ "$homebrew_installed" = "false" ]; then
        echo "No Manifest CLI installation found"
        return 0
    fi
    
    # Show what will be removed
    echo "Found the following Manifest CLI artifacts:"
    if [ "$homebrew_installed" = "true" ]; then
        echo "  🍺 Homebrew package: $(manifest_install_paths_homebrew_formula)"
    fi
    local state_dir action path reason
    state_dir="$(manifest_install_paths_global_state_dir)"
    for location in "${install_locations[@]}"; do
        manifest_install_paths_is_state_root "$location" && continue
        echo "  📁 $location"
    done
    while IFS=$'\t' read -r action path reason; do
        [ -n "$path" ] || continue
        case "$action" in
            remove) echo "  🗑  $path ($reason)" ;;
            keep)   echo "  📌 $path (kept: $reason)" ;;
            refuse) echo "  ⛔ $path (refused: $reason)" ;;
        esac
    done < <(manifest_install_paths_uninstall_state_plan "$purge")
    for binary in "${cli_binaries[@]}"; do
        echo "  🔧 $binary"
    done
    for completion in "${completion_files[@]}"; do
        echo "  🧩 $completion (shell completion)"
    done

    # Interactive confirmation unless forced
    if [ "$non_interactive" != "true" ] && [ "$skip_confirmations" != "true" ]; then
        echo ""
        read -p "Are you sure you want to uninstall Manifest CLI? (y/N): " -n 1 -r
        echo ""
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "Uninstall cancelled"
            return 0
        fi
    fi
    
    local errors=0

    # Uninstall via Homebrew if that's how it was installed
    if [ "$homebrew_installed" = "true" ]; then
        if ! manifest_install_paths_assert_destructive_brew_safe "brew uninstall manifest"; then
            # Protective skip, not a failure: the guard refused because HOME looks
            # sandboxed / we're under bats, so the global Homebrew install was left
            # untouched on purpose. Do NOT count this as an uninstall error.
            echo "⚠️  Skipping Homebrew uninstall — sandbox guard refused it; system Homebrew install left untouched."
        else
            local brew_formula brew_tap
            brew_formula="$(manifest_install_paths_homebrew_formula)"
            brew_tap="$(manifest_install_paths_homebrew_tap)"
            echo "🍺 Homebrew installation detected — uninstalling via Homebrew..."
            if brew uninstall "$brew_formula" 2>/dev/null || brew uninstall manifest 2>/dev/null; then
                echo "✅ Homebrew package removed"
            else
                echo "⚠️  brew uninstall failed"
                ((errors+=1))
            fi
            if brew untap "$brew_tap" 2>/dev/null; then
                echo "✅ Homebrew tap removed"
            else
                echo "⚠️  brew untap failed (may already be untapped)"
            fi
        fi
    fi

    # Remove installation directories. A sandbox-skip (rc 3) is the guard
    # deliberately leaving a real-system path alone — not an uninstall failure.
    # `|| _rc=$?` keeps this set -e-safe while still capturing the code.
    local _rc
    for location in "${install_locations[@]}"; do
        # The state root is taken entry by entry in cleanup_config_files.
        manifest_install_paths_is_state_root "$location" && continue
        _rc=0; remove_installation_directory "$location" || _rc=$?
        if [ "$_rc" -ne 0 ] && [ "$_rc" -ne 3 ]; then ((errors+=1)); fi
    done

    # Remove CLI binaries (same sandbox-skip handling).
    for binary in "${cli_binaries[@]}"; do
        _rc=0; remove_cli_binary "$binary" || _rc=$?
        if [ "$_rc" -ne 0 ] && [ "$_rc" -ne 3 ]; then ((errors+=1)); fi
    done

    # Remove shell-completion files (manual + brew + legacy), same handling — so
    # an uninstall leaves no completion symlinks behind on either channel.
    for completion in "${completion_files[@]}"; do
        _rc=0; remove_completion_file "$completion" || _rc=$?
        if [ "$_rc" -ne 0 ] && [ "$_rc" -ne 3 ]; then ((errors+=1)); fi
    done
    
    # The runtime in the state root, the user's state, configuration and caches.
    # Every refusal or failed removal counts as an error.
    _rc=0; cleanup_config_files "$skip_confirmations" "$purge" || _rc=$?
    errors=$((errors + _rc))
    
    # Clean up environment variables
    cleanup_environment_variables
    
    # Summary
    if [ $errors -eq 0 ]; then
        echo "✅ Manifest CLI uninstalled successfully"
        if [ "$purge" != "true" ] && [ -d "$state_dir" ]; then
            echo "📌 Your configuration and state were kept in $state_dir (listed above); --purge removes them."
        fi
        echo ""
        echo "💡 Environment variables and shell profile entries have been cleaned up"
        echo "   You may need to restart your terminal or run 'source ~/.zshrc' (or equivalent)"
        return 0
    else
        echo "❌ Uninstall completed with $errors errors"
        return 1
    fi
}

# Main function for command-line usage
main() {
    case "${1:-help}" in
        "uninstall")
            local skip_confirmations="${2:-false}"
            uninstall_manifest "$skip_confirmations" "false"
            ;;
        "force")
            uninstall_manifest "true" "true"
            ;;
        "help"|"--help")
            echo "Manifest Uninstall Module"
            echo "========================"
            echo ""
            echo "Usage: $0 [command] [options]"
            echo ""
            echo "Commands:"
            echo "  uninstall [--force]  - Uninstall Manifest CLI (interactive)"
            echo "  force               - Force uninstall without confirmation"
            echo "  help                - Show this help"
            echo ""
            echo "Options:"
            echo "  --force             - Skip confirmation prompts"
            echo ""
            echo "Examples:"
            echo "  $0 uninstall        # Interactive uninstall"
            echo "  $0 uninstall --force # Force uninstall"
            echo "  $0 force            # Force uninstall (short form)"
            ;;
        *)
            show_usage_error "$1"
            ;;
    esac
}

# If script is being executed directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
