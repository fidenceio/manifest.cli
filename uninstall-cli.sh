#!/bin/bash
# Manifest CLI uninstaller (standalone, self-contained).
#
# Removes every known Manifest CLI artifact regardless of how it was
# installed: Homebrew, install-cli.sh, manual copy, or a half-broken
# install that never finished. Does not depend on a working `manifest`
# binary or sourceable internal module.
#
# Preview by default. Use -y to apply.
#
# Run from the repo root:  ./uninstall-cli.sh
# Or directly:             bash uninstall-cli.sh -y

# =============================================================================
# Configuration & Constants
# =============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

print_status()  { echo -e "${BLUE}[INFO]${NC} $1"; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; }
print_header()  { echo -e "${BOLD}${CYAN}$1${NC}"; }

APPLY=0
# --purge: remove the user's state and configuration too. Without it the
# runtime goes and ~/.manifest-cli keeps the global configuration, audit log,
# trust records and rate-limit state (FLEET_MANAGER_DESIGN.md, rule 1).
PURGE=false
# Paths the state plan refused (tracked by git, or git could not say). Like a
# refused install directory, a refusal makes the run exit non-zero.
REFUSED_STATE_PATHS=0

# Count of directories apply_plan refused because they carry no evidence of
# being a Manifest CLI install (see is_owned_install_dir). A refusal is not a
# "nothing to do" — main() exits non-zero when this is non-empty so the run
# cannot look clean while an env-var-derived target was left standing.
REFUSED_INSTALL_DIRS=0
# Directories named by a variable that were emptied of the installer's entries
# and kept because something else is in them. They are meant to remain.
KEPT_INSTALL_DIRS=()

usage() {
    cat <<EOF
Usage: ./uninstall-cli.sh [--dry-run | -y | --yes] [--purge] [-h | --help]

Removes Manifest CLI from the system. Works for Homebrew installs,
install-cli.sh installs, manual copies, and partial or broken installs.
Self-contained: does not require a working \`manifest\` binary.

Your configuration and state are kept: the global configuration, audit log,
trust records and rate-limit state in ~/.manifest-cli, and the config files
below. --purge removes them too. A path git reports as tracked is never removed.

Run on its own, without modules/ beside it, this script cannot tell the
installed CLI from your state or ask git what it tracks. It then removes the
command and the caches only: ~/.manifest-cli is refused, plugin data is left
alone, and the config files are kept, or refused under --purge.

Options:
  --dry-run     Preview what would be removed and kept (default).
  -y, --yes     Apply the plan.
  --purge       Remove your configuration and state as well.
  -h, --help    Show this help.

Artifacts considered:
  - Homebrew package fidenceio/tap/manifest and the fidenceio/tap tap
  - ~/.manifest-cli: the runtime (runtime/, current, and the flat payload
              of older installs) is removed; everything else is kept unless
              --purge
  - Install dirs: /usr/local/share/manifest-cli, plus any
              MANIFEST_CLI_INSTALL_DIR / MANIFEST_CLI_INSTALL_LOCATION
              override — an override is touched only if it actually contains
              a Manifest CLI payload and is not a source checkout; otherwise
              it is refused, named, and the run exits non-zero. Only the
              installer's own entries are removed from it; anything else in
              it is kept, and so is the directory
  - Binaries: ~/.local/bin/manifest, /usr/local/bin/manifest,
              /opt/manifest-cli/bin/manifest, and any \`manifest\` on PATH
              that carries Manifest CLI markers
  - Config (kept unless --purge): ~/.manifestrc, ~/.manifest-cli.conf,
              ~/.config/manifest-cli
  - Cache: \$TMPDIR/manifest-cli, /tmp/manifest-cli
  - Plugin data (kept unless --purge): dirs declared in <plugin>.data-dirs
          files under ~/.manifest-cloud/cli-plugins/. Under --purge a declared
          path that leaves your home folder or that git tracks is refused
  - Shell completions: manual (~/.local/share, ~/.zsh) and Homebrew bash/zsh targets
  - Shell-profile entries: MANIFEST_CLI_* exports, manifest-cli PATH adds, and
    source/. lines that name a file inside a Manifest install folder, in
    zsh/bash/profile rc files
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)  APPLY=0 ;;
        -y|--yes)   APPLY=1 ;;
        --purge)    PURGE=true ;;
        -h|--help)  usage; exit 0 ;;
        *)          print_error "Unknown option: $1"; echo ""; usage; exit 2 ;;
    esac
    shift
done

# Source the canonical install-paths module. uninstall-cli.sh must stay usable
# when the modules tree is missing (broken/partial checkout), so we fall back
# to inline constants when the source fails. KEEP IN SYNC with
# modules/system/manifest-install-paths.sh.
_UNINSTALL_CLI_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_UNINSTALL_CLI_PATHS_MOD="$_UNINSTALL_CLI_SCRIPT_DIR/modules/system/manifest-install-paths.sh"
if [ -f "$_UNINSTALL_CLI_PATHS_MOD" ]; then
    # shellcheck source=modules/system/manifest-install-paths.sh
    source "$_UNINSTALL_CLI_PATHS_MOD"
    INSTALL_DIRS=()
    BINARY_CANDIDATES=()
    CONFIG_PATHS=()
    DATA_DIRS=()
    SHELL_PROFILES=()
    while IFS= read -r _p; do [ -n "$_p" ] && INSTALL_DIRS+=("$_p"); done < <(manifest_install_paths_install_dirs)
    # The two locations the installer itself writes. Everything else that
    # manifest_install_paths_install_dirs yields came from
    # MANIFEST_CLI_INSTALL_LOCATION / MANIFEST_CLI_INSTALL_DIR and must prove
    # it is ours before a recursive removal (see is_owned_install_dir).
    CANONICAL_INSTALL_DIRS=(
        "$(manifest_install_paths_global_state_dir)"
        "$(manifest_install_paths_legacy_install_dir)"
    )
    while IFS= read -r _p; do [ -n "$_p" ] && BINARY_CANDIDATES+=("$_p"); done < <(manifest_install_paths_binary_candidates)
    # The configuration files and what plugins declare as their data are not
    # listed here: they are the user's, and
    # manifest_install_paths_uninstall_state_plan decides them with the state
    # folder (kept unless --purge, never removed while git tracks them).
    # DATA_DIRS is Manifest's own scratch and cache.
    while IFS= read -r _p; do [ -n "$_p" ] && DATA_DIRS+=("$_p"); done < <(manifest_install_paths_cache_dirs)
    while IFS= read -r _p; do [ -n "$_p" ] && SHELL_PROFILES+=("$_p"); done < <(manifest_install_paths_shell_profiles)
    PROFILE_LINE_REGEX="$(manifest_install_paths_profile_line_regex)"
    BREW_FORMULA="$(manifest_install_paths_homebrew_formula)"
    BREW_TAP="$(manifest_install_paths_homebrew_tap)"
    unset _p
else
    # Fallback for broken/partial checkout.
    INSTALL_DIRS=(
        "$HOME/.manifest-cli"
        "/usr/local/share/manifest-cli"
    )
    # In the fallback there is no env-var expansion, so the whole list IS the
    # canonical pair. Copy it rather than repeating the literals.
    CANONICAL_INSTALL_DIRS=("${INSTALL_DIRS[@]}")
    BINARY_CANDIDATES=(
        "$HOME/.local/bin/manifest"
        "/usr/local/bin/manifest"
        "/opt/manifest-cli/bin/manifest"
    )
    CONFIG_PATHS=(
        "$HOME/.manifestrc"
        "$HOME/.manifest-cli.conf"
        "$HOME/.config/manifest-cli"
    )
    DATA_DIRS=(
        "${TMPDIR:-/tmp}/manifest-cli"
    )
    [ "/tmp/manifest-cli" != "${TMPDIR:-/tmp}/manifest-cli" ] && DATA_DIRS+=("/tmp/manifest-cli")
    # What plugins declare as their data is the user's state. Deciding it
    # needs the module's plan, so without the module it is left alone, like
    # the state folder.
    SHELL_PROFILES=(
        "$HOME/.zshrc" "$HOME/.zprofile" "$HOME/.zsh_profile"
        "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.profile"
    )
    # The same pattern manifest_install_paths_profile_line_regex builds, kept
    # equal to it by a test. The PATH alternative matches only the line the
    # installer writes, `export PATH="<home>/.local/bin:$PATH"` with the home
    # folder expanded; it used to be any `export PATH=…\.local/bin…PATH`, which
    # took a user's own `export PATH="$HOME/.local/bin:$PATH"` out of the
    # profile (TRACKER §3(g)).
    _bin_ere="$(printf '%s' "$HOME/.local/bin" | sed 's/[][\.*^$(){}?+|/]/\\&/g')"
    _home_ere="$(printf '%s' "$HOME" | sed 's/[][\.*^$(){}?+|/]/\\&/g')"
    PROFILE_LINE_REGEX="^[[:space:]]*(export[[:space:]]+MANIFEST_CLI_[A-Z0-9_]+=|export[[:space:]]+PATH=.*\\.manifest-cli|export[[:space:]]+PATH=\"${_bin_ere}:\\\$PATH\"[[:space:]]*\$|(\\.|source)[[:space:]]+[\"']?((~|\\\$HOME|\\\$\\{HOME\\}|${_home_ere})/\\.manifest-cli|/usr/local/share/manifest-cli|/opt/manifest-cli)/)"
    unset _bin_ere _home_ere
    BREW_FORMULA="fidenceio/tap/manifest"
    BREW_TAP="fidenceio/tap"
    # Without the module there is no way to tell the runtime from the user's
    # state, so the state folder is refused rather than guessed at, and the
    # configuration files are kept unless --purge. No second copy of the plan
    # is kept here; the module's is the only one.
    manifest_install_paths_global_state_dir() { echo "$HOME/.manifest-cli"; }
    manifest_install_paths_uninstall_state_plan() {
        local purge="${1:-false}" c
        [ -d "$HOME/.manifest-cli" ] && printf 'refuse\t%s\t%s\n' "$HOME/.manifest-cli" \
            "modules/system/manifest-install-paths.sh is missing, so the runtime cannot be told from your state"
        for c in "${CONFIG_PATHS[@]}"; do
            [ -e "$c" ] || [ -L "$c" ] || continue
            if [ "$purge" = "true" ]; then
                # Whether git tracks it is the module's check. Unchecked, a
                # dotfiles repository lost its tracked configuration here.
                printf 'refuse\t%s\t%s\n' "$c" \
                    "modules/system/manifest-install-paths.sh is missing, so whether git tracks it cannot be checked"
            else
                printf 'keep\t%s\t%s\n' "$c" "configuration; removed only with --purge"
            fi
        done
    }
    manifest_install_paths_uninstall_state_apply() {
        local action path reason problems=0
        while IFS=$'\t' read -r action path reason; do
            case "$action" in
                keep)   echo "Kept $path ($reason)" ;;
                refuse) echo "Refused $path: $reason; left untouched"; problems=$((problems + 1)) ;;
                remove)
                    if remove_path "$path" "no"; then echo "Removed $path"
                    else echo "Could not remove $path"; problems=$((problems + 1)); fi ;;
            esac
        done < <(manifest_install_paths_uninstall_state_plan "${1:-false}")
        return "$problems"
    }
    # The module's destructive-target guards. Every removal below calls one,
    # and until they were defined here a run without the module printed
    # "command not found" for each, removed nothing and exited 1 (TRACKER §3
    # (iii)). They are the module's three functions, body for body:
    # tests/uninstall_owned_only.bats compares the definitions, so a change to
    # one that is not made to the other fails there.
    manifest_install_paths_assert_destructive_target_safe() {
        local path="$1"
        local kind="${2:-rm}"

        if [ -z "$path" ]; then
            echo "manifest: refusing destructive ${kind}: empty target path" >&2
            return 1
        fi
        case "$path" in
            /|/Users|/Users/|/home|/home/|/usr|/usr/|/var|/var/|/etc|/etc/|/opt|/opt/|/private|/private/)
                echo "manifest: refusing destructive ${kind}: system path '$path'" >&2
                return 1
                ;;
        esac
        if [ -n "${HOME:-}" ] && { [ "$path" = "$HOME" ] || [ "$path" = "$HOME/" ]; }; then
            echo "manifest: refusing destructive ${kind}: target is \$HOME ('$HOME') itself" >&2
            return 1
        fi

        local sandbox_root=""
        if [ -n "${BATS_TEST_TMPDIR:-}" ]; then
            sandbox_root="$BATS_TEST_TMPDIR"
        elif manifest_install_paths_home_looks_sandboxed; then
            sandbox_root="$HOME"
        fi
        if [ -n "$sandbox_root" ]; then
            if [ "${MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE:-}" = "1" ]; then
                echo "manifest: warning: destructive ${kind} on '$path' permitted by MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1" >&2
                return 0
            fi
            case "$path" in
                "$sandbox_root"/*) return 0 ;;
            esac
            if [ -n "${BATS_TEST_TMPDIR:-}" ]; then
                echo "manifest: refusing destructive ${kind} on '$path': running under bats (BATS_TEST_TMPDIR=$BATS_TEST_TMPDIR) but target is not inside it." >&2
                echo "manifest: this is the test sandbox tripwire. Sandbox your test by setting HOME under \$BATS_TEST_TMPDIR (see tests/helpers/setup.bash), or set MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1 to explicitly override." >&2
            else
                echo "manifest: refusing destructive ${kind} on '$path': HOME ('$HOME') looks like a temp/sandbox dir but target is outside it — real-system files left untouched." >&2
                echo "manifest: sandbox tripwire — set MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1 to explicitly override." >&2
            fi
            return 3
        fi

        return 0
    }
    manifest_install_paths_home_looks_sandboxed() {
        [ -n "${BATS_TEST_TMPDIR:-}" ] && return 0
        local home="${HOME:-}"
        [ -n "$home" ] || return 1
        local tmp="${TMPDIR:-/tmp}"; tmp="${tmp%/}"
        case "$home" in
            "$tmp"/*|/tmp/*|/private/tmp/*|/var/folders/*|/private/var/folders/*) return 0 ;;
        esac
        return 1
    }
    manifest_install_paths_assert_destructive_brew_safe() {
        local op="${1:-brew}"
        if [ -n "${BATS_TEST_TMPDIR:-}" ] || manifest_install_paths_home_looks_sandboxed; then
            if [ "${MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE:-}" = "1" ]; then
                echo "manifest: warning: ${op} permitted by MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1 (sandboxed HOME / bats)" >&2
                return 0
            fi
            echo "manifest: refusing ${op}: HOME ('${HOME:-}') looks like a temp/sandbox dir or running under bats — global brew left untouched. Set MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1 to explicitly override." >&2
            return 1
        fi
        return 0
    }
fi
STATE_DIR="$(manifest_install_paths_global_state_dir)"

# =============================================================================
# Detection
# =============================================================================

# A binary is "ours" if it carries a Manifest CLI marker, lives in a known
# install dir, or matches the installer default path. Prevents nuking an
# unrelated `manifest` binary that happens to share the name.
is_owned_binary() {
    local path="$1" resolved d candidate
    [ -f "$path" ] || return 1
    # Fast-path: known canonical binary locations are unambiguously ours.
    for candidate in "${BINARY_CANDIDATES[@]}"; do
        [ "$path" = "$candidate" ] && return 0
    done
    grep -a -E 'Manifest CLI|manifest-cli|MANIFEST_CLI' "$path" >/dev/null 2>&1 && return 0
    resolved="$(readlink -f "$path" 2>/dev/null || echo "$path")"
    # Only a directory that is itself Manifest's vouches for what is in it.
    # Every listed directory used to count, so an unrelated `manifest` under a
    # directory this run refused was removed all the same (TRACKER §3 (ii)).
    for d in "${INSTALL_DIRS[@]}"; do
        is_state_dir "$d" || is_owned_install_dir "$d" || continue
        case "$resolved" in "$d"/*) return 0 ;; esac
    done
    return 1
}

# True when install directory $1 goes whole: without the module (the list is
# then the canonical pair), and for the legacy location, which the installer
# made itself. A directory a variable named is emptied of the installer's own
# entries instead, and kept when anything else is in it.
install_dir_goes_whole() {
    declare -F manifest_install_paths_install_dir_apply >/dev/null 2>&1 || return 0
    manifest_install_paths_install_dir_goes_whole "$1"
}

# A directory may be recursively removed only if it is one of the two
# canonical install locations, or carries positive evidence of being a
# Manifest CLI install. The distinction matters because INSTALL_DIRS is fed by
# MANIFEST_CLI_INSTALL_LOCATION / MANIFEST_CLI_INSTALL_DIR
# (manifest_install_paths_install_dirs) and a /usr/local/* or /opt/* member
# classifies as privileged in apply_plan, i.e. reaches `sudo rm -rf`. The
# sandbox tripwire blocks empty paths, exact system roots, $HOME itself and
# out-of-sandbox targets — it has no ownership and no marker check, so
# `MANIFEST_CLI_INSTALL_DIR=/opt/homebrew ./uninstall-cli.sh -y` would have
# removed all of Homebrew (SEC-009 / §3).
#
# Evidence is the shipped payload, in the same spirit as is_owned_binary's
# marker grep: no extra sentinel file is used, because a sentinel would only
# ever appear in installs made AFTER this change, and the payload identifies
# every layout we have ever shipped. Both layouts are accepted:
#   §5.7 (current): <dir>/current/modules/core/manifest-core.sh
#   pre-§5.7 flat:  <dir>/modules/core/manifest-core.sh
# plus the state-root's own global config, which survives a runtime tree that
# was never finished or has already been half-removed.
#
# The predicate itself lives in modules/system/manifest-install-paths.sh
# (manifest_install_paths_is_owned_install_dir), which `manifest uninstall`
# reads too; this function is a call to it. Without that module there is no
# second copy of the evidence here on purpose: the fallback INSTALL_DIRS above
# is the canonical pair and nothing an environment variable named, so "is one
# of the canonical locations" is the whole test, and anything else is refused.
is_owned_install_dir() {
    local dir="$1" candidate
    if declare -F manifest_install_paths_is_owned_install_dir >/dev/null 2>&1; then
        manifest_install_paths_is_owned_install_dir "$dir"
        return $?
    fi
    [ -d "$dir" ] || return 1
    for candidate in "${CANONICAL_INSTALL_DIRS[@]}"; do
        [ "$dir" = "$candidate" ] && return 0
    done
    return 1
}

# The clause a refusal message gives as its reason.
install_dir_refusal_reason() {
    if declare -F manifest_install_paths_install_dir_refusal_reason >/dev/null 2>&1; then
        manifest_install_paths_install_dir_refusal_reason "$1"
    else
        printf '%s\n' "it is not a canonical install location"
    fi
}

# Permission bits of an existing file as an octal string (e.g. "644"); empty +
# non-zero when absent or when neither stat dialect answers. GNU/busybox is
# `stat -c %a`, BSD/macOS is `stat -f %Lp`; the wrong flag exits non-zero, and
# GNU's `-f` (--file-system) prints unrelated numbers, so the octal-digit check
# is what makes the fallback safe rather than merely lucky.
file_mode_of() {
    local path="$1" mode
    [ -e "$path" ] || return 1
    if mode="$(stat -c '%a' "$path" 2>/dev/null)" && [ -n "$mode" ] && [ -z "${mode//[0-7]/}" ]; then
        printf '%s\n' "$mode"
        return 0
    fi
    if mode="$(stat -f '%Lp' "$path" 2>/dev/null)" && [ -n "$mode" ] && [ -z "${mode//[0-7]/}" ]; then
        printf '%s\n' "$mode"
        return 0
    fi
    return 1
}

# True when $1 is the state folder. With the module loaded that is by physical
# path, so a trailing slash or a link to it counts: an exact string compare
# let `MANIFEST_CLI_INSTALL_DIR=~/.manifest-cli/` through to the recursive
# remove below while the plan said "keep" (TRACKER §3, steward r1 F1). Without
# the module INSTALL_DIRS is the two literals above, so the compare is exact.
is_state_dir() {
    if declare -F manifest_install_paths_is_state_root >/dev/null 2>&1; then
        manifest_install_paths_is_state_root "$1"
        return $?
    fi
    [ "$1" = "$STATE_DIR" ]
}

# The state folder is not an install directory here: it is taken entry by
# entry through the state plan, never removed whole.
found_install_dirs() {
    local d
    for d in "${INSTALL_DIRS[@]}"; do
        is_state_dir "$d" && continue
        [ -d "$d" ] && echo "$d"
    done
}

# The state plan's lines for one action ("remove", "keep" or "refuse").
state_plan_lines() {
    local want="$1" action path reason
    while IFS=$'\t' read -r action path reason; do
        [ "$action" = "$want" ] && printf '%s\t%s\n' "$path" "$reason"
    done < <(manifest_install_paths_uninstall_state_plan "$PURGE")
}

found_binaries() {
    local out=() b cur seen x
    for b in "${BINARY_CANDIDATES[@]}"; do
        is_owned_binary "$b" && out+=("$b")
    done
    cur="$(command -v manifest 2>/dev/null || true)"
    if [ -n "$cur" ] && is_owned_binary "$cur"; then
        seen=0
        for x in "${out[@]}"; do [ "$x" = "$cur" ] && seen=1; done
        [ "$seen" = 0 ] && out+=("$cur")
    fi
    printf '%s\n' "${out[@]}"
}

found_data_dirs() {
    local d
    for d in "${DATA_DIRS[@]}"; do
        [ -d "$d" ] && echo "$d"
    done
}

found_profile_files() {
    local profile
    for profile in "${SHELL_PROFILES[@]}"; do
        [ -f "$profile" ] || continue
        grep -q -E "$PROFILE_LINE_REGEX" "$profile" 2>/dev/null && echo "$profile"
    done
}

# Completion files to remove. Delegates to the canonical getter (manual + brew +
# legacy locations) when the install-paths module loaded, so the standalone
# uninstaller removes manual completions too — not just brew's. Falls back to
# brew-only for a partial checkout where the module is absent. Emits only files
# that currently exist (regular file or symlink, incl. broken symlinks).
brew_completion_targets() {
    local t
    if type manifest_install_paths_completion_targets >/dev/null 2>&1; then
        while IFS= read -r t; do
            [ -n "$t" ] || continue
            if [ -e "$t" ] || [ -L "$t" ]; then echo "$t"; fi
        done < <(manifest_install_paths_completion_targets)
        return 0
    fi
    command -v brew >/dev/null 2>&1 || return 0
    local p b z
    p="$(brew --prefix 2>/dev/null || true)"
    [ -z "$p" ] && return 0
    b="$p/etc/bash_completion.d/manifest"
    z="$p/share/zsh/site-functions/_manifest"
    [ -e "$b" ] && echo "$b"
    [ -e "$z" ] && echo "$z"
}

brew_package_present() {
    # Delegate to the canonical provenance predicate when the install-paths
    # module loaded; fall back to the inline check for a partial checkout where
    # the module is absent (see the conditional source above).
    if type manifest_install_paths_is_brew_managed >/dev/null 2>&1; then
        manifest_install_paths_is_brew_managed
        return $?
    fi
    command -v brew >/dev/null 2>&1 || return 1
    brew list "$BREW_FORMULA" >/dev/null 2>&1 || brew list manifest >/dev/null 2>&1
}

brew_tap_present() {
    command -v brew >/dev/null 2>&1 || return 1
    local tap_dir
    if type manifest_install_paths_homebrew_tap_dir >/dev/null 2>&1; then
        tap_dir="$(manifest_install_paths_homebrew_tap_dir)"
    else
        local p; p="$(brew --prefix 2>/dev/null || true)"
        [ -n "$p" ] || return 1
        tap_dir="$p/Library/Taps/fidenceio/homebrew-tap"
    fi
    [ -n "$tap_dir" ] && [ -d "$tap_dir" ]
}

# =============================================================================
# Plan + Apply
# =============================================================================

print_plan() {
    echo "Plan"
    echo "----"
    local found=0 f

    brew_package_present && { echo "  brew uninstall $BREW_FORMULA"; found=1; }
    brew_tap_present     && { echo "  brew untap $BREW_TAP";          found=1; }

    local foreign entry
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        if is_owned_install_dir "$f"; then
            foreign=""
            install_dir_goes_whole "$f" || foreign="$(manifest_install_paths_install_dir_foreign_names "$f")"
            if [ -z "$foreign" ]; then
                echo "  remove dir:        $f"
            else
                while IFS= read -r entry; do
                    [ -n "$entry" ] && echo "  remove:            $entry (installed runtime)"
                done < <(manifest_install_paths_install_dir_owned_entries "$f")
                echo "  keep:              $f (it also holds what Manifest did not install: $foreign)"
            fi
        else
            # Announce the refusal in the preview instead of promising a
            # removal that apply_plan will decline (SEC-009 / §3).
            echo "  REFUSE dir:        $f (not a Manifest CLI install directory)"
        fi
        found=1
    done < <(found_install_dirs)
    # The state folder and the configuration files: every path named, kept or
    # removed (FLEET_MANAGER_DESIGN.md rule 1), from the plan the apply uses.
    local action path reason
    while IFS=$'\t' read -r action path reason; do
        [ -n "$path" ] || continue
        case "$action" in
            remove) echo "  remove:            $path ($reason)" ;;
            keep)   echo "  keep:              $path ($reason)" ;;
            refuse) echo "  REFUSE:            $path ($reason)" ;;
        esac
        found=1
    done < <(manifest_install_paths_uninstall_state_plan "$PURGE")
    while IFS= read -r f; do [ -n "$f" ] && { echo "  remove binary:     $f"; found=1; }; done < <(found_binaries)
    while IFS= read -r f; do [ -n "$f" ] && { echo "  remove cache dir:  $f"; found=1; }; done < <(found_data_dirs)
    while IFS= read -r f; do [ -n "$f" ] && { echo "  remove completion: $f"; found=1; }; done < <(brew_completion_targets)
    while IFS= read -r f; do [ -n "$f" ] && { echo "  clean profile:     $f"; found=1; }; done < <(found_profile_files)

    if [ "$found" = "0" ]; then
        echo "  Nothing to do — no Manifest CLI artifacts detected."
        return 1
    fi
    return 0
}

remove_path() {
    local path="$1" privileged="${2:-no}"
    manifest_install_paths_assert_destructive_target_safe "$path" "rm" || return 1
    if [ "$privileged" = "yes" ]; then
        sudo rm -rf "$path" 2>/dev/null || rm -rf "$path" 2>/dev/null
    else
        rm -rf "$path" 2>/dev/null
    fi
}

apply_plan() {
    local errors=0 f privileged backup tmp

    if brew_package_present; then
        if ! manifest_install_paths_assert_destructive_brew_safe "brew uninstall manifest"; then
            print_warning "brew uninstall skipped by sandbox tripwire"
            errors=$((errors + 1))
        else
            print_status "Uninstalling Homebrew package..."
            if brew uninstall "$BREW_FORMULA" 2>/dev/null || brew uninstall manifest 2>/dev/null; then
                print_success "Removed Homebrew package"
            else
                print_warning "brew uninstall failed (continuing)"
                errors=$((errors + 1))
            fi
        fi
    fi

    if brew_tap_present; then
        if ! manifest_install_paths_assert_destructive_brew_safe "brew untap $BREW_TAP"; then
            print_warning "brew untap skipped by sandbox tripwire"
        else
            print_status "Untapping $BREW_TAP..."
            if brew untap "$BREW_TAP" 2>/dev/null; then
                print_success "Untapped $BREW_TAP"
            else
                print_warning "brew untap failed (continuing)"
            fi
        fi
    fi

    while IFS= read -r f; do
        [ -n "$f" ] || continue
        # Positive-evidence gate BEFORE the recursive remove. This is the only
        # plan block whose targets can be named by an environment variable and
        # then classified privileged below, so it is the only one that needs it.
        if ! is_owned_install_dir "$f"; then
            print_error "Refusing to remove $f: not a Manifest CLI install directory ($(install_dir_refusal_reason "$f")). Remove it by hand if you are certain."
            REFUSED_INSTALL_DIRS=$((REFUSED_INSTALL_DIRS + 1))
            errors=$((errors + 1))
            continue
        fi
        privileged="no"; case "$f" in /usr/local/*|/opt/*) privileged="yes" ;; esac
        if ! install_dir_goes_whole "$f"; then
            # Named by a variable: only the installer's entries go, and the
            # directory stays when anything else is in it.
            local dir_problems=0
            manifest_install_paths_install_dir_apply "$f" "$privileged" || dir_problems=$?
            errors=$((errors + dir_problems))
            if [ "$dir_problems" -eq 0 ] && [ -d "$f" ]; then
                KEPT_INSTALL_DIRS+=("$f")
            fi
            continue
        fi
        if remove_path "$f" "$privileged"; then
            print_success "Removed $f"
        else
            print_warning "Could not remove $f"; errors=$((errors + 1))
        fi
    done < <(found_install_dirs)

    while IFS= read -r f; do
        [ -n "$f" ] || continue
        privileged="no"; case "$f" in /usr/local/*|/opt/*) privileged="yes" ;; esac
        if remove_path "$f" "$privileged"; then
            print_success "Removed $f"
        else
            print_warning "Could not remove $f"; errors=$((errors + 1))
        fi
    done < <(found_binaries)

    # The runtime in the state folder, the user's state and the configuration
    # files, through the one shared apply. Its count is refusals plus failed
    # removals; a refusal alone is enough to exit non-zero.
    local state_problems=0
    manifest_install_paths_uninstall_state_apply "$PURGE" || state_problems=$?
    errors=$((errors + state_problems))
    REFUSED_STATE_PATHS="$(state_plan_lines refuse | wc -l | tr -d ' ')"

    while IFS= read -r f; do
        [ -n "$f" ] || continue
        if remove_path "$f" "no"; then
            print_success "Removed $f"
        else
            print_warning "Could not remove $f"; errors=$((errors + 1))
        fi
    done < <(found_data_dirs)

    while IFS= read -r f; do
        [ -n "$f" ] || continue
        if ! manifest_install_paths_assert_destructive_target_safe "$f" "rm completion"; then
            errors=$((errors + 1))
            continue
        fi
        if rm -f "$f" 2>/dev/null; then
            print_success "Removed $f"
        else
            print_warning "Could not remove $f"; errors=$((errors + 1))
        fi
    done < <(brew_completion_targets)

    local mode filter_status
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        if ! manifest_install_paths_assert_destructive_target_safe "$f" "profile-rewrite"; then
            continue
        fi
        # A link is not rewritten: the rename would replace it with a regular
        # file carrying the link's own mode (777 on Linux) and leave the line in
        # the file it points to (TRACKER §3(g)).
        if [ -L "$f" ]; then
            print_warning "$f is a link — left unchanged; remove Manifest's lines from the file it points to"
            continue
        fi
        # Stage the rewrite BESIDE the target, never in the shared system temp
        # dir (SEC-011 / §8.5e — same defect class as install-cli.sh's sweep).
        # A bare `mktemp` lands in a world-visible /tmp on Linux and the `mv`
        # back over the rc is then a cross-filesystem copy, i.e. not atomic —
        # and it hands the rc the temp's 0600, silently tightening a 0644 rc.
        if ! mode="$(file_mode_of "$f")"; then
            print_warning "Could not read permissions of $f — left unchanged"
            errors=$((errors + 1))
            continue
        fi
        if ! tmp="$(mktemp "${f}.manifest-rewrite.XXXXXX" 2>/dev/null)"; then
            print_warning "Could not stage rewrite beside $f — left unchanged"
            errors=$((errors + 1))
            continue
        fi
        filter_status=0
        grep -v -E "$PROFILE_LINE_REGEX" "$f" > "$tmp" 2>/dev/null || filter_status=$?
        # grep exit 1 = selected nothing (an emptied rc is legitimate);
        # 2+ = a real read/write failure, so discard and keep the original.
        if [ "$filter_status" -gt 1 ]; then
            rm -f "$tmp"
            print_warning "Rewrite of $f failed (grep exit $filter_status) — left unchanged"
            errors=$((errors + 1))
            continue
        fi
        if cmp -s "$f" "$tmp"; then
            rm -f "$tmp"
            continue
        fi
        chmod "$mode" "$tmp" 2>/dev/null || true
        backup="${f}.manifest-backup-$(date +%Y%m%d-%H%M%S)"
        if ! cp "$f" "$backup" 2>/dev/null; then
            rm -f "$tmp"
            print_warning "Could not back up $f — left unchanged"
            errors=$((errors + 1))
            continue
        fi
        if mv "$tmp" "$f" 2>/dev/null; then
            print_success "Cleaned $f (backup: $backup)"
        else
            rm -f "$tmp"
            print_warning "Could not replace $f — left unchanged (backup: $backup)"
            errors=$((errors + 1))
        fi
    done < <(found_profile_files)

    return $errors
}

verify_clean() {
    echo ""
    echo "Verification"
    echo "------------"
    local remaining=0 f

    if brew_package_present; then
        print_warning "Still present: Homebrew package $BREW_FORMULA"
        remaining=$((remaining + 1))
    fi
    if brew_tap_present; then
        print_warning "Still present: Homebrew tap $BREW_TAP"
        remaining=$((remaining + 1))
    fi
    # A directory kept because it holds what Manifest did not install is meant
    # to remain, like a kept state path below.
    local kept is_kept
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        is_kept=0
        for kept in ${KEPT_INSTALL_DIRS[@]+"${KEPT_INSTALL_DIRS[@]}"}; do
            [ "$kept" = "$f" ] && is_kept=1
        done
        [ "$is_kept" = "1" ] && continue
        print_warning "Still present: $f"; remaining=$((remaining + 1))
    done < <(found_install_dirs)
    while IFS= read -r f; do [ -n "$f" ] && { print_warning "Still present: $f"; remaining=$((remaining + 1)); }; done < <(found_binaries)
    # Kept and refused paths are meant to remain; only a path the plan still
    # says to remove is left over.
    local reason
    while IFS=$'\t' read -r f reason; do [ -n "$f" ] && { print_warning "Still present: $f"; remaining=$((remaining + 1)); }; done < <(state_plan_lines remove)
    while IFS= read -r f; do [ -n "$f" ] && { print_warning "Still present: $f"; remaining=$((remaining + 1)); }; done < <(found_data_dirs)
    while IFS= read -r f; do [ -n "$f" ] && { print_warning "Still present: $f"; remaining=$((remaining + 1)); }; done < <(brew_completion_targets)
    while IFS= read -r f; do [ -n "$f" ] && { print_warning "Profile entries remain in: $f"; remaining=$((remaining + 1)); }; done < <(found_profile_files)

    if [ "$remaining" = "0" ]; then
        print_success "All Manifest CLI artifacts removed."
        return 0
    fi
    print_error "$remaining artifact(s) remain — see above."
    return 1
}

# =============================================================================
# Main
# =============================================================================

main() {
    echo
    print_header "============================================================================="
    print_header "🧹 Manifest CLI Uninstaller"
    print_header "============================================================================="
    echo

    if ! print_plan; then
        echo ""
        exit 0
    fi

    if [ "$APPLY" = "0" ]; then
        echo ""
        echo "No changes written. Re-run with -y to apply this plan:"
        if [ "$PURGE" = "true" ]; then
            echo "  ./uninstall-cli.sh --purge -y"
        else
            echo "  ./uninstall-cli.sh -y"
        fi
        exit 0
    fi

    echo ""
    apply_plan
    local apply_errors=$?
    if [ "$apply_errors" -ne 0 ]; then
        print_warning "Encountered $apply_errors removal error(s) — see above"
    fi

    if [ "$REFUSED_INSTALL_DIRS" -gt 0 ]; then
        print_error "$REFUSED_INSTALL_DIRS directory(ies) refused — see above. Nothing was removed for them."
    fi
    if [ "$REFUSED_STATE_PATHS" -gt 0 ]; then
        print_error "$REFUSED_STATE_PATHS path(s) refused — see above. They were left in place."
    fi

    if verify_clean && [ "$REFUSED_INSTALL_DIRS" -eq 0 ] && [ "$REFUSED_STATE_PATHS" -eq 0 ]; then
        echo ""
        if [ "$PURGE" != "true" ] && [ -d "$STATE_DIR" ]; then
            print_status "📌 Your configuration and state were kept in $STATE_DIR (listed above); --purge removes them."
        fi
        print_status "💡 Restart your terminal (or 'source ~/.zshrc' / equivalent) for shell-profile changes to take effect."
        exit 0
    else
        exit 1
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
else
    print_warning "⚠️  This script is designed to be executed, not sourced"
    print_warning "   Please run: ./uninstall-cli.sh"
fi
