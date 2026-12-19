#!/bin/bash

# =============================================================================
# Manifest Ship Module (v42 redesign)
# =============================================================================
#
# Implements: manifest ship repo|fleet <patch|minor|major|revision> [--local]
#
# PURPOSE:
#   Publish a release — version bump, docs, commit, tag, push, tap formula.
#   Highest consequence command in the CLI.
#
# KEY CHANGES from pre-v42:
#   - "manifest ship <type>" (old) -> "manifest ship repo <type>"
#   - "manifest prep <type>" (old local preview) -> "manifest ship repo <type> --local"
#   - Fleet release syntax is "manifest ship fleet <type>"
#
# COMMANDS:
#   manifest ship repo <type>           Full release (tag + push + tap formula)
#   manifest ship repo <type> --local   Local-only (no tag, no push)
#                                       (an unfinished release is finished by this
#                                       same command: it plans the finish first)
#   manifest ship fleet <type>          Coordinated fleet release
#   manifest ship fleet <type> --local  Coordinated fleet local-only
#
# DEPENDENCIES:
#   - manifest-orchestrator.sh (manifest_ship_workflow)
#   - manifest-fleet.sh (fleet_ship)
# =============================================================================

# Guard against multiple sourcing
if [[ -n "${_MANIFEST_SHIP_LOADED:-}" ]]; then
    return 0
fi
_MANIFEST_SHIP_LOADED=1

# -----------------------------------------------------------------------------
# Single-flight per-repo lock
# -----------------------------------------------------------------------------
# Serialize concurrent `manifest ship repo ... -y` runs in the SAME repo so two
# invocations (e.g. a human + a CI runner) cannot race on the VERSION bump, tag
# creation, or push and leave a half-shipped repo. The fleet lock guards only
# the FLEET apply path; this protects the direct repo path. We deliberately
# REUSE the battle-tested fleet lock primitives (atomic mkdir mutex, PID +
# process-start-token + same-host liveness, race-safe stale reclaim, TOCTOU
# grace) rather than inventing a second locking scheme — they are defined in
# manifest-fleet.sh, which is sourced before this module in the same process.

# The lock key describes the shared Git state, which includes tags and refs.
# Linked worktrees must contend even when their working directories differ.
_manifest_repo_lock_dir_path() {
    local root_key hash
    root_key="$(_manifest_repo_lock_git_root)"
    hash="$(printf '%s' "$root_key" | _manifest_hash_short)"
    printf '%s/repo-%s.lock.d' "$(manifest_install_paths_locks_dir)" "${hash:0:16}"
}

# Canonical path used for both the lock key and the held-lock marker.
_manifest_repo_lock_git_root() {
    local repo_root common_dir
    repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    if common_dir="$(git -C "$repo_root" rev-parse --git-common-dir 2>/dev/null)"; then
        [[ "$common_dir" == /* ]] || common_dir="$repo_root/$common_dir"
        if common_dir="$(cd "$common_dir" 2>/dev/null && pwd -P)"; then
            # Keep the lock key already used for ordinary checkouts across an
            # upgrade. Their linked worktrees resolve to the same .git here.
            [[ "${common_dir##*/}" != .git ]] || common_dir="${common_dir%/.git}"
            printf '%s' "${common_dir:-/}"
            return 0
        fi
    fi
    common_dir="$(cd "$repo_root" 2>/dev/null && pwd -P)" || common_dir="$repo_root"
    printf '%s' "$common_dir"
}

# Guard: should a `manifest ship repo` APPLY acquire the per-repo lock?
# Returns 0 (yes, lock) by default; returns 1 (no, SKIP) for the nested cases
# where the parent already holds a lock and re-acquiring would DEADLOCK:
#   1. Fleet child: the fleet acquires the member's repo lock before dispatch.
#      It passes the matching MANIFEST_CLI_REPO_LOCK_HELD key into the member.
#   2. Follow-up patch: a ship re-invokes `ship repo patch -y` with
#      MANIFEST_CLI_SHIP_FOLLOWUP_PATCH_ACTIVE set while the PARENT is still
#      inside manifest_ship_workflow holding THIS repo's lock — the child would
#      self-deadlock on the same lock dir.
# An audit source describes who initiated the operation and grants no lock exemption.
_manifest_ship_repo_should_lock() {
    [[ -z "${MANIFEST_CLI_SHIP_FOLLOWUP_PATCH_ACTIVE:-}" ]] || return 1
    if [[ -n "${MANIFEST_CLI_REPO_LOCK_HELD:-}" ]]; then
        [[ "${MANIFEST_CLI_REPO_LOCK_HELD}" != "$(_manifest_repo_lock_git_root)" ]] || return 1
    fi
    return 0
}

# Acquire the per-repo single-flight lock for the current repo's APPLY path,
# unless an exemption applies. Must run in the CALLER's shell (not a command
# substitution) so the mkdir lock, the exported MANIFEST_CLI_REPO_LOCK_HELD
# marker, and the lock-dir handoff all persist for the caller.
#   - Exits 0 with _MANIFEST_CLI_SHIP_REPO_LOCK_DIR="" when exempt (no lock taken).
#   - Exits 0 with _MANIFEST_CLI_SHIP_REPO_LOCK_DIR=<dir> when the lock is held;
#     the caller wires a release trap on that dir and clears the global.
#   - Exits 1 on acquire failure (holder + path already printed).
_manifest_ship_repo_lock_acquire() {
    _MANIFEST_CLI_SHIP_REPO_LOCK_DIR=""
    if ! _manifest_ship_repo_should_lock; then
        return 0
    fi
    local lock_dir
    lock_dir="$(_manifest_repo_lock_dir_path)"
    # _fleet_lock_acquire surfaces the holder identity + lock path on failure,
    # but its banner names "fleet ship". Add a repo-scoped line so the operator
    # sees the correct context (another `ship repo` is in progress here).
    if ! _fleet_lock_acquire "$lock_dir"; then
        log_error "Another 'manifest ship repo' is already applying in this repository."
        if [ -r "$lock_dir/holder" ]; then
            log_error "  Lock holder: $(tr '\n' ' ' < "$lock_dir/holder" 2>/dev/null)"
        fi
        log_error "  Lock: $lock_dir"
        return 1
    fi
    MANIFEST_CLI_REPO_LOCK_HELD="$(_manifest_repo_lock_git_root)"
    export MANIFEST_CLI_REPO_LOCK_HELD
    _MANIFEST_CLI_SHIP_REPO_LOCK_DIR="$lock_dir"
    return 0
}

manifest_ship_preview_next_version() {
    local increment_type="$1"
    local repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"

    if [[ -f "$repo_root/VERSION" ]] && declare -F get_next_version >/dev/null 2>&1; then
        (cd "$repo_root" && get_next_version "$increment_type" 2>/dev/null) || echo "unknown"
    else
        echo "unknown"
    fi
}

manifest_ship_preview_dirty_files() {
    local repo_root="${1:-${MANIFEST_CLI_PROJECT_ROOT:-$PWD}}"
    local porcelain total shown line
    porcelain="$(git -C "$repo_root" status --porcelain -uall 2>/dev/null || true)"

    if [[ -z "$porcelain" ]]; then
        echo "  - Working tree: clean; no pre-release auto-commit needed"
        return 0
    fi

    total="$(printf '%s\n' "$porcelain" | grep -c .)"
    echo "  - Working tree: $total pending file(s) would be auto-committed before release"
    shown=0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        shown=$((shown + 1))
        if [[ "$shown" -le 12 ]]; then
            echo "      ${line}"
        fi
    done <<< "$porcelain"
    if [[ "$total" -gt 12 ]]; then
        echo "      ... $((total - 12)) more"
    fi
}

manifest_ship_preview_join_items() {
    local count="$#"
    local i=1
    local item

    for item in "$@"; do
        if [[ "$i" -gt 1 ]]; then
            if [[ "$count" -eq 2 ]]; then
                printf ' and '
            elif [[ "$i" -eq "$count" ]]; then
                printf ', and '
            else
                printf ', '
            fi
        fi
        printf '%s' "$item"
        i=$((i + 1))
    done
}

manifest_ship_preview_summary() {
    local repo_root="${1:-${MANIFEST_CLI_PROJECT_ROOT:-$PWD}}"
    local files bullets
    files="$(git -C "$repo_root" status --porcelain -uall 2>/dev/null | sed 's/^...//' || true)"

    if [[ -z "$files" ]]; then
        echo "  No pending source changes are queued for this release."
        return 0
    fi

    if declare -F manifest_git_changes_bullets_for_files >/dev/null 2>&1; then
        bullets="$(manifest_git_changes_bullets_for_files "$files")"
        manifest_ship_preview_summary_from_bullets "$bullets"
        return 0
    fi

    local total
    total="$(printf '%s\n' "$files" | grep -c .)"
    echo "  Updated ${total:-multiple} pending file(s) for this release."
}

manifest_ship_preview_summary_from_bullets() {
    local bullets="$1"
    local added=()
    local updated=()
    local other=()
    local line change

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        change="${line#- }"
        case "$change" in
            Add\ *) added+=("${change#Add }") ;;
            Update\ *) updated+=("${change#Update }") ;;
            Document\ *) updated+=("${change#Document }") ;;
            Backfill\ *) updated+=("${change#Backfill }") ;;
            Wire\ *) updated+=("${change#Wire }") ;;
            *) other+=("$change") ;;
        esac
    done <<< "$bullets"

    if [[ "${#added[@]}" -eq 0 && "${#updated[@]}" -eq 0 ]]; then
        if [[ "${#other[@]}" -gt 0 ]]; then
            printf '  %s.\n' "$(manifest_ship_preview_join_items "${other[@]}")"
        else
            echo "  No categorized release-note summary is available yet."
        fi
        return 0
    fi

    if [[ "${#added[@]}" -gt 0 ]]; then
        printf '  Added %s.\n' "$(manifest_ship_preview_join_items "${added[@]}")"
    fi
    if [[ "${#updated[@]}" -gt 0 ]]; then
        printf '  Updated %s.\n' "$(manifest_ship_preview_join_items "${updated[@]}")"
    fi
}

# Stable fingerprint of the single-repo ship plan. Computed identically in
# Refuse a repo release when the repo has no version of its own.
#
# `ship repo` reads "$repo_root/VERSION" directly, and every read falls back to
# the literal string "unknown" when the file is absent. Without this guard the
# release proceeds on that fallback: "Current version: unknown", "Next version:
# unknown", release tag "unknown", and a CHANGELOG entry for "unknown" — and
# answering -y cuts a real release keyed on that string. A missing input is a
# stop condition, not an empty value.
#
# The usual way to hit this is running `ship repo` at a **fleet root**. A fleet
# root is a git repo, but it is versioned by its own scheme: manifest.fleet.config.yaml
# declares `fleet.version_file` (e.g. FLEET_VERSION for a date-versioned fleet),
# never `VERSION`. `ship repo` releases one repo and cannot release a fleet, so
# name the command that can rather than failing dirty.
#
# NB: a fleet root is not itself a release target today — fleet-root tagging and
# CHANGELOG_FLEET.md generation are deferred (TRACKER §39). `ship fleet` releases
# the *members*. This guard therefore points at the command that does something,
# and does not imply the root itself gets tagged.
#
# ARGUMENTS:
#   $1 - repo root
# RETURNS: 0 when a usable VERSION exists; 1 (with guidance) otherwise.
manifest_ship_require_version_file() {
    local repo_root="${1:-$PWD}"
    local version_file="$repo_root/VERSION"

    # Present and non-blank is the only passing case. An empty or whitespace-only
    # VERSION yields "" rather than "unknown", which fails further downstream and
    # even less legibly.
    if [[ -f "$version_file" ]]; then
        local raw
        raw="$(tr -d '[:space:]' < "$version_file" 2>/dev/null || true)"
        [[ -n "$raw" ]] && return 0
        log_error "ship repo: $version_file is empty."
        echo "   A release needs a current version to increment from."
        echo "   Write a version (e.g. 0.1.0) or run: manifest init repo"
        return 1
    fi

    local fleet_config="$repo_root/${MANIFEST_CLI_FLEET_CONFIG_FILENAME:-manifest.fleet.config.yaml}"
    if [[ -f "$fleet_config" ]]; then
        local fleet_version_file="" fleet_scheme=""
        if declare -F _fleet_root_version_name >/dev/null 2>&1; then
            # The one reader of fleet.version_file (§77(c)); this is a message,
            # but a message that names a different file than the loader reads
            # is how the two-readers shape starts.
            fleet_version_file="$(MANIFEST_CLI_FLEET_CONFIG_FILE="$fleet_config" _fleet_root_version_name "$repo_root" 2>/dev/null || echo "FLEET_VERSION")"
        elif declare -F get_yaml_value >/dev/null 2>&1; then
            fleet_version_file="$(get_yaml_value "$fleet_config" ".fleet.version_file" "FLEET_VERSION" 2>/dev/null || echo "FLEET_VERSION")"
        fi
        if declare -F get_yaml_value >/dev/null 2>&1; then
            fleet_scheme="$(get_yaml_value "$fleet_config" ".fleet.versioning" "" 2>/dev/null || echo "")"
        fi
        log_error "ship repo: this is a fleet root, not a single repo."
        echo "   It has no VERSION file; it is versioned as a fleet by '${fleet_version_file:-FLEET_VERSION}'${fleet_scheme:+ (scheme: $fleet_scheme)}."
        echo "   Config: $fleet_config"
        echo ""
        echo "   Release the fleet's members instead:"
        echo "     manifest ship fleet <patch|minor|major|revision>"
        echo ""
        echo "   To release one member, run ship repo from that member's directory."
        return 1
    fi

    log_error "ship repo: no VERSION file in $repo_root."
    echo "   ship repo releases a single repo and needs a VERSION file to increment."
    echo "   Create the release scaffold:  manifest init repo"
    echo "   Or run from the repo you meant to release."
    return 1
}
export -f manifest_ship_require_version_file

# preview and apply so the two can be compared (and so the future apply-event
# audit log can record exactly which plan was applied).
# The version pair this run will move BETWEEN, echoed as "current<TAB>next".
#
# ONE derivation for the plan fingerprint and the preview block, because they
# disagreed: both read the working VERSION as "current", which is wrong on a
# tree where a previous run already bumped it and stopped before committing —
# an interrupted ship, or a paused documentation handoff (§78). The preview then
# reported 1.2.4 -> 1.2.5 for a run that will actually commit 1.2.4, and staged
# a fingerprint the apply could never match. On such a tree the committed
# VERSION is "current" and the working VERSION is "next", which is exactly what
# manifest_ship_repo_pretag_state already decided.
_manifest_ship_plan_versions() {
    local increment_type="$1"
    local repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    local current next
    # Brace-group the redirection: 2>/dev/null on the bare command silences tr's
    # stderr, not the SHELL's "No such file or directory" for a failed input
    # redirection, so a missing VERSION leaked a raw error path to the terminal.
    current="$({ tr -d '[:space:]' < "$repo_root/VERSION"; } 2>/dev/null || echo "unknown")"

    if declare -F manifest_ship_repo_pretag_state >/dev/null 2>&1; then
        local state resumed committed
        state="$(manifest_ship_repo_pretag_state "$increment_type" 2>/dev/null || true)"
        case "$state" in
            resume-in-place\|*)
                resumed="${state#resume-in-place|}"; resumed="${resumed%%|*}"
                committed="$(git -C "$repo_root" show HEAD:VERSION 2>/dev/null | tr -d '[:space:]' || true)"
                if [ -n "$resumed" ] && [ -n "$committed" ]; then
                    printf '%s\t%s' "$committed" "$resumed"
                    return 0
                fi
                ;;
        esac
    fi

    next="$(manifest_ship_preview_next_version "$increment_type")"
    printf '%s\t%s' "$current" "$next"
}

manifest_ship_repo_plan_fingerprint() {
    local increment_type="$1"
    local local_only="$2"
    local current next tag pair
    pair="$(_manifest_ship_plan_versions "$increment_type")"
    current="${pair%%$'\t'*}"
    next="${pair#*$'\t'}"
    if [[ "$next" != "unknown" ]] && declare -F manifest_release_tag_name >/dev/null 2>&1; then
        tag="$(manifest_release_tag_name "$next")"
    else
        tag="v${next#v}"
    fi
    manifest_plan_fingerprint "ship-repo" "$increment_type" "$local_only" "$current" "$next" "$tag"
}

manifest_ship_preview_plan() {
    local increment_type="$1"
    local local_only="$2"
    local repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    local current_version next_version tag_name _pair

    _pair="$(_manifest_ship_plan_versions "$increment_type")"
    current_version="${_pair%%$'\t'*}"
    next_version="${_pair#*$'\t'}"
    if [[ "$next_version" != "unknown" ]] && declare -F manifest_release_tag_name >/dev/null 2>&1; then
        tag_name="$(manifest_release_tag_name "$next_version")"
    elif [[ "$next_version" != "unknown" ]]; then
        tag_name="v${next_version#v}"
    else
        tag_name="unknown"
    fi

    if [[ "$local_only" == "true" ]]; then
        echo "Ship repo preview (local)"
    else
        echo "Ship repo preview"
    fi
    echo "================="
    local plan_fingerprint
    plan_fingerprint="$(manifest_ship_repo_plan_fingerprint "$increment_type" "$local_only")"
    manifest_plan_render_field "Release type" "$increment_type"
    manifest_plan_render_field "Current version" "$current_version"
    manifest_plan_render_field "Next version" "$next_version"
    manifest_plan_render_field "Release tag" "$tag_name"
    manifest_plan_render_fingerprint_line "$plan_fingerprint"
    manifest_plan_render_field "Writes" "none in preview mode"
    # Stash the fingerprint the user is reading so a later apply can warn if the
    # plan drifted between this preview and that apply (CLI tracker §2.2).
    manifest_plan_fingerprint_persist "ship-repo" "$plan_fingerprint" "$repo_root"
    # §44(1): the programs configuration names — the release gate, the doc-review
    # and release-notes providers — disclosed HERE, in the preview of the one
    # command that runs them. The apply header disclosed them; this preview
    # renders its own plan block and never called the disclosure, so the
    # dry-run stayed silent about exactly what §44(1) set out to disclose.
    manifest_execution_disclose_programs
    # The documentation handoff changes where this run STOPS, so it is
    # disclosed beside the programs, in the same preview, by the same renderer
    # the apply header uses.
    if declare -F manifest_handoff_disclose >/dev/null 2>&1; then
        local _ho_replay="manifest ship repo $increment_type"
        [[ "$local_only" == "true" ]] && _ho_replay="$_ho_replay --local"
        manifest_handoff_disclose "$_ho_replay -y"
    fi
    echo ""

    echo "What's new"
    echo "----------"
    manifest_ship_preview_summary "$repo_root"
    echo ""
    manifest_ship_preview_dirty_files "$repo_root"
    echo "  - VERSION: update $current_version -> $next_version"
    if declare -F manifest_version_sync_report_unusable >/dev/null 2>&1 \
        && manifest_version_sync_report_unusable 2>&1; then
        # The reason is on the line above; the apply refuses on it before
        # writing anything (TRACKER §2(c)).
        echo "  - version.sync: NOT applied — the list cannot be read, and the apply will refuse"
    elif declare -F _manifest_version_sync_targets >/dev/null 2>&1; then
        local _sync_target
        while IFS= read -r _sync_target; do
            [ -n "$_sync_target" ] && echo "  - ${_sync_target}: sync version field -> $next_version (version.sync)"
        done < <(_manifest_version_sync_targets 2>/dev/null)
    fi
    # A pending handoff means the CHANGELOG in the tree is the driver's work and
    # this run will NOT regenerate it — saying otherwise would describe the
    # opposite of what the apply does.
    local _ho_pending=""
    if declare -F manifest_handoff_pending >/dev/null 2>&1; then
        _ho_pending="$(manifest_handoff_pending "$repo_root")"
    fi
    if [ -n "$_ho_pending" ]; then
        echo "  - CHANGELOG.md: keep the handoff edits for $next_version (NOT regenerated) and verify them"
    else
        echo "  - CHANGELOG.md: prepend the $next_version release entry"
    fi
    echo "  - README.md and docs/INDEX.md: refresh displayed current-version metadata when needed"
    echo "  - docs/: regenerate release documentation and command/reference indexes"
    echo "  - $(manifest_docs_archive_folder_rel 2>/dev/null || echo zArchive/docs)/: archive superseded release/changelog artifacts according to docs.retain"
    # The one-time move to one archive root (§142) runs in this ship's cleanup;
    # the same function plans it here, so preview and apply cannot disagree.
    if declare -F manifest_docs_archive_migrate >/dev/null 2>&1; then
        local _archive_moves
        _archive_moves="$(manifest_docs_archive_migrate "$repo_root" plan 2>/dev/null || true)"
        if [ -n "$_archive_moves" ]; then
            echo "  - $(manifest_docs_archive_folder_legacy)/: move into $(manifest_docs_archive_folder_rel)/ (one archive root):"
            printf '%s\n' "$_archive_moves" | sed 's/^ */      /'
        fi
    fi
    echo "  - Documentation review: inspect changed source/docs before release commits"
    if [ -n "$_ho_pending" ]; then
        echo "  - Documentation handoff: verify the edits for $next_version, then commit (brief: $(printf '%s' "$_ho_pending" | cut -f4))"
    elif declare -F manifest_handoff_should_pause >/dev/null 2>&1 && manifest_handoff_should_pause; then
        echo "  - Documentation handoff: PAUSE before the release commit (exit ${MANIFEST_CLI_SHIP_HANDOFF_PAUSED_EXIT_CODE:-4}); the CHANGELOG entry is a skeleton for the driver to finish"
    fi
}

manifest_ship_repo_identity_notice() {
    local repo_root="${1:-${MANIFEST_CLI_PROJECT_ROOT:-$PWD}}"

    if declare -F manifest_repo_identity_block >/dev/null 2>&1; then
        manifest_repo_identity_block "$repo_root"
    else
        echo "Repo identity"
        echo "-------------"
        echo "  Git root:     $(git -C "$repo_root" rev-parse --show-toplevel 2>/dev/null || echo "$repo_root")"
        echo "  Target:       this Git repository only"
    fi
    echo ""
}

manifest_ship_repo_preview_preflight_notice() {
    echo ""
    echo "DRY RUN COMPLETE: APPLY PREFLIGHT WAS NOT RUN"
    echo "  Preview mode did not touch .git or test Git metadata writes."
    echo "  When you rerun with -y, Manifest checks Git metadata write access before changing files."
    echo "  Depending upon your IDE or agent, you may see a brief failure before an elevated script completes the job."
}

# `ship repo resume` and `ship fleet resume` were removed. An unfinished release
# is now finished by the ordinary ship, which plans it first and applies only
# with -y — the removed verb at repo scope applied with no -y at all. The word
# is refused by name, with its replacement, rather than as an unknown option.
#   $1 scope: repo | fleet
_manifest_ship_resume_removed() {
    local scope="$1"
    log_error "'manifest ship $scope resume' was removed: an unfinished release is finished by the ordinary ship."
    log_error "Run the release command you would run next. When a release is unfinished its plan says so, and -y finishes it without bumping:"
    echo "  manifest ship $scope patch        (the plan)" >&2
    echo "  manifest ship $scope patch -y     (finish it)" >&2
    # The case the people most likely to type this word are in: no in-flight
    # record, so no plan shows the release. A release started by an older
    # Manifest is one way to have none; a fresh clone and a removed record are
    # others, so the message states the fact and not a cause.
    local where=""
    [[ "$scope" == "fleet" ]] && where=", in each member it applies to"
    echo "If the plan does not show it, Manifest holds no record of an unfinished release there (one started by an older Manifest leaves none). Push it by hand${where}:" >&2
    echo "  git push origin <branch> <tag>" >&2
    echo "More: the Migration Guide, docs/MIGRATION.md in the Manifest CLI repository." >&2
    return 1
}

# -----------------------------------------------------------------------------
# Function: manifest_ship_repo
# -----------------------------------------------------------------------------
# Ship a single repo: version bump + docs + commit + tag + push + tap formula.
# With --local: everything except tag/push/tap publish.
#
# ARGUMENTS:
#   $1             Increment type: patch|minor|major|revision
#   --local        Local-only mode (no remote operations)
#   --interactive  Enable interactive safety prompts
# -----------------------------------------------------------------------------
manifest_ship_repo() {
    local increment_type=""
    local local_only=false
    local interactive=false
    local explain=false
    local force_bump=false
    local execution_mode="preview"
    local remaining_args=()

    if ! manifest_execution_parse execution_mode local_only remaining_args "$@"; then
        return 1
    fi
    set -- "${remaining_args[@]}"

    while [[ $# -gt 0 ]]; do
        # A conventional name (major/minor/patch/revision) or a segment number.
        # manifest_version_level is the single authority on what is addressable,
        # so this parser cannot cap the arithmetic at four segments — enumerating
        # the four words here is how the CLI and the arithmetic came to disagree
        # about which increments exist.
        if manifest_version_level "$1" >/dev/null 2>&1; then
            increment_type="$1"; shift; continue
        fi
        case "$1" in
            resume)
                # Removed (TRACKER, MIGRATION.md): it was the one mutating route
                # that applied without -y. Refused by name rather than as an
                # unknown option, so the replacement is on the screen.
                _manifest_ship_resume_removed "repo"
                return 1
                ;;
            --interactive) interactive=true; shift ;;
            --force-bump) force_bump=true; shift ;;
            --explain) explain=true; shift ;;
            --help)
                _render_help \
                    "manifest ship repo <patch|minor|major|revision> [-y|--yes] [--dry-run] [--local] [--force-bump] [--interactive]" \
                    "Preview or publish a release: version bump, docs, commit, tag, push." \
                    "Options" "  patch               Increment patch version (e.g. 1.2.3 -> 1.2.4)
  minor               Increment minor version (e.g. 1.2.3 -> 1.3.0)
  major               Increment major version (e.g. 1.2.3 -> 2.0.0)
  revision            Increment revision (e.g. 1.2.3 -> 1.2.3.1)
  --dry-run           Explicit preview; no writes, commits, tags, or pushes
  -y, --yes           Apply the release plan
  --local             With -y, local only — no tag, push, or Homebrew update
  --interactive       Enable interactive safety prompts
  --force-bump        Bump, commit, and push even with no changes since the last
                      tag (forward-only — new commit + tag; never rewrites history).
                      Also the way to leave an unfinished release as it is
  --explain           Show the built-in recipe definition without running it" \
                    "Unfinished releases" "  A release whose ship stopped after it created the tag (a failed push, a
  failed post-push gate or formula publish, a killed run) is finished by this
  same command: the plan says so, and -y finishes it without bumping. Run it
  again for the next release." \
                    "Examples" "  manifest ship repo patch
  manifest ship repo patch -y
  manifest ship repo minor --local -y
  manifest ship repo patch --force-bump -y
  manifest ship repo major --interactive -y"
                return 0
                ;;
            *)
                # When version.components itself cannot be read, no increment
                # name resolves and every one of them lands here. Say that,
                # rather than calling `minor` an unknown option under a usage
                # line that lists it (TRACKER §2(c)). Placed here and not ahead
                # of the loop so `--help` still prints help.
                if manifest_version_components_report_unusable; then
                    return 1
                fi
                _render_help_error \
                    "Unknown option: $1" \
                    "manifest ship repo <patch|minor|major|revision> [--local] [--interactive]"
                return 1
                ;;
        esac
    done

    if [[ -z "$increment_type" ]]; then
        _render_help_error \
            "ship repo requires a release type" \
            "manifest ship repo <patch|minor|major|revision> [--local] [--interactive]"
        return 1
    fi

    if [[ "$explain" == "true" ]]; then
        manifest_recipe_explain_command "ship" "repo" "$increment_type"
        return $?
    fi

    local replay_command="manifest ship repo $increment_type"
    [[ "$local_only" == "true" ]] && replay_command="$replay_command --local"

    if ! manifest_repo_scope_require_git "$replay_command"; then
        return 1
    fi

    if ! manifest_ship_require_version_file "$MANIFEST_CLI_PROJECT_ROOT"; then
        return 1
    fi

    # An unfinished release of the current VERSION takes the run. It is decided
    # here, ahead of the "nothing to release" gate, because a release stranded
    # after its tag IS a clean tree at its tag: that gate would call it done.
    # --force-bump is the explicit way to leave it and cut the next release;
    # --local cannot finish anything (finishing is a push), so it refuses.
    local run_kind="release"
    local uf_code="" uf_version="" uf_tag="" uf_stopped="" uf_log=""
    if declare -F manifest_ship_repo_unfinished >/dev/null 2>&1; then
        IFS='|' read -r uf_code uf_version uf_tag uf_stopped uf_log \
            <<<"$(manifest_ship_repo_unfinished || true)"
    fi
    if [[ "$uf_code" == "unfinished" ]]; then
        if [[ "$force_bump" == "true" ]]; then
            echo "force-bump: leaving v${uf_version} unfinished (${uf_tag} stays as it is; its remaining publish steps are not run) and cutting the next release."
        elif [[ "$local_only" == "true" ]]; then
            log_error "v${uf_version} is an unfinished release (${uf_tag}, stopped at: ${uf_stopped}), and --local cannot finish it: finishing pushes."
            log_error "Finish it first:        manifest ship repo $increment_type        (shows the plan; add -y)"
            log_error "Or leave it and go on:  $replay_command --force-bump -y"
            return 1
        else
            run_kind="finish"
        fi
    fi

    # Symmetric "nothing to release" gate (parity with ship fleet's per-member
    # skip): a clean working tree already at the current release tag has nothing
    # to ship. Reuses the repo-side predicate so repo and fleet decide
    # identically. --force-bump bypasses it to cut a deliberate forward-only
    # release (new commit + tag; the bump itself becomes the change).
    if [[ "$run_kind" == "finish" ]]; then
        :
    elif [[ "$force_bump" == "true" ]]; then
        echo "force-bump: cutting a release regardless of changes since the last tag (forward-only — new commit + tag, no history rewrite)."
    else
        local _repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
        local _cur_version _cur_tag
        _cur_version="$({ tr -d '[:space:]' < "$_repo_root/VERSION"; } 2>/dev/null || echo "unknown")"
        if [[ "$_cur_version" != "unknown" ]] && declare -F manifest_release_tag_name >/dev/null 2>&1; then
            _cur_tag="$(manifest_release_tag_name "$_cur_version")"
        else
            _cur_tag="v${_cur_version#v}"
        fi
        if declare -F manifest_ship_followup_has_releasable_changes >/dev/null 2>&1 \
            && ! ( cd "$_repo_root" 2>/dev/null && manifest_ship_followup_has_releasable_changes "$_cur_tag" ); then
            echo "Nothing to release: HEAD is at ${_cur_tag} and the working tree is clean."
            # A hint, never a decision: with no in-flight record this tree is
            # "done" as far as Manifest can know. But if the tag's commit is not
            # on the upstream ref as last fetched, the release may never have
            # been pushed (one stranded by an older Manifest has no record).
            # Read locally; nothing is fetched.
            local _up_ref
            _up_ref="$(git -C "$_repo_root" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
            if [[ -n "$_up_ref" ]] \
                && git -C "$_repo_root" rev-parse -q --verify "refs/tags/${_cur_tag}^{commit}" >/dev/null 2>&1 \
                && ! git -C "$_repo_root" merge-base --is-ancestor "${_cur_tag}^{commit}" "$_up_ref" 2>/dev/null; then
                echo "  Note: ${_cur_tag} is not on ${_up_ref} as last fetched. If that release was never pushed, push it:"
                # The remote and the branch come from the branch's own config,
                # not from splitting "${_up_ref}" at a slash: a remote may be
                # named "team/hub", and a local branch may track one of another
                # name, which needs the HEAD:<branch> form.
                local _nb_branch _nb_remote _nb_merge
                _nb_branch="$(git -C "$_repo_root" branch --show-current 2>/dev/null || true)"
                _nb_remote="$(git -C "$_repo_root" config --get "branch.${_nb_branch}.remote" 2>/dev/null || true)"
                _nb_merge="$(git -C "$_repo_root" config --get "branch.${_nb_branch}.merge" 2>/dev/null || true)"
                _nb_merge="${_nb_merge#refs/heads/}"
                if [[ -z "$_nb_remote" || "$_nb_remote" == "." || -z "$_nb_merge" ]]; then
                    echo "    git push <remote> <branch> ${_cur_tag}"
                elif [[ "$_nb_merge" == "$_nb_branch" ]]; then
                    echo "    git push ${_nb_remote} ${_nb_branch} ${_cur_tag}"
                else
                    echo "    git push ${_nb_remote} HEAD:${_nb_merge} ${_cur_tag}"
                fi
            fi
            echo "  Re-run to cut a release anyway:"
            echo "    ${replay_command} --force-bump -y"
            return 0
        fi
    fi

    # Hand the force-bump intent to the pre-bump release gate (same process for a
    # direct ship; the same subshell for a fleet member). Set on every ship —
    # true or false — so a prior run's value can never leak into this one. The
    # gate pairs it with a clean+at-tag check to recognize a no-delta version
    # stamp it need not verify.
    _MANIFEST_CLI_SHIP_FORCE_BUMP="$force_bump"

    if [[ "$execution_mode" == "preview" ]]; then
        manifest_ship_repo_identity_notice "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
        if [[ "$run_kind" == "finish" ]]; then
            manifest_ship_finish_plan "$uf_version" "$uf_tag" "$uf_stopped" "$uf_log" "$replay_command"
            local _finish_fp
            _finish_fp="$(manifest_plan_fingerprint "ship-repo-finish" "$uf_version" "$uf_tag")"
            manifest_plan_render_fingerprint_line "$_finish_fp"
            # Persisted under the same key as an ordinary plan's, so the apply's
            # drift warning compares whichever plan was read last.
            manifest_plan_fingerprint_persist "ship-repo" "$_finish_fp" "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
        else
            manifest_ship_preview_plan "$increment_type" "$local_only"
        fi
        if [[ "$run_kind" == "finish" ]] && ! manifest_ship_repo_finish_eligible "$uf_version" "$uf_tag" >/dev/null 2>&1; then
            # A blocked plan is not one -y would apply; do not invite it.
            echo ""
            echo "No changes written. This plan is BLOCKED: fix the cause above, then run the plan again."
            return "$(manifest_preview_exit_code)"
        fi
        manifest_execution_footer "$(manifest_execution_replay_hint "$replay_command")"
        manifest_ship_repo_preview_preflight_notice
        # Preview-without-consent exit code: 0 by default (the historical
        # contract), or the distinct code when preview.exit_code=distinct so CI
        # wrappers can tell "previewed, awaiting consent" from a real apply.
        return "$(manifest_preview_exit_code)"
    fi

    local publish_release="true"
    if [[ "$local_only" == "true" ]]; then
        publish_release="false"
    fi

    if ! manifest_recipe_validate_command_effects \
        "ship" "repo" "$increment_type" "$execution_mode" "$local_only" "$publish_release"; then
        return 1
    fi

    # A finish has its own fingerprint — version and tag, not a version
    # transition — so a plan that showed "finish v1.2.3" and an apply that
    # would cut v1.2.4 are told apart by the same drift warning as any other.
    local plan_fingerprint
    if [[ "$run_kind" == "finish" ]]; then
        plan_fingerprint="$(manifest_plan_fingerprint "ship-repo-finish" "$uf_version" "$uf_tag")"
    else
        plan_fingerprint="$(manifest_ship_repo_plan_fingerprint "$increment_type" "$local_only")"
    fi

    # Warn (never block) if the plan drifted since the preview the user read.
    manifest_plan_fingerprint_warn_on_drift "ship-repo" "$plan_fingerprint" "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"

    if ! manifest_execution_require_apply "$execution_mode" "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}" "$(manifest_execution_replay_hint "$replay_command")" "$plan_fingerprint"; then
        return 1
    fi

    manifest_execution_apply_header

    # Same renderer as the preview's, so an apply cannot silently pause on a
    # run whose preview said nothing about it. A finish writes no documentation
    # and cannot pause, so it discloses nothing.
    if [[ "$run_kind" != "finish" ]] && declare -F manifest_handoff_disclose >/dev/null 2>&1; then
        local _ho_apply_replay="manifest ship repo $increment_type"
        [[ "$local_only" == "true" ]] && _ho_apply_replay="$_ho_apply_replay --local"
        manifest_handoff_disclose "$_ho_apply_replay -y"
    fi

    manifest_plan_render_fingerprint_line "$plan_fingerprint"
    if [[ "$run_kind" == "finish" ]]; then
        echo "Ship: finishing v${uf_version} (${uf_tag}) — no bump; the requested '$increment_type' is not applied by this run"
    elif [[ "$local_only" == "true" ]]; then
        echo "Ship (local): $increment_type — no remote operations"
    else
        echo "Ship: $increment_type"
    fi

    # Single-flight: only one `ship repo` may APPLY in this repository at a time
    # (preview returned above and writes nothing, so it never locks). Exempt the
    # nested fleet-child and follow-up-patch paths (see the guard helper) to
    # avoid deadlocking under an already-locked parent.
    if ! _manifest_ship_repo_lock_acquire; then
        return 1
    fi
    local repo_lock="${_MANIFEST_CLI_SHIP_REPO_LOCK_DIR:-}"
    if [ -n "$repo_lock" ]; then
        # Release the lock on ANY exit from this function. RETURN is
        # function-scoped (functrace is off) so it never clobbers the CLI's
        # top-level traps. INT/TERM additionally re-raise so Ctrl-C still
        # terminates with the correct status. Mirrors fleet_ship's pattern.
        trap '_fleet_lock_release "${repo_lock:-}"' RETURN
        trap '_fleet_lock_release "${repo_lock:-}"; trap - INT; kill -INT $$' INT
        trap '_fleet_lock_release "${repo_lock:-}"; trap - TERM; kill -TERM $$' TERM
        # SIGHUP (terminal/tab closed) would otherwise leak the lock until the next
        # ship's stale-reclaim; release promptly here too. CLI tracker §8.x.
        trap '_fleet_lock_release "${repo_lock:-}"; trap - HUP; kill -HUP $$' HUP
    fi

    local workflow_rc=0
    if [[ "$run_kind" == "finish" ]]; then
        manifest_ship_repo_finish || workflow_rc=$?
    else
        manifest_ship_workflow "$increment_type" "$interactive" "$publish_release" || workflow_rc=$?
    fi

    # Completion audit event (§8.3a): the authorization event emitted at the
    # apply guard recorded only whether the *confirmation* succeeded — a ship
    # that passed confirmation then failed at push/gate is logged authorized:0.
    # Emit a second event here carrying the REAL workflow rc so the durable log
    # shows OUTCOME, not just authorization. Reuse the same plan fingerprint the
    # authorization path recorded, and thread the release-gate disposition
    # (§8.3b) from _MANIFEST_CLI_SHIP_LAST_GATE_STATUS so a `none` bypass or an
    # `unverified` fail-open is observable after the fact. Source mirrors the
    # guard (cli, or cli-fleet for a fleet member's subshell). Best-effort: never
    # alters the returned rc. This runs for direct ship repo AND, because the
    # fleet child invokes this same function in a subshell, per fleet member.
    if declare -F manifest_audit_apply_event >/dev/null 2>&1; then
        local _ship_git_root
        _ship_git_root="$(git -C "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}" rev-parse --show-toplevel 2>/dev/null || echo "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}")"
        manifest_audit_apply_event \
            "${MANIFEST_CLI_AUDIT_SOURCE:-cli}" \
            "$(manifest_execution_replay_hint "$replay_command")" \
            "$_ship_git_root" \
            "$plan_fingerprint" \
            "$workflow_rc" \
            "completed" \
            "${_MANIFEST_CLI_SHIP_LAST_GATE_STATUS:-not-run}" \
            "${_MANIFEST_CLI_SHIP_LAST_GATE_LAYER:-}" \
            "${_MANIFEST_CLI_SHIP_LAST_GATE_REASON:-}"
    fi

    return "$workflow_rc"
}

# -----------------------------------------------------------------------------
# Function: manifest_ship_fleet
# -----------------------------------------------------------------------------
# Coordinated fleet ship: version bump + docs + commit + tag + push across fleet.
# With --local: local-only — fleet_ship runs the same member loop and stops
# before tag/push. (This line used to claim it delegated to `fleet_prep`; that
# function had no callers and has been deleted.)
#
# ARGUMENTS:
#   $1             Increment type: patch|minor|major|revision
#   --local        Local-only mode
#   Plus all fleet_ship options (--safe, --method, --draft, etc.)
# -----------------------------------------------------------------------------
manifest_ship_fleet() {
    local increment_type=""
    local local_only=false
    local explain=false
    local fleet_args=()
    local execution_mode="preview"
    local remaining_args=()
    local subcommand="ship"

    if ! manifest_execution_parse execution_mode local_only remaining_args "$@"; then
        return 1
    fi
    set -- "${remaining_args[@]}"

    while [[ $# -gt 0 ]]; do
        # A conventional name (major/minor/patch/revision) or a segment number.
        # manifest_version_level is the single authority on what is addressable,
        # so this parser cannot cap the arithmetic at four segments — enumerating
        # the four words here is how the CLI and the arithmetic came to disagree
        # about which increments exist.
        if manifest_version_level "$1" >/dev/null 2>&1; then
            increment_type="$1"; shift; continue
        fi
        case "$1" in
            resume)
                _manifest_ship_resume_removed "fleet"
                return 1
                ;;
            manager)
                subcommand="manager"; shift ;;
            --explain) explain=true; shift ;;
            --help)
                if [[ "$subcommand" == "manager" ]]; then
                    fleet_ship_manager "--help"
                    return $?
                fi
                _render_help \
                    "manifest ship fleet <patch|minor|major|revision>|manager [-y|--yes] [--dry-run] [--local] [fleet options]" \
                    "Preview or publish a coordinated fleet release across eligible services." \
                    "Options" "  patch | minor | major | revision   Release type
  manager                  Commit + push the fleet coordination root ONLY — no members, no release
                           treatment (manifest ship fleet manager --help)
  --dry-run                Explicit preview; no writes, commits, tags, pushes, or PRs
  -y, --yes                Apply the fleet release plan
  --local                  With -y, local only — no push, no tags
  --explain                Show the built-in recipe definition without running it
  --require-clean          Require every member tree to be clean before shipping
  --force-bump             Ship every release-eligible member even with no changes since its tag
                           (forward-only — new commit + tag; honors pr-gated/release-disabled)" \
                    "Flow" "  preview:  load fleet -> render per-service release plan -> name the workspace policy gate
            (scripts/manifest-fleet-preflight.sh is NOT run in preview; apply refuses when it fails.
            MANIFEST_CLI_FLEET_PREVIEW_POLICY_GATE=run executes it and shows the verdict)
  apply:    load fleet -> pre-flights (policy gate among them) -> ship release-enabled services
            -> commit and push the fleet manager root
  unfinished member releases are finished by the same apply: the plan marks them
            'would finish', and -y finishes each without bumping it
  manager:  load fleet -> commit the coordination files at the root (allowlist only) -> push
  PR work:  use manifest pr fleet ... explicitly" \
                    "Examples" "  manifest ship fleet patch
  manifest ship fleet patch -y
  manifest ship fleet minor --local -y
  manifest ship fleet manager
  manifest ship fleet manager -y"
                return 0
                ;;
            *)
                fleet_args+=("$1"); shift ;;
        esac
    done

    if [[ "$subcommand" == "manager" ]]; then
        # The root-only scope (TRACKER §77(b)). The bump word, when given, is
        # the fleet version stamp's increment — it never names a member release.
        local manager_args=()
        [[ -n "$increment_type" ]] && manager_args+=("$increment_type")
        if [[ "$explain" == "true" ]]; then
            manifest_recipe_explain_command "ship" "fleet" "manager"
            return $?
        fi
        local manager_publish="true"
        [[ "$local_only" == "true" ]] && manager_publish="false"
        if ! manifest_recipe_validate_command_effects \
            "ship" "fleet" "manager" "$execution_mode" "$local_only" "$manager_publish"; then
            return 1
        fi
        [[ "$local_only" == "true" ]] && manager_args+=("--local")
        if [[ "$execution_mode" == "preview" ]]; then
            echo "Ship fleet manager preview — no changes written"
            fleet_ship_manager "--dry-run" "${manager_args[@]}" "${fleet_args[@]}"
        else
            manifest_execution_apply_header
            echo "Ship fleet manager"
            fleet_ship_manager "-y" "${manager_args[@]}" "${fleet_args[@]}"
        fi
        return $?
    fi

    if [[ -z "$increment_type" ]]; then
        # A name that did not resolve was passed on as a fleet argument, so an
        # unreadable version.components ends here too. Give its reason first.
        # The manager route returned above: it takes no increment.
        if manifest_version_components_report_unusable; then
            return 1
        fi
        _render_help_error \
            "ship fleet requires a release type" \
            "manifest ship fleet <patch|minor|major|revision> [--local]"
        return 1
    fi

    if [[ "$explain" == "true" ]]; then
        manifest_recipe_explain_command "ship" "fleet" "$increment_type"
        return $?
    fi

    local publish_release="true"
    [[ "$local_only" == "true" ]] && publish_release="false"

    if ! manifest_recipe_validate_command_effects \
        "ship" "fleet" "$increment_type" "$execution_mode" "$local_only" "$publish_release"; then
        return 1
    fi

    # §44(1): the preview discloses what the apply header discloses. The fleet
    # command loaded the coordination root's layers; each member re-resolves its
    # own before its ship, so the note says this list is the root's.
    local fleet_disclosure_note="Each member re-resolves its own configuration before its ship, so a member's own .local.yaml may add to this list."
    if [[ "$local_only" == "true" ]]; then
        if [[ "$execution_mode" == "preview" ]]; then
            echo "Ship fleet preview (local): $increment_type — no changes written"
            manifest_execution_disclose_programs "$fleet_disclosure_note"
            fleet_ship "$increment_type" "--dry-run" "--local" "${fleet_args[@]}"
        else
            manifest_execution_apply_header
            echo "Ship fleet (local): $increment_type — no remote operations"
            fleet_ship "$increment_type" "--local" "-y" "${fleet_args[@]}"
        fi
    else
        if [[ "$execution_mode" == "preview" ]]; then
            echo "Ship fleet preview: $increment_type — no changes written"
            manifest_execution_disclose_programs "$fleet_disclosure_note"
            fleet_ship "$increment_type" "--dry-run" "${fleet_args[@]}"
        else
            manifest_execution_apply_header
            echo "Ship fleet: $increment_type"
            fleet_ship "$increment_type" "-y" "${fleet_args[@]}"
        fi
    fi
}

# -----------------------------------------------------------------------------
# Function: manifest_ship_dispatch
# -----------------------------------------------------------------------------
# Main entry point for 'manifest ship' command routing (v42).
# -----------------------------------------------------------------------------
manifest_ship_dispatch() {
    local scope="${1:-}"
    shift || true

    case "$scope" in
        repo)
            manifest_ship_repo "$@"
            ;;
        fleet)
            manifest_ship_fleet "$@"
            ;;
        --help|help)
            _render_help \
                "manifest ship <repo|fleet> <patch|minor|major|revision> [--local] [--interactive]" \
                "Publish a release. Highest consequence command." \
                "Scopes" "  repo           Single repo: version + docs + commit + tag + push
  fleet          Coordinated fleet release across all services
  fleet manager  Commit + push the fleet coordination root only (no members, no release)" \
                "Options" "  --local             Local only — no tag, push, Homebrew, PRs
  --interactive       Enable interactive safety prompts" \
                "More" "  manifest ship repo --help           Per-repo options + release types
  manifest ship fleet --help          Fleet-specific flags (--require-clean, --force-bump, ...)
  manifest ship fleet manager --help  The coordination-root scope"
            ;;
        "")
            _render_help_error \
                "ship requires a scope" \
                "manifest ship <repo|fleet> <patch|minor|major|revision>"
            return 1
            ;;
        *)
            _render_help_error \
                "Unknown scope: $scope" \
                "manifest ship <repo|fleet> <patch|minor|major|revision>"
            return 1
            ;;
    esac
}

# Export public functions
export -f manifest_ship_repo
export -f manifest_ship_fleet
export -f manifest_ship_dispatch
