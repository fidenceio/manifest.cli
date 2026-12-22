#!/bin/bash

# Manifest Install Paths
#
# Single source of truth for filesystem locations the Manifest CLI installs,
# inspects, and removes. Every installer/uninstaller/upgrader code path
# (install-cli.sh, uninstall-cli.sh, modules/system/manifest-uninstall.sh, the
# Cloud auto-upgrade plugin) reads from here.
#
# Returning newline-separated strings from getters (rather than exporting
# arrays) keeps this module portable across subshells and pre-bash-4
# environments — exported bash arrays don't cross either reliably.

[ -n "$_MANIFEST_INSTALL_PATHS_LOADED" ] && return 0
_MANIFEST_INSTALL_PATHS_LOADED=1

# --- Homebrew ---------------------------------------------------------------

manifest_install_paths_homebrew_formula() { echo "fidenceio/tap/manifest"; }
manifest_install_paths_homebrew_tap()     { echo "fidenceio/tap"; }

# Provenance predicate — the SINGLE source of truth for "is the Manifest CLI
# currently installed *and managed by Homebrew*". This is deliberately distinct
# from "is brew available on this machine" (`command -v brew`): conflating the
# two is what let a bare `install-cli.sh` re-run silently convert a --manual
# source install onto the published tap formula. Every site that must decide
# brew-vs-source provenance (installer routing, uninstall, doctor reinstall,
# post-ship self-upgrade) routes here so the answer can never drift.
#
# Decides from the install *location* (deterministic) before falling back to
# `brew list` (a stateful query). A Homebrew keg directory under the Cellar is
# authoritative and immune to transient `brew list` failures — e.g. the tap
# checkout mid-refresh during the same ship's formula publish, the SSH<->HTTPS
# origin swap, or a `brew` auto-update — which previously made the post-ship
# self-upgrade wrongly report "not brew-managed" and skip the upgrade (§8.13).
# Silent; returns 0 (brew-managed) / 1 (not).
manifest_install_paths_is_brew_managed() {
    command -v brew >/dev/null 2>&1 || return 1

    # Authoritative: the install location can't be perturbed by brew's runtime
    # tap/auto-update state. `brew --cellar` just prints the Cellar path (no
    # network, no formula/tap resolution), so a present keg dir is conclusive.
    local brew_cellar
    brew_cellar="$(brew --cellar 2>/dev/null)"
    [ -n "$brew_cellar" ] && [ -d "$brew_cellar/manifest" ] && return 0

    # Secondary signals — resilient if `--cellar` is unavailable on older brew.
    brew list "$(manifest_install_paths_homebrew_formula)" >/dev/null 2>&1 && return 0
    brew list manifest >/dev/null 2>&1 && return 0
    return 1
}

# Ensure Homebrew will keep loading the Manifest formula once tap-trust is
# enforced. Newer Homebrew warns that non-official taps are untrusted, and once
# HOMEBREW_REQUIRE_TAP_TRUST=1 becomes the default (slated for Homebrew 5.2/6.0)
# it *ignores* untrusted formulae — so `brew install`/`brew upgrade manifest`
# (incl. the post-push auto-upgrade) would silently no-op: no error, no new
# version. Pre-empt that by trusting the formula narrowly when Homebrew allows it.
# Homebrew refuses item-level trust for taps using custom remotes (for example an
# SSH tap origin); in that case, fall back to trusting the tap because Homebrew
# offers no narrower valid command. Idempotent; safe to call before every
# install/upgrade. Verified against Homebrew 5.1.15: `brew trust --formula
# <target>` / `brew trust <tap>`, state in ~/.homebrew/trust.json.
#
# Threat-model boundary (§7.6): `brew trust` trusts by tap/formula *identity*,
# not by pinned *content*, and we re-trust on every install/upgrade — so this
# does NOT defend against a compromised tap pushing a malicious formula
# revision. It only keeps a legitimate, already-chosen formula loadable once
# Homebrew starts ignoring untrusted taps. Defending against tap compromise
# would mean pinning an expected formula revision (a content change then forces
# a fresh prompt) or scoping auto-trust to first-install only — neither is in
# scope for this helper.
#
# Version-guarded — older Homebrew has no `trust` subcommand. Return codes let
# callers report with their own UI helpers:
#   0 - trust ensured (or already trusted)
#   1 - `trust` present but the trust call failed (worth surfacing)
#   2 - nothing to do (brew absent, or this Homebrew has no `trust` subcommand)
manifest_install_paths_ensure_brew_trust() {
    _MANIFEST_CLI_LAST_BREW_TRUST_SCOPE=""
    _MANIFEST_CLI_LAST_BREW_TRUST_COMMAND=""
    _MANIFEST_CLI_LAST_BREW_TRUST_ERROR=""
    command -v brew >/dev/null 2>&1 || return 2
    brew trust --help >/dev/null 2>&1 || return 2

    local formula tap err_file formula_err
    formula="$(manifest_install_paths_homebrew_formula)"
    tap="$(manifest_install_paths_homebrew_tap)"
    _MANIFEST_CLI_LAST_BREW_TRUST_COMMAND="brew trust --formula $formula"

    err_file="$(mktemp "${TMPDIR:-/tmp}/manifest-brew-trust.XXXXXX" 2>/dev/null || true)"
    if [ -z "$err_file" ]; then
        brew trust --formula "$formula" >/dev/null 2>&1 || return 1
        _MANIFEST_CLI_LAST_BREW_TRUST_SCOPE="formula"
        return 0
    fi

    if brew trust --formula "$formula" >/dev/null 2>"$err_file"; then
        rm -f "$err_file" 2>/dev/null || true
        _MANIFEST_CLI_LAST_BREW_TRUST_SCOPE="formula"
        return 0
    fi

    formula_err="$(cat "$err_file" 2>/dev/null || true)"
    _MANIFEST_CLI_LAST_BREW_TRUST_ERROR="$formula_err"
    if grep -qiE 'Cannot trust individual items|custom remote' <<<"$formula_err"; then
        _MANIFEST_CLI_LAST_BREW_TRUST_COMMAND="brew trust $tap"
        if brew trust "$tap" >/dev/null 2>"$err_file"; then
            rm -f "$err_file" 2>/dev/null || true
            _MANIFEST_CLI_LAST_BREW_TRUST_SCOPE="tap"
            return 0
        fi
        _MANIFEST_CLI_LAST_BREW_TRUST_ERROR="$(cat "$err_file" 2>/dev/null || true)"
    fi

    rm -f "$err_file" 2>/dev/null || true
    return 1
}

manifest_install_paths_brew_trust_manual_command() {
    local formula
    formula="$(manifest_install_paths_homebrew_formula)"
    printf '%s\n' "${_MANIFEST_CLI_LAST_BREW_TRUST_COMMAND:-brew trust --formula $formula}"
}

# Pure classifier over captured `brew upgrade` output: did Homebrew refuse the
# operation because the host Xcode / Command Line Tools are below its minimum
# for the running macOS? Homebrew emits "Your Xcode (...) ... is too outdated."
# and/or "Your Command Line Tools are too outdated." and exits non-zero without
# installing. This is a host-toolchain requirement, not a Manifest failure, so
# the ship flow reports it as an environmental skip rather than a defect.
# Returns 0 (toolchain gate) / 1 (any other failure). Silent.
manifest_install_paths_brew_error_is_toolchain_gate() {
    local output="$1"
    case "$output" in
        *"is too outdated"*)                     return 0 ;;
        *"Command Line Tools are too outdated"*) return 0 ;;
        *)                                       return 1 ;;
    esac
}

# Companion predicate — is there a --manual (source-tree) install? The manual
# install writes the version-agnostic wrapper to the user-bin location; a
# Homebrew install never does (it symlinks into $(brew --prefix)/bin instead),
# so the presence of this binary unambiguously marks the source channel.
# Silent; returns 0 (manual install present) / 1 (not).
manifest_install_paths_is_manual_install() {
    [ -f "$(manifest_install_paths_user_binary)" ]
}

manifest_install_paths_homebrew_tap_dir() {
    command -v brew >/dev/null 2>&1 || return 0
    local prefix
    prefix="$(brew --prefix 2>/dev/null || true)"
    [ -z "$prefix" ] && return 0
    echo "$prefix/Library/Taps/fidenceio/homebrew-tap"
}

# --- Install layout ---------------------------------------------------------

manifest_install_paths_global_state_dir() {
    echo "$HOME/.manifest-cli"
}

# --- Auto-upgrade on invocation --------------------------------------------
# For brew-managed installs, keep the local CLI current without manual steps.
# Runs on real command invocations (see check_auto_upgrade): cooldown-gated, it
# spawns a DETACHED, bottle-only `brew upgrade` so it never blocks the user's
# command and never source-builds (→ never trips the host Xcode/CLT gate that
# blocks upgrades on a macOS pre-release). A completed upgrade is surfaced as a
# one-liner on the next invocation. Opt out with MANIFEST_CLI_AUTO_UPDATE=false;
# tune the window with MANIFEST_CLI_AUTO_UPDATE_COOLDOWN_MINUTES (default 360).

# The detached worker: pour a bottle if one is available, else fail fast.
# `--force-bottle` makes brew use a bottle or error immediately — it never falls
# back to a source build, so the toolchain gate is never reached. On a real
# version change it records the new version for the next-invocation notice.
manifest_install_paths_auto_upgrade_bg() {
    local result_file="$1" formula="$2" before after
    before="$(manifest_install_paths_installed_brew_version)"
    brew update >/dev/null 2>&1
    # Ambient tap reconciliation. `brew update` just fast-forwarded the
    # brew-managed tap, but a maintainer's persistent workspace tap checkout
    # only advances when the refresh runs. This is the catch-all for the cases
    # the ship-time hook can't reach: the CI bottle-SHA writeback lands AFTER
    # the formula push, so a non-gated host (where `brew upgrade` succeeded
    # immediately) or a ship whose bottle wait was disabled/timed out leaves the
    # checkout one commit behind until now. Piggybacks on the `brew update`
    # above — no extra fetch is scheduled — and is silent/idempotent (skips a
    # dirty/divergent/wrong-remote checkout). Guarded so a stripped module set
    # without the core refresh never errors the detached worker.
    if declare -F manifest_refresh_homebrew_tap_checkouts >/dev/null 2>&1; then
        manifest_refresh_homebrew_tap_checkouts >/dev/null 2>&1 || true
    fi
    brew upgrade --force-bottle "$formula" >/dev/null 2>&1 \
        || brew upgrade --force-bottle manifest >/dev/null 2>&1 || true
    after="$(manifest_install_paths_installed_brew_version)"
    if [ -n "$after" ] && [ "$after" != "$before" ]; then
        printf '%s\n' "$after" > "$result_file" 2>/dev/null || true
    fi
}

# Spawn the worker fully detached: a subshell that ignores SIGHUP so it survives
# the parent CLI process exiting (and the terminal closing). Factored out so
# tests can stub the spawn and assert the foreground gating without backgrounding.
manifest_install_paths_auto_upgrade_spawn() {
    local result_file="$1" formula
    formula="$(manifest_install_paths_homebrew_formula)"
    ( trap '' HUP; manifest_install_paths_auto_upgrade_bg "$result_file" "$formula" ) >/dev/null 2>&1 &
    disown 2>/dev/null || true
}

manifest_install_paths_auto_upgrade() {
    [ "${MANIFEST_CLI_AUTO_UPDATE:-true}" = "false" ] && return 0
    # Never touch the system from a sandbox/test HOME: no state writes, and never
    # spawn a real `brew upgrade`. Keeps preview/no-write contracts intact and is
    # the same guard the destructive-brew path uses.
    manifest_install_paths_home_looks_sandboxed && return 0
    command -v brew >/dev/null 2>&1 || return 0
    manifest_install_paths_is_brew_managed || return 0

    local state_dir result_file state_file
    state_dir="$(manifest_install_paths_global_state_dir 2>/dev/null)"
    [ -n "$state_dir" ] || return 0
    mkdir -p "$state_dir" 2>/dev/null || return 0
    result_file="$state_dir/.auto_upgrade_result"
    state_file="$(manifest_install_paths_auto_upgrade_stamp_file)"

    # Surface a completed background upgrade exactly once, then clear it.
    if [ -f "$result_file" ]; then
        local upgraded_to
        upgraded_to="$(cat "$result_file" 2>/dev/null)"
        [ -n "$upgraded_to" ] && echo "✓ Manifest auto-upgraded to v${upgraded_to} via Homebrew"
        rm -f "$result_file" 2>/dev/null || true
    fi

    # Cooldown gate — stamp before spawning so a no-op/failed window doesn't spin.
    local cooldown now last diff
    cooldown="${MANIFEST_CLI_AUTO_UPDATE_COOLDOWN_MINUTES:-360}"
    case "$cooldown" in ''|*[!0-9]*) cooldown=360 ;; esac
    now="$(date +%s 2>/dev/null)" || return 0
    last=0
    [ -f "$state_file" ] && last="$(cat "$state_file" 2>/dev/null || echo 0)"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    diff=$(( (now - last) / 60 ))
    [ "$diff" -ge "$cooldown" ] || return 0
    echo "$now" > "$state_file" 2>/dev/null || true

    manifest_install_paths_auto_upgrade_spawn "$result_file"
    return 0
}

# Cooldown-stamp manipulation for the ship path. A canonical-repo ship that
# publishes a formula owns the local upgrade: on success it stamps the check
# time (the next ambient check would be a no-op), and on a deferred upgrade it
# clears the stamp so the very next invocation pours the bottle immediately.
# The cooldown exists to pace ambient invocations on machines that did not
# just publish a formula — never to delay a ship's own upgrade.
manifest_install_paths_auto_upgrade_stamp_file() {
    local state_dir
    state_dir="$(manifest_install_paths_global_state_dir 2>/dev/null)"
    [ -n "$state_dir" ] || return 1
    echo "$state_dir/.auto_upgrade_last_check"
}

manifest_install_paths_auto_upgrade_mark_checked() {
    local stamp_file
    stamp_file="$(manifest_install_paths_auto_upgrade_stamp_file)" || return 0
    mkdir -p "${stamp_file%/*}" 2>/dev/null || return 0
    date +%s > "$stamp_file" 2>/dev/null || true
}

manifest_install_paths_auto_upgrade_clear_cooldown() {
    local stamp_file
    stamp_file="$(manifest_install_paths_auto_upgrade_stamp_file)" || return 0
    rm -f "$stamp_file" 2>/dev/null || true
}

# Installed manifest keg version as brew reports it; empty when not installed.
manifest_install_paths_installed_brew_version() {
    brew list --versions manifest 2>/dev/null | awk '{print $2}'
}

manifest_install_paths_user_global_config() {
    echo "$HOME/.manifest-cli/manifest.config.global.yaml"
}

manifest_install_paths_legacy_install_dir() {
    echo "/usr/local/share/manifest-cli"
}

manifest_install_paths_runtime_root() {
    echo "${MANIFEST_CLI_INSTALL_LOCATION:-$HOME/.manifest-cli}/runtime"
}

manifest_install_paths_current_symlink() {
    echo "${MANIFEST_CLI_INSTALL_LOCATION:-$HOME/.manifest-cli}/current"
}

# Echo the versioned install directory for a given version. The caller may
# pass either "1.2.3" or "v1.2.3"; the helper normalizes to ensure the
# returned path always has a single leading 'v'. Never trust the caller.
manifest_install_paths_versioned_dir() {
    local version="$1"
    [ -n "$version" ] || return 1
    case "$version" in
        v*) ;;
        *) version="v$version" ;;
    esac
    echo "$(manifest_install_paths_runtime_root)/${version}"
}

# Subdirectories under the install root that hold user state and must never
# be touched by an upgrade swap. Returned one-per-line so callers can iterate
# without depending on bash arrays.
manifest_install_paths_preserved_subdirs() {
    echo "logs"
    echo "audit"
    echo "ide"
    echo "locks"
}

# Directory holding single-flight lock dirs (e.g. concurrent fleet ships).
# Lives under the preserved global-state root so an upgrade swap can never
# delete a lock that a running operation still holds.
manifest_install_paths_locks_dir() {
    echo "$(manifest_install_paths_global_state_dir)/locks"
}

# Directory holding per-run diagnostic ship logs (CLI tracker §5.6 — the
# *what-happened-for-debug* record). Lives under the preserved global-state
# root (in preserved_subdirs, so an upgrade swap never wipes it) and is
# deliberately NOT under manifest_install_paths_cache_dirs: diagnostic logs are
# forensic, not transient, so the TTL-gated runtime cache sweep must never
# collect them. Their own keep-last-N rotation bounds growth instead.
manifest_install_paths_logs_dir() {
    echo "$(manifest_install_paths_global_state_dir)/logs"
}

manifest_install_paths_install_dirs() {
    # Dedupe so the artifact list shown by uninstall/preview never repeats a
    # path (e.g. when MANIFEST_CLI_INSTALL_LOCATION points at $HOME/.manifest-cli,
    # the canonical install location). The comparison is by physical path, so
    # `~/.manifest-cli/` or a link to it is the same directory as the state
    # root and is not listed a second time.
    local seen="" path physical
    for path in \
        "$HOME/.manifest-cli" \
        "/usr/local/share/manifest-cli" \
        "${MANIFEST_CLI_INSTALL_LOCATION:-}" \
        "${MANIFEST_CLI_INSTALL_DIR:-}"; do
        [ -n "$path" ] || continue
        physical="$(manifest_install_paths_physical_dir "$path")"
        case $'\n'"${seen}"$'\n' in
            *$'\n'"${physical}"$'\n'*) continue ;;
        esac
        seen="${seen:+${seen}$'\n'}${physical}"
        echo "$path"
    done
}

# $1 as a physical path (links resolved, trailing slashes dropped) when it is
# a directory; otherwise $1 with its trailing slashes dropped.
manifest_install_paths_physical_dir() {
    local dir="${1:-}" physical
    if [ -n "$dir" ] && [ -d "$dir" ] && physical="$(cd -P -- "$dir" 2>/dev/null && pwd -P)"; then
        printf '%s\n' "$physical"
        return 0
    fi
    while [ "${#dir}" -gt 1 ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
    printf '%s\n' "$dir"
}

# True when $1 is the state root under any spelling: a trailing slash, a
# `..`, or a symbolic link to it. Uninstall takes the state root entry by
# entry; a caller that skipped it by exact string compare let another
# spelling reach `rm -rf` of the whole folder (TRACKER §3, steward r1 F1).
manifest_install_paths_is_state_root() {
    [ -n "${1:-}" ] || return 1
    [ "$(manifest_install_paths_physical_dir "$1")" = \
      "$(manifest_install_paths_physical_dir "$(manifest_install_paths_global_state_dir)")" ]
}

# True when $1 is the state root or a directory that holds it.
manifest_install_paths_holds_state_root() {
    local dir state
    [ -n "${1:-}" ] || return 1
    dir="$(manifest_install_paths_physical_dir "$1")"
    state="$(manifest_install_paths_physical_dir "$(manifest_install_paths_global_state_dir)")"
    [ "$dir" = "$state" ] && return 0
    [ "$dir" = "/" ] && return 0
    case "$state" in "$dir"/*) return 0 ;; esac
    return 1
}

# True when $1 is a directory Manifest may remove recursively: one of the two
# locations the installer itself writes, or a directory carrying the shipped
# Manifest payload.
#
# manifest_install_paths_install_dirs also yields whatever
# MANIFEST_CLI_INSTALL_LOCATION / MANIFEST_CLI_INSTALL_DIR name, and every
# caller of that list ends in a recursive removal. The destructive-target guard
# below blocks an empty path, exact system roots and $HOME itself; it has no
# ownership check, so `MANIFEST_CLI_INSTALL_DIR=/opt/homebrew manifest
# uninstall -y` reached `rm -rf /opt/homebrew` (TRACKER §3). A directory named
# by an environment variable must prove it is ours first.
#
# The evidence is the payload, not a sentinel file: a sentinel would exist only
# in installs made after it was introduced. The layouts accepted:
#   <dir>/runtime/<name>/modules/core/...            what install-cli.sh writes
#                                                    (it names them v<X>; any
#                                                    name is accepted)
#                                                    under a custom
#                                                    MANIFEST_CLI_INSTALL_LOCATION
#                                                    (its `current` link is made
#                                                    in the state root, not here)
#   <dir>/modules/core/manifest-core.sh              earlier, flat
# <dir>/current/modules/core/manifest-core.sh is not one of them. It is the
# state root's layout, and the state root never reaches this test's markers.
# In a directory named by a variable the installer's `current` is a link into
# runtime/, which the runtime layout already proves; a plain folder of that
# name is not the installer's, and the removal does not take one
# (manifest_install_paths_install_dir_owned_entries), so the evidence and the
# removal agree.
#
# A file named manifest.config.global.yaml is not evidence. It was accepted
# for the state root, whose configuration outlives a runtime tree never
# finished or half removed; the state root is no longer removed whole, so the
# only directory the name still vouched for was somebody else's: a project
# folder holding a file of that name was removed with exit 0 (TRACKER §3 (iv)).
#
# A directory that is a working copy is not an install, whatever else it
# contains (manifest_install_paths_checkout_entry). A checkout of the Manifest
# source carries the flat layout exactly, and scripts/manifest-cli-wrapper.sh
# reads MANIFEST_CLI_INSTALL_DIR as a CLI root, so a contributor who points
# that variable at their checkout would otherwise have it removed, `.git` and
# uncommitted work included. The legacy location is held to the same test.
# The state root, under any spelling, and any directory that holds it are
# never owned: the state root is never removed whole, because the uninstall
# plan below takes it entry by entry and keeps the user's state and a `.git`.
# Callers skip it with manifest_install_paths_is_state_root; this refusal is
# what stops a spelling they missed. A directory git reports as tracked is
# refused too (rule 2 below).
#
# Owned is not "all of it is ours". The evidence says Manifest wrote something
# here, so a directory named by a variable is emptied of the installer's own
# entries and never removed whole (manifest_install_paths_install_dir_apply).
#
# This is the one copy of the evidence. modules/system/manifest-uninstall.sh
# calls it always; uninstall-cli.sh calls it whenever this module is loaded,
# and without the module knows the two canonical locations and nothing else.
manifest_install_paths_is_owned_install_dir() {
    local dir="${1:-}" candidate marker
    [ -n "$dir" ] && [ -d "$dir" ] || return 1
    manifest_install_paths_holds_state_root "$dir" && return 1
    # Nothing a repository tracks is removed (FLEET_MANAGER_DESIGN.md, rule 2).
    if _manifest_install_paths_install_dir_tracked_reason "$dir" >/dev/null; then
        return 1
    fi
    if manifest_install_paths_checkout_entry "$dir" >/dev/null; then
        return 1
    fi
    [ "$dir" = "$(manifest_install_paths_legacy_install_dir)" ] && return 0
    [ -e "$dir/modules/core/manifest-core.sh" ] && return 0
    for marker in "$dir"/runtime/*/modules/core/manifest-core.sh; do
        [ -e "$marker" ] && return 0
    done
    return 1
}

# The entry directly in $1 that marks it as a working copy, printed; fails
# when it has none. No installer writes any of these: install-cli.sh copies a
# named list of folders, and the formula installs `Dir["*"]`, which skips dot
# entries.
#
# The first group is a version-control system's own entry (a directory, a file
# or a link). Only `.git` was looked for, so a Manifest checkout under jj was
# removed (TRACKER §3 (v)).
#
# The second group is what a copy of a source tree carries and an install
# never does. It is how a work tree whose git directory is kept elsewhere
# (`--git-dir` with `--work-tree`) is recognised: it has no `.git` entry, and
# git run inside it cannot find its repository, so rule 2 cannot see it
# either. A tree with neither group and the Manifest payload in it is taken
# for an install; that much cannot be told apart from here.
manifest_install_paths_checkout_entry() {
    local dir="${1:-}" name
    [ -n "$dir" ] || return 1
    for name in .git .jj .hg .svn .bzr .sl .pijul _darcs .fslckout _FOSSIL_ CVS \
                .gitignore .gitattributes .github; do
        if [ -e "$dir/$name" ] || [ -L "$dir/$name" ]; then
            printf '%s\n' "$name"
            return 0
        fi
    done
    return 1
}

# Why manifest_install_paths_is_owned_install_dir refused $1, as a clause for a
# message. The refusals are different facts and a contributor reading "no
# payload found" about a checkout that plainly has one cannot act on it.
manifest_install_paths_install_dir_refusal_reason() {
    local dir="${1:-}" tracked entry
    if manifest_install_paths_holds_state_root "$dir"; then
        printf '%s\n' "it is or holds $(manifest_install_paths_global_state_dir), which uninstall takes entry by entry and never removes whole"
    elif entry="$(manifest_install_paths_checkout_entry "$dir")"; then
        printf '%s\n' "it holds a $entry, so it is a source checkout and not an install"
    elif tracked="$(_manifest_install_paths_install_dir_tracked_reason "$dir")"; then
        printf '%s\n' "$tracked"
    else
        printf '%s\n' "no Manifest payload found, and it is not a canonical install location"
    fi
}

# manifest_install_paths_git_tracked_reason for an install directory: asked of
# $1 as named, and of the directory it resolves to. A name that is a symbolic
# link is, to git, an entry in the link's parent; asked only that way, a link
# to a folder inside a repository read as untracked, and the entry-by-entry
# removal then deleted tracked files through the link, exit 0 (TRACKER §3,
# found by the 2026-12-13 review).
_manifest_install_paths_install_dir_tracked_reason() {
    local dir="${1:-}" physical
    manifest_install_paths_git_tracked_reason "$dir" && return 0
    physical="$(manifest_install_paths_physical_dir "$dir")"
    [ "$physical" != "$dir" ] || return 1
    manifest_install_paths_git_tracked_reason "$physical"
}

# --- Uninstall: an install directory named by a variable --------------------
#
# MANIFEST_CLI_INSTALL_LOCATION / MANIFEST_CLI_INSTALL_DIR can name any
# directory, and the payload in it proves only that Manifest wrote something
# there. Removed whole, a folder that also held another tool's files lost
# them with exit 0 (TRACKER §3, found 2026-12-13 while closing the uninstall
# remainders). So such a directory is emptied of the installer's own entries
# and removed only when nothing else is left in it. The legacy location is the
# exception: the installer made that directory itself, so it goes whole.

# True when $1 is removed whole and not entry by entry.
manifest_install_paths_install_dir_goes_whole() {
    [ "${1:-}" = "$(manifest_install_paths_legacy_install_dir)" ]
}

# The installer's own entries present in directory $1, as full paths, one per
# line: the versioned runtime, a `current` or `current.new` that is a link
# into that runtime, and the flat payload only when the flat layout's marker
# is there. A folder named `docs` beside a versioned runtime is not the
# installer's, and neither is a `current` that is a folder or a link to
# somewhere else: the installer links `current` in the state root, so in a
# directory named by a variable only its own link shape is taken.
manifest_install_paths_install_dir_owned_entries() {
    local dir="${1:-}" name target
    local -a names=(runtime)
    [ -n "$dir" ] && [ -d "$dir" ] || return 0
    for name in current current.new; do
        [ -L "$dir/$name" ] || continue
        target="$(readlink "$dir/$name" 2>/dev/null)" || continue
        case "$target" in
            runtime/*|"$dir"/runtime/*) names+=("$name") ;;
        esac
    done
    if [ -e "$dir/modules/core/manifest-core.sh" ]; then
        names+=(modules docs examples completions VERSION)
    fi
    for name in "${names[@]}"; do
        if [ -e "$dir/$name" ] || [ -L "$dir/$name" ]; then
            printf '%s\n' "$dir/$name"
        fi
    done
}

# The names of the entries in $1 that the installer did not write, on one
# line, separated by ", ". Empty when there are none. For a message only: a
# tab or a newline in a name is shown as `?`, and nothing acts on this list.
manifest_install_paths_install_dir_foreign_names() {
    local dir="${1:-}" entry name owned out=""
    [ -n "$dir" ] && [ -d "$dir" ] || return 0
    owned="$(manifest_install_paths_install_dir_owned_entries "$dir")"
    for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        case $'\n'"$owned"$'\n' in *$'\n'"$entry"$'\n'*) continue ;; esac
        name="${entry##*/}"
        name="${name//$'\t'/?}"; name="${name//$'\n'/?}"
        out="${out:+$out, }$name"
    done
    printf '%s' "$out"
}

# Empty directory $1 of the installer's entries, and remove it when nothing
# else is left in it. The caller has already established that $1 is owned.
# $2 is "yes" to try `sudo` first, as uninstall-cli.sh does under /usr/local
# and /opt. Prints one line per path: "Removed <path>", "Skipped <path>
# (sandbox guard)", "Could not remove <path>", and "Kept <dir>: …" when other
# entries keep the directory. Returns the number of entries not removed,
# capped at 255; a sandbox skip and a kept directory are not counted.
manifest_install_paths_install_dir_apply() {
    local dir="${1:-}" privileged="${2:-no}" entry rc problems=0 foreign
    [ -n "$dir" ] && [ -d "$dir" ] || return 0
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        rc=0
        manifest_install_paths_assert_destructive_target_safe "$entry" "rm install-entry" || rc=$?
        if [ "$rc" -eq 3 ]; then
            echo "Skipped $entry (sandbox guard); left untouched"
            continue
        elif [ "$rc" -ne 0 ]; then
            echo "Could not remove $entry (refused by the destructive-target guard)"
            problems=$((problems + 1))
            continue
        fi
        if [ "$privileged" = "yes" ]; then
            sudo rm -rf "$entry" 2>/dev/null || rm -rf "$entry" 2>/dev/null
        else
            rm -rf "$entry" 2>/dev/null
        fi
        if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
            echo "Removed $entry"
        else
            echo "Could not remove $entry"
            problems=$((problems + 1))
        fi
    done < <(manifest_install_paths_install_dir_owned_entries "$dir")
    foreign="$(manifest_install_paths_install_dir_foreign_names "$dir")"
    if [ -n "$foreign" ]; then
        echo "Kept $dir: it also holds what Manifest did not install ($foreign)"
    elif [ -z "$(manifest_install_paths_install_dir_owned_entries "$dir")" ]; then
        if { [ "$privileged" = "yes" ] && sudo rmdir "$dir" 2>/dev/null; } || rmdir "$dir" 2>/dev/null; then
            echo "Removed $dir (empty)"
        fi
    fi
    [ "$problems" -gt 255 ] && problems=255
    return "$problems"
}

# --- Uninstall: the runtime goes, the user's state stays -------------------
#
# ~/.manifest-cli holds the install (runtime/, current) and the user's state
# (the global configuration, audit/, logs/, trust records, gh-rate/). Until
# this was split both uninstall paths removed the whole folder (TRACKER §3,
# uninstall remainders (v) and (vii)). FLEET_MANAGER_DESIGN.md, "Install,
# upgrade, uninstall and doctor":
#   rule 1  uninstall removes the runtime and keeps the user's state unless
#           --purge is given; the preview names every path kept and removed;
#           both uninstall paths call one function.
#   rule 2  nothing a repository tracks is removed, which covers a repository
#           rooted at the home folder.
# Both modules/system/manifest-uninstall.sh and uninstall-cli.sh read
# manifest_install_paths_uninstall_state_plan for their preview and call
# manifest_install_paths_uninstall_state_apply to act on it.

# The entries of the state root that belong to the install, one per line:
# the §5.7 runtime and its link (and the link's staging name), and the
# pre-§5.7 flat payload — the same list install-cli.sh's
# cleanup_legacy_installation removes. Everything else in the state root is
# the user's. `ide` is installer output too: install_ide_command_catalog
# rewrites it on every install, and left behind it goes on telling assistants
# that Manifest is installed.
manifest_install_paths_runtime_entries() {
    printf '%s\n' runtime current current.new modules docs examples completions VERSION ide
}

# git, asked about the repository a path is really in. The caller's variables
# that point git at another repository, stop its search for one, or change its
# configuration are dropped: with GIT_CEILING_DIRECTORIES=$HOME a repository
# rooted at the home folder was not found, and its tracked files were removed
# with exit 0 (TRACKER §3, steward r1 F3).
_manifest_install_paths_git() {
    env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        -u GIT_CEILING_DIRECTORIES -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT \
        -u GIT_COMMON_DIR -u GIT_OBJECT_DIRECTORY \
        git "$@"
}

# The nearest directory at or above $1 (a directory) that has a `.git` entry:
# a directory, a file or a link, working or not. Printed; fails when none has.
_manifest_install_paths_git_ancestor() {
    local dir
    dir="$(cd -P -- "${1:-}" 2>/dev/null && pwd -P)" || return 1
    while :; do
        if [ -e "$dir/.git" ] || [ -L "$dir/.git" ]; then
            printf '%s\n' "${dir:-/}"
            return 0
        fi
        [ -n "$dir" ] && [ "$dir" != "/" ] || return 1
        dir="${dir%/*}"
    done
}

# Succeeds, printing the reason, when git says $1 — or anything under it — is
# tracked by the repository that contains it, and when git cannot answer for a
# path that is inside a repository (no answer is not "untracked"). git cannot
# answer when `ls-files` fails, and when `rev-parse` fails although a
# directory above the path has a `.git`: a repository another user owns, a
# `.git` file whose git directory is missing, a broken configuration. Fails
# when $1 is in no repository, nothing under it is tracked, or git is not
# installed.
manifest_install_paths_git_tracked_reason() {
    local path="${1:-}" dir spec inside out rc top
    [ -n "$path" ] || return 1
    command -v git >/dev/null 2>&1 || return 1
    if [ -d "$path" ] && [ ! -L "$path" ]; then
        dir="$path"; spec="."
    else
        dir="${path%/*}"; spec="${path##*/}"
        [ -n "$dir" ] || dir="/"
    fi
    [ -d "$dir" ] || return 1
    rc=0
    inside="$(_manifest_install_paths_git -C "$dir" rev-parse --is-inside-work-tree 2>/dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        top="$(_manifest_install_paths_git_ancestor "$dir")" || return 1
        printf 'git could not say whether it is tracked (rev-parse exit %s, and %s/.git exists)\n' "$rc" "${top%/}"
        return 0
    fi
    [ "$inside" = "true" ] || return 1
    rc=0
    out="$(_manifest_install_paths_git -C "$dir" ls-files -- "$spec" 2>/dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf 'git could not say whether it is tracked (ls-files exit %s)\n' "$rc"
        return 0
    fi
    [ -n "$out" ] || return 1
    top="$(_manifest_install_paths_git -C "$dir" rev-parse --show-toplevel 2>/dev/null)"
    printf 'it is tracked by git in %s\n' "${top:-the repository that holds it}"
    return 0
}

# The uninstall plan for the user's state: one line per path, tab separated,
#   <action> <path> <reason>
# with action one of
#   remove  removed by the apply
#   keep    left in place (the user's state, or a repository's .git)
#   refuse  left in place, and the run exits non-zero
# It covers each entry of the state root and each configuration file outside
# it. $1 is "true" for --purge. $2, optional, is one path to keep whatever the
# mode (the global configuration when its confirmation was declined).
#
# The action is decided first and git is asked only about a path that would be
# removed. Asking first turned a tracked path that was going to be kept anyway
# into a refusal, so a default uninstall exited 1 for anyone who keeps their
# configuration in a dotfiles repository (TRACKER §3, steward r1 F2).
#
# A state root that is a symbolic link to a directory (stow, a dotfiles
# manager) is planned through the link: its entries are decided as usual, and
# the link itself is a `keep` line, because it is the user's and is never
# removed (F5).
#
# The lines are tab separated and one per path, so an entry whose name holds a
# tab or a newline cannot be carried: a newline in a name used to add a line
# of its own, and a file named `x<newline>remove<tab>victim` had the apply
# remove `victim` relative to the current directory (F4). Such an entry is
# named with `?` in place of those characters, kept, and refused when it would
# have been removed.
manifest_install_paths_uninstall_state_plan() {
    local purge="${1:-false}" keep_path="${2:-}" state entry name shown action reason runtime_name
    local config reason_tracked
    state="$(manifest_install_paths_global_state_dir)"
    if [ -d "$state" ]; then
        if [ -L "$state" ]; then
            printf 'keep\t%s\t%s\n' "$state" \
                "a symbolic link to $(manifest_install_paths_physical_dir "$state"); the link stays, and what it holds is listed below"
        fi
        for entry in "$state"/* "$state"/.[!.]* "$state"/..?*; do
            [ -e "$entry" ] || [ -L "$entry" ] || continue
            name="${entry##*/}"
            if [ "$name" = ".git" ]; then
                printf 'keep\t%s\t%s\n' "$entry" "the state folder is a git repository"
                continue
            fi
            action="keep"; reason="user state; removed only with --purge"
            if [ -n "$keep_path" ] && [ "$entry" = "$keep_path" ]; then
                reason="removal declined"
            else
                while IFS= read -r runtime_name; do
                    if [ "$name" = "$runtime_name" ]; then
                        action="remove"; reason="installed runtime"
                        break
                    fi
                done < <(manifest_install_paths_runtime_entries)
                if [ "$action" = "keep" ] && [ "$purge" = "true" ]; then
                    action="remove"; reason="user state (--purge)"
                fi
            fi
            case "$name" in
                *$'\t'*|*$'\n'*)
                    shown="${name//$'\t'/?}"; shown="${shown//$'\n'/?}"
                    if [ "$action" = "remove" ]; then
                        action="refuse"
                        reason="its name holds a tab or a newline, shown here as ?; remove it by hand"
                    fi
                    printf '%s\t%s\t%s\n' "$action" "$state/$shown" "$reason"
                    continue
                    ;;
            esac
            if [ "$action" = "remove" ] && reason_tracked="$(manifest_install_paths_git_tracked_reason "$entry")"; then
                action="refuse"; reason="$reason_tracked"
            fi
            printf '%s\t%s\t%s\n' "$action" "$entry" "$reason"
        done
    fi
    while IFS= read -r config; do
        [ -n "$config" ] || continue
        [ -e "$config" ] || [ -L "$config" ] || continue
        case "$config" in "$state"/*) continue ;; esac
        if [ -n "$keep_path" ] && [ "$config" = "$keep_path" ]; then
            printf 'keep\t%s\t%s\n' "$config" "removal declined"
        elif [ "$purge" != "true" ]; then
            printf 'keep\t%s\t%s\n' "$config" "configuration; removed only with --purge"
        elif reason_tracked="$(manifest_install_paths_git_tracked_reason "$config")"; then
            printf 'refuse\t%s\t%s\n' "$config" "$reason_tracked"
        else
            printf 'remove\t%s\t%s\n' "$config" "configuration (--purge)"
        fi
    done < <(manifest_install_paths_config_files)
    # What a plugin declares as its data. It is the user's state like the rest
    # (rule 1), and until it joined this plan both uninstall paths removed it
    # by default behind the sandbox guard alone: a declaration naming
    # ~/Documents had that folder removed with exit 0 (TRACKER §3 (i)). Kept
    # unless --purge; under --purge a path that leaves the home folder through
    # a link, is the home folder, holds the state root, or is tracked by git
    # is refused. An entry inside the state root is decided above with the
    # state root's entries.
    local data declared_in physical home_physical
    home_physical="$(manifest_install_paths_physical_dir "$HOME")"
    while IFS=$'\t' read -r data declared_in; do
        [ -n "$data" ] || continue
        [ -e "$data" ] || [ -L "$data" ] || continue
        case "$data" in "$state"|"$state"/*) continue ;; esac
        if [ -n "$keep_path" ] && [ "$data" = "$keep_path" ]; then
            printf 'keep\t%s\t%s\n' "$data" "removal declined"
            continue
        fi
        if [ "$purge" != "true" ]; then
            printf 'keep\t%s\t%s\n' "$data" "plugin data declared in $declared_in; removed only with --purge"
            continue
        fi
        if [ -d "$data" ] && [ ! -L "$data" ]; then
            physical="$(manifest_install_paths_physical_dir "$data")"
        else
            physical="$(manifest_install_paths_physical_dir "${data%/*}")/${data##*/}"
        fi
        case "$physical" in
            "$home_physical"/*) ;;
            *)
                printf 'refuse\t%s\t%s\n' "$data" "it is declared in $declared_in but resolves to $physical, which is not inside your home folder"
                continue
                ;;
        esac
        if [ -d "$data" ] && manifest_install_paths_holds_state_root "$data"; then
            printf 'refuse\t%s\t%s\n' "$data" "it is declared in $declared_in but holds $state"
        elif reason_tracked="$(manifest_install_paths_git_tracked_reason "$data")"; then
            printf 'refuse\t%s\t%s\n' "$data" "$reason_tracked"
        else
            printf 'remove\t%s\t%s\n' "$data" "plugin data declared in $declared_in (--purge)"
        fi
    done < <(_manifest_install_paths_plugin_data_declarations)
}

# True when the plan may name $1 for removal: a direct entry of the state root
# $2, one of the configuration files, or a path a plugin declares as its data.
# The apply removes nothing else, whatever a plan line says (TRACKER §3,
# steward r1 F4).
_manifest_install_paths_uninstall_state_may_remove() {
    local path="${1:-}" state="${2:-}" name config
    [ -n "$path" ] && [ -n "$state" ] || return 1
    name="${path##*/}"
    if [ "${path%/*}" = "$state" ]; then
        case "$name" in ""|.|..) return 1 ;; esac
        return 0
    fi
    while IFS= read -r config; do
        [ -n "$config" ] && [ "$path" = "$config" ] && return 0
    done < <(manifest_install_paths_config_files)
    while IFS= read -r config; do
        [ -n "$config" ] && [ "$path" = "$config" ] && return 0
    done < <(manifest_install_paths_plugin_data_dirs)
    return 1
}

# Act on manifest_install_paths_uninstall_state_plan, with the same arguments.
# Prints one line per path: "Removed <path>", "Kept <path> (<reason>)",
# "Refused <path>: <reason>", "Skipped <path> (sandbox guard)" or
# "Could not remove <path>". Removes the state root itself only when nothing
# is left in it and it is not a symbolic link. Returns the number of paths
# refused or not removed, capped at 255, so 0 means the plan was carried out.
manifest_install_paths_uninstall_state_apply() {
    local purge="${1:-false}" keep_path="${2:-}" action path reason problems=0 rc state
    state="$(manifest_install_paths_global_state_dir)"
    while IFS=$'\t' read -r action path reason; do
        [ -n "$path" ] || continue
        case "$action" in
            keep)
                echo "Kept $path ($reason)"
                ;;
            refuse)
                echo "Refused $path: $reason; left untouched"
                problems=$((problems + 1))
                ;;
            remove)
                if ! _manifest_install_paths_uninstall_state_may_remove "$path" "$state"; then
                    echo "Refused $path: it is not an entry of $state, a Manifest configuration file or declared plugin data; left untouched"
                    problems=$((problems + 1))
                    continue
                fi
                rc=0
                manifest_install_paths_assert_destructive_target_safe "$path" "rm state-entry" || rc=$?
                if [ "$rc" -eq 3 ]; then
                    echo "Skipped $path (sandbox guard); left untouched"
                    continue
                elif [ "$rc" -ne 0 ]; then
                    echo "Could not remove $path (refused by the destructive-target guard)"
                    problems=$((problems + 1))
                    continue
                fi
                if rm -rf "$path" 2>/dev/null && [ ! -e "$path" ] && [ ! -L "$path" ]; then
                    echo "Removed $path"
                else
                    echo "Could not remove $path"
                    problems=$((problems + 1))
                fi
                ;;
        esac
    done < <(manifest_install_paths_uninstall_state_plan "$purge" "$keep_path")
    if [ -d "$state" ] && [ ! -L "$state" ] && rmdir "$state" 2>/dev/null; then
        echo "Removed $state (empty)"
    fi
    [ "$problems" -gt 255 ] && problems=255
    return "$problems"
}

manifest_install_paths_user_bin_dir() {
    echo "$HOME/.local/bin"
}

manifest_install_paths_user_binary() {
    echo "$HOME/.local/bin/manifest"
}

manifest_install_paths_binary_candidates() {
    manifest_install_paths_user_binary
    echo "/usr/local/bin/manifest"
    echo "/opt/manifest-cli/bin/manifest"
}

# --- Shell completions ------------------------------------------------------
#
# Manual-install completion files (the user-writable locations install-cli.sh
# owns). Emitted one per line, bash target first then zsh, so install can read
# them positionally and uninstall can sweep them. Single source of truth — the
# installer writes exactly these and the uninstaller removes exactly these, so
# the set can never drift.
manifest_install_paths_user_completion_targets() {
    echo "${XDG_DATA_HOME:-$HOME/.local/share}/bash-completion/completions/manifest"
    echo "$HOME/.zsh/completions/_manifest"
}

# Every shell-completion file ANY Manifest version may have installed, across
# channels — for uninstall to remove "everything, brew or manual". Adds the
# Homebrew-prefix completion paths to the manual set; those same brew-prefix
# paths are also where pre-2026 manual installs wrote completions (before they
# moved to the user-writable locations above — see install-cli.sh history), so
# sweeping them covers that legacy manual layout too.
manifest_install_paths_completion_targets() {
    manifest_install_paths_user_completion_targets
    command -v brew >/dev/null 2>&1 || return 0
    local prefix
    prefix="$(brew --prefix 2>/dev/null || true)"
    [ -n "$prefix" ] || return 0
    echo "$prefix/etc/bash_completion.d/manifest"
    echo "$prefix/share/zsh/site-functions/_manifest"
}

# --- Config and runtime data ------------------------------------------------

manifest_install_paths_config_files() {
    echo "$HOME/.manifestrc"
    echo "$HOME/.manifest-cli.conf"
    echo "$HOME/.config/manifest-cli"
    manifest_install_paths_user_global_config
}

# Cache-sweep-safe roots only. The runtime-cleanup module reads exclusively
# from here; plugin data dirs are intentionally excluded so opportunistic
# cleanup cannot touch user-owned plugin state.
manifest_install_paths_cache_dirs() {
    local tmpdir_cache="${TMPDIR:-/tmp}/manifest-cli"
    echo "$tmpdir_cache"
    [ "/tmp/manifest-cli" != "$tmpdir_cache" ] && echo "/tmp/manifest-cli"
    return 0
}

# Scratch directory for short-lived temp files. Every site that previously
# called raw `mktemp` should funnel through here so the TTL-gated cache
# sweep ([[runtime-cleanup]]) eventually collects leaked files instead of
# stranding them in the system $TMPDIR where the sweep cannot reach.
#
# Sites that need a same-filesystem atomic-replace temp (write-then-mv) are
# the exception: they must use `mktemp "${target}.XXXXXX"` next to the
# target. See modules/fleet/manifest-fleet-detect.sh:1501 for the canonical
# example.
manifest_make_scratch_path() {
    local purpose="${1:-misc}"
    local root="${TMPDIR:-/tmp}/manifest-cli"
    local dir="${root}/scratch/${purpose}"
    mkdir -p "$dir" 2>/dev/null || return 1
    echo "$dir"
}

# Plugin-declared data dirs. Each cli-plugin under
# ${MANIFEST_CLI_CLOUD_DIR:-$HOME/.manifest-cloud}/cli-plugins/ may ship a
# sibling <name>.data-dirs file listing absolute paths it owns at runtime, so
# uninstall can name plugin-owned state without hardcoding plugin internals.
# Per-line format: absolute path; literal $HOME is the only allowed
# substitution; '#' starts a comment; paths must be under $HOME/, with no `.`
# or `..` component (`$HOME/../other` passed the prefix test and named a
# folder outside the home folder) and no tab.
#
# These are the user's state, not a cache: nothing sweeps them, and uninstall
# decides each one in manifest_install_paths_uninstall_state_plan.
manifest_install_paths_plugin_data_dirs() {
    local path declared_in
    while IFS=$'\t' read -r path declared_in; do
        [ -n "$path" ] && printf '%s\n' "$path"
    done < <(_manifest_install_paths_plugin_data_declarations)
}

# The same paths, each followed by a tab and the file that declares it, so
# the uninstall plan can say who asked. A tab or a newline in the declaring
# file's own path is shown as `?`.
_manifest_install_paths_plugin_data_declarations() {
    [ -n "$HOME" ] || return 0
    local plugins_dir="${MANIFEST_CLI_CLOUD_DIR:-$HOME/.manifest-cloud}/cli-plugins"
    [ -d "$plugins_dir" ] || return 0
    local manifest line path shown
    while IFS= read -r manifest; do
        shown="${manifest//$'\t'/?}"
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%%#*}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [ -n "$line" ] || continue
            path="${line//\$HOME/$HOME}"
            case "$path" in
                *$'\t'*) continue ;;
                */./*|*/../*|*/.|*/..) continue ;;
            esac
            case "$path" in "$HOME"/*) printf '%s\t%s\n' "$path" "$shown" ;; esac
        done < "$manifest"
    done < <(find "$plugins_dir" -type f -name '*.data-dirs' 2>/dev/null | sort)
}

# --- Shell profile cleanup --------------------------------------------------

manifest_install_paths_shell_profiles() {
    echo "$HOME/.zshrc"
    echo "$HOME/.zprofile"
    echo "$HOME/.zsh_profile"
    echo "$HOME/.bashrc"
    echo "$HOME/.bash_profile"
    echo "$HOME/.profile"
}

# --- Destructive-target sandbox tripwire -----------------------------------
#
# Every code path that destroys install footprint (rm -rf, rm -f, sudo rm,
# brew uninstall, profile rewrite) must call this predicate before acting.
#
# Always refuses obviously-catastrophic targets (empty, system roots, $HOME
# itself). Beyond that it enforces SANDBOX CONFINEMENT: when running in a test
# or sandbox context — under bats (BATS_TEST_TMPDIR set) OR a plain run whose
# HOME is a temp dir (manifest_install_paths_home_looks_sandboxed) — destructive
# ops must stay inside the sandbox tree. A target outside it is refused, so a
# test (or a careless manual repro) cannot delete real-system files such as
# /opt/homebrew/bin/manifest. That confinement refusal returns 3 ("sandbox
# skip") — a distinct non-zero code callers may treat as a protective skip
# rather than a hard failure; the catastrophic-target refusals above return 1.
#
# To override (exceedingly rare), export MANIFEST_CLI_ALLOW_DESTRUCTIVE_TEST_ESCAPE=1.
# A loud stderr warning is emitted in that case so it cannot be enabled silently.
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

# Heuristic: is $HOME a throwaway sandbox (a temp dir) rather than a real user
# home? A genuine uninstall runs against the user's actual home; only tests and
# ad-hoc sandboxes redirect HOME into a temp tree. This matters specifically for
# brew: brew operations are GLOBAL (HOME-independent), so a redirected HOME gives
# a false sense of isolation — `brew uninstall` from a fake HOME still hits the
# host's real install (this is exactly how a manual repro once removed the real
# Homebrew manifest). A sandboxed HOME is therefore a strong signal that a brew
# mutation is unintended, so the brew tripwire refuses it regardless of bats.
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

# Tripwire for brew (no path argument — brew mutations are global). Refuse all
# brew-uninstall/untap calls when running under bats OR against a sandboxed HOME
# (see manifest_install_paths_home_looks_sandboxed), unless the escape hatch is
# set. The HOME check is what makes this hold for any invocation — a plain
# `bash` run against a temp HOME, not just bats — so a real Homebrew install can
# never be removed from a fake home.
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

# Matches any shell-profile line that:
#   - exports a Manifest-owned variable (current or legacy namespace)
#   - prepends .manifest-cli or .local/bin to PATH (installer-style)
#   - sources a file inside an install folder. It used to be any sourced path
#     containing "manifest", which took a user's own `source ~/dotfiles/manifest-aliases.sh`
#     out of the profile; no release ever wrote a source line (TRACKER §3(g))
#
# Legacy-cleanup exception: the export pattern intentionally matches the bare
# Manifest prefix used before namespacing, so uninstall sweeps stale exports
# from pre-namespace installs. All non-uninstall code must scope to the
# MANIFEST_CLI namespace.
#
# The user-bin PATH line is matched exactly as configure_path in install-cli.sh
# writes it: `export PATH="<that directory, expanded>:$PATH"`. It used to be any
# `export PATH=…\.local/bin…PATH`, which also took a user's own
# `export PATH="$HOME/.local/bin:$PATH"` — the line pipx and many other tools
# need — out of the profile on every install and uninstall (TRACKER §3(g)).
manifest_install_paths_profile_line_regex() {
    local bin_ere
    bin_ere="$(printf '%s' "$(manifest_install_paths_user_bin_dir)" | sed 's/[][\.*^$(){}?+|/]/\\&/g')"
    printf '%s\n' "^[[:space:]]*(export[[:space:]]+MANIFEST_[A-Z_]+=|export[[:space:]]+PATH=.*\\.manifest-cli|export[[:space:]]+PATH=\"${bin_ere}:\\\$PATH\"[[:space:]]*\$|(\\.|source)[[:space:]]+.*(/\\.manifest-cli|/usr/local/share/manifest-cli|/opt/manifest-cli)/)"
}

# Permission bits of a path, octal, from GNU or BSD stat; returns 1 when
# neither can say. Shared by install-cli.sh and the profile rewrite below.
# Both dialects are tried because the wrong one exits non-zero on the other
# platform: GNU/busybox is `stat -c %a`, BSD/macOS is `stat -f %Lp`. GNU's `-f`
# means --file-system and prints unrelated numbers, so the digit check is what
# makes the fallback safe. A twin of manifest_file_mode (manifest-shared-utils.sh).
manifest_install_paths_file_mode() {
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

# Canonical implementation of the shell-profile sweep. Both install-cli.sh
# and modules/system/manifest-uninstall.sh delegate here so the regex,
# tripwire, backup-naming, and cmp-then-mv pattern have a single home.
#
# Arguments:
#   quiet=0|1     when 1, suppress the per-profile "Cleaned" line and the
#                 "No entries found" summary (uninstall caller wants the
#                 echoes; install caller prints its own banner)
#   unset_env=0|1 when 1, additionally unset MANIFEST_-prefixed env vars in this
#                 process (uninstall semantics; legacy-prefix sweep). When
#                 0, leave the process env alone (install semantics — the
#                 installer relies on these vars during its own run).
#
# Callers should print their own banner (this function does not). Emits
# plain `echo` output for the per-profile lines so it has zero dependency
# on the print_* helpers defined in install-cli.sh.
manifest_install_paths_cleanup_profile_entries() {
    local quiet="${1:-0}"
    local unset_env="${2:-0}"

    local removed_count=0
    local profile_regex
    profile_regex="$(manifest_install_paths_profile_line_regex)"

    # The rewrite lands the way every write onto a user-owned file must
    # (TRACKER §3(g)): staged BESIDE the profile, never in the shared scratch
    # dir — on Linux that is a world-visible /tmp path whose owner could swap
    # the staged file between the compare and the rename, putting arbitrary
    # content into ~/.zshrc — with the profile's own mode reapplied (mktemp is
    # 0600), a filter failure refused rather than renamed over the profile,
    # and the backup and the rename both checked. A warning is printed even
    # when quiet: a profile left unchanged must never look cleaned.
    local profile_file backup_file temp_file mode filter_status
    while IFS= read -r profile_file; do
        [ -n "$profile_file" ] || continue
        [ -f "$profile_file" ] || continue
        if ! manifest_install_paths_assert_destructive_target_safe "$profile_file" "profile-rewrite"; then
            continue
        fi
        # Nothing of ours in it: leave it alone. Comparing the filtered copy
        # instead reported a profile with no final newline as cleaned, because
        # grep adds one. Exit 1 is "no match"; 2 or more is a read failure,
        # which must not pass as one.
        filter_status=0
        grep -q -E "$profile_regex" "$profile_file" 2>/dev/null || filter_status=$?
        if [ "$filter_status" -eq 1 ]; then
            continue
        elif [ "$filter_status" -gt 1 ]; then
            echo "  ⚠️  Could not read $profile_file (grep exit $filter_status) — left unchanged"
            continue
        fi
        # A profile that is a link (a dotfiles checkout, say) is not rewritten.
        # The rename would replace the link with a regular file, leave the line
        # in the file the link points to, and stat would read the link's own
        # mode: 755 on macOS, 777 on Linux, so a world-writable profile.
        if [ -L "$profile_file" ]; then
            echo "  ⚠️  $profile_file is a link — left unchanged; remove Manifest's lines from the file it points to"
            continue
        fi
        if ! mode="$(manifest_install_paths_file_mode "$profile_file")"; then
            echo "  ⚠️  Could not read permissions of $profile_file — left unchanged"
            continue
        fi
        if ! temp_file="$(mktemp "${profile_file}.manifest-rewrite.XXXXXX" 2>/dev/null)"; then
            echo "  ⚠️  Could not stage rewrite beside $profile_file — left unchanged"
            continue
        fi

        filter_status=0
        grep -v -E "$profile_regex" "$profile_file" > "$temp_file" || filter_status=$?
        # grep exits 1 when it selected nothing (every line was ours): an
        # emptied profile is a legitimate result. 2 or more is a real read or
        # write failure, and its output is partial.
        if [ "$filter_status" -gt 1 ]; then
            rm -f "$temp_file"
            echo "  ⚠️  Rewrite of $profile_file failed (grep exit $filter_status) — left unchanged"
            continue
        fi
        if cmp -s "$profile_file" "$temp_file"; then
            rm -f "$temp_file"
            continue
        fi
        if ! chmod "$mode" "$temp_file" 2>/dev/null; then
            rm -f "$temp_file"
            echo "  ⚠️  Could not set mode $mode on the rewrite of $profile_file — left unchanged"
            continue
        fi
        backup_file="${profile_file}.manifest-backup-$(date +%Y%m%d-%H%M%S)"
        if ! cp -p "$profile_file" "$backup_file" 2>/dev/null; then
            rm -f "$temp_file"
            echo "  ⚠️  Could not back up $profile_file — left unchanged"
            continue
        fi
        if ! mv -f "$temp_file" "$profile_file" 2>/dev/null; then
            rm -f "$temp_file"
            echo "  ⚠️  Could not replace $profile_file — left unchanged (backup: $backup_file)"
            continue
        fi
        if [ "$quiet" != "1" ]; then
            echo "  ✅ Cleaned: $profile_file (backup: $backup_file)"
        fi
        removed_count=$((removed_count + 1))
    done < <(manifest_install_paths_shell_profiles)

    if [ "$quiet" != "1" ]; then
        if [ $removed_count -eq 0 ]; then
            echo "  No Manifest CLI entries found in shell profiles"
        else
            echo "  ✅ Cleaned $removed_count shell profile(s) — restart your terminal to apply"
        fi
    fi

    # Best-effort in-process unset (uninstall semantics; legacy-prefix sweep).
    # Legacy-cleanup exception: matches both the current MANIFEST_CLI
    # namespace and the bare Manifest prefix used before namespacing. New
    # code must scope to MANIFEST_CLI; only uninstall paths broaden the
    # pattern.
    if [ "$unset_env" = "1" ]; then
        # Prefix expansion, not `env | grep | cut`. The old form had three
        # faults, all of the class recorded in TRACKER §12c: it shelled out to a
        # PATH-resolved `env`; `[A-Z_]+` silently skipped every name containing
        # a DIGIT; and a value carrying a newline produced continuation lines
        # that could themselves match the pattern and unset a name the user
        # never set. Quoted, so IFS cannot split a name. Expanding the list
        # before the loop starts makes unsetting while iterating safe.
        #
        # The EXPORT filter is the load-bearing line, and dropping it is a
        # defect this function already shipped once in review. `env` lists only
        # EXPORTED names; `${!MANIFEST_@}` lists every shell variable with the
        # prefix. Measured under a full runtime load: 6 exported names against
        # 156 total, of which 70 are `readonly` module constants
        # (`manifest-discovery.sh:20` and friends). `unset` on a readonly fails,
        # and under `set -e` that aborted the whole uninstall partway — after
        # the binary was gone and before "uninstalled successfully". Keeping
        # only names with the export attribute (`x`) reproduces `env`'s scope on
        # every variable shape present in this tree — NOT in general: bash sets
        # `x` on arrays too (`declare -ax` passes this test while `env` lists
        # nothing), and there are zero such declarations here today.
        #
        # Two honest caveats about the OTHER two lines, so nobody mistakes them
        # for load-bearing. Measured: readonly+exported is **0** in the real
        # sweep, so the `r` skip is inert in production and is defence against a
        # shape the tree does not currently have; and deleting `|| true` leaves
        # both guards green for the same reason. Both stay so the documented
        # best-effort contract still holds if the export filter is ever relaxed.
        local var decl
        for var in "${!MANIFEST_@}"; do
            decl="$(declare -p "$var" 2>/dev/null || true)"
            decl="${decl#declare }"
            decl="${decl%% *}"
            [[ "$decl" == -*x* ]] || continue
            [[ "$decl" == -*r* ]] && continue
            unset "$var" || true
        done
    fi

    return 0
}
