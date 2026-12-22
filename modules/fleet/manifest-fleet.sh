#!/bin/bash

# =============================================================================
# MANIFEST FLEET - MAIN MODULE
# =============================================================================
#
# PURPOSE:
#   Main entry point for Manifest Fleet functionality. Provides the command
#   interface for managing polyrepo/microservices architectures with
#   coordinated versioning, documentation, and releases.
#
# OVERVIEW:
#   Manifest Fleet extends Manifest CLI to handle multiple related repositories
#   as a cohesive unit ("fleet"). It enables:
#
#   - Coordinated version bumps across all services
#   - Unified changelogs aggregating changes from all repos
#   - Dependency tracking between services
#   - Auto-discovery of new repos in workspace
#   - Parallel operations for faster releases
#
# ARCHITECTURE:
#   ┌─────────────────────────────────────────────────────────────────┐
#   │                     manifest-fleet.sh (this file)               │
#   │                     Main orchestration & CLI                    │
#   └─────────────────────────────────────────────────────────────────┘
#                                    │
#          ┌─────────────────────────┼─────────────────────────┐
#          ▼                         ▼                         ▼
#   ┌─────────────────┐   ┌──────────────────┐   ┌─────────────────────┐
#   │ fleet-config.sh │   │ fleet-detect.sh  │   │ fleet-changelog.sh  │
#   │ YAML parsing    │   │ Auto-discovery   │   │ Unified docs        │
#   │ Configuration   │   │ Repo detection   │   │ (future)            │
#   └─────────────────┘   └──────────────────┘   └─────────────────────┘
#
# COMMANDS (v42 entry points — preferred):
#   manifest init fleet      - Scaffold a new fleet (calls _fleet_start / _fleet_init)
#   manifest init fleet --connect - Clone/pull all services (calls _fleet_sync)
#   manifest update fleet    - Re-scan and add new repos (--dry-run to preview)
#   manifest ship fleet      - Coordinated release across services
#
# ADDITIONAL ACTION-FIRST COMMANDS:
#   manifest status          - Show fleet status when in fleet mode
#   manifest discover fleet  - Alias for 'update fleet --dry-run'
#   manifest add fleet       - Add a service to fleet
#   manifest docs fleet      - Generate unified documentation
#   manifest validate fleet  - Validate configuration
#
# USAGE:
#   # From manifest-core.sh
#   source manifest-fleet.sh
#   manifest status fleet
#
#
# =============================================================================

# =============================================================================
# MODULE INITIALIZATION
# =============================================================================

# Get the directory where this script is located
MANIFEST_CLI_FLEET_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Prevent multiple sourcing
if [[ -n "${_MANIFEST_CLI_FLEET_LOADED:-}" ]]; then
    return 0
fi
_MANIFEST_CLI_FLEET_LOADED=1

# Module metadata
readonly MANIFEST_CLI_FLEET_MODULE_VERSION="1.0.0"
readonly MANIFEST_CLI_FLEET_MODULE_NAME="manifest-fleet"

# -----------------------------------------------------------------------------
# Source Dependencies
# -----------------------------------------------------------------------------
# Source fleet sub-modules
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/manifest-fleet-config.sh"
# The one commit executor (§82): the coordination-root commit goes through the
# same routine as every member commit — repo and fleet call the same functions.
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/../git/manifest-git-commit.sh"
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/manifest-fleet-detect.sh"
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/manifest-fleet-topics.sh"
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/manifest-fleet-docs.sh"
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/manifest-fleet-plan.sh"
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/manifest-fleet-apply.sh"
source "$MANIFEST_CLI_FLEET_SCRIPT_DIR/manifest-fleet-revert.sh"

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================

# -----------------------------------------------------------------------------
# Function: _fleet_ensure_gitignores (internal)
# -----------------------------------------------------------------------------
# Ensures .gitignore files exist in discovered repos.
#
# ARGUMENTS:
#   $1 - Fleet root directory
#   $2 - Tab-delimited repo list (from get_new_repos or discover_fleet_repos)
# -----------------------------------------------------------------------------
_fleet_ensure_gitignores() {
    local root_dir="$1"
    local repos="$2"

    [[ -z "$repos" ]] && return 0

    echo ""
    echo "Ensuring .gitignore in discovered repositories..."
    local gitignore_created=0
    local gitignore_overwritten=0
    local gitignore_ref=0
    local gitignore_skipped=0
    local gitignore_failed=0
    local overwritten_repos=()

    while IFS=$'\t' read -r name path _branch _version _url _submodule; do
        [[ -z "$path" ]] && continue
        local repo_path="$root_dir/$path"
        [[ ! -d "$repo_path" ]] && continue

        local result
        result=$(ensure_gitignore_smart "$repo_path")
        local rc=$?

        if [[ $rc -ne 0 ]]; then
            echo "  ✗ $name: failed to create .gitignore"
            gitignore_failed=$((gitignore_failed+1))
            continue
        fi

        case "$result" in
            ".gitignore")
                echo "  ✓ $name: created .gitignore"
                gitignore_created=$((gitignore_created+1))
                ;;
            ".gitignore:empty-overwrite")
                echo "  ✓ $name: created .gitignore"
                gitignore_overwritten=$((gitignore_overwritten+1))
                overwritten_repos+=("$name")
                ;;
            ".gitignore:preserved")
                echo "  ~ $name: existing .gitignore preserved (allowlist not applied)"
                gitignore_ref=$((gitignore_ref+1))
                ;;
            *)
                gitignore_skipped=$((gitignore_skipped+1))
                ;;
        esac
    done <<< "$repos"

    echo ""
    local total_created=$((gitignore_created + gitignore_overwritten))
    echo "Gitignore summary: $total_created created, $gitignore_ref reference files, $gitignore_skipped already present${gitignore_failed:+, $gitignore_failed failed}"

    # Deferred warnings for empty-overwrite repos
    if [[ ${#overwritten_repos[@]} -gt 0 ]]; then
        echo ""
        log_warning "The following repos had a blank .gitignore, which was filled with Manifest defaults:"
        for repo_name in "${overwritten_repos[@]}"; do
            log_warning "  • $repo_name"
        done
        log_warning "If any blank .gitignore was intentional, review and adjust as needed."
    fi
}

# -----------------------------------------------------------------------------
# Function: _fleet_resolve_config (internal)
# -----------------------------------------------------------------------------
# Resolves the fleet config file path. Prefers the global variable if set,
# otherwise looks for the config file in the given root directory.
#
# ARGUMENTS:
#   $1 - Root directory to search (defaults to MANIFEST_CLI_FLEET_ROOT or pwd)
#
# OUTPUT:
#   Echoes the resolved config file path
# -----------------------------------------------------------------------------
_fleet_resolve_config() {
    local root_dir="${1:-${MANIFEST_CLI_FLEET_ROOT:-.}}"
    local config_file="${MANIFEST_CLI_FLEET_CONFIG_FILE:-}"
    if [[ -z "$config_file" ]] || [[ ! -f "$config_file" ]]; then
        local config_filename="${MANIFEST_CLI_FLEET_CONFIG_FILENAME:-$MANIFEST_CLI_FLEET_DEFAULT_CONFIG_FILENAME}"
        config_file="$root_dir/$config_filename"
    fi
    echo "$config_file"
}

# -----------------------------------------------------------------------------
# Function: _fleet_ensure_initialized
# -----------------------------------------------------------------------------
# Ensures fleet configuration is loaded before running commands.
#
# RETURNS:
#   0 if fleet is initialized and loaded
#   1 if not in fleet mode
#   2 if a fleet was found but refused; load_fleet_config has said why
# -----------------------------------------------------------------------------
_fleet_ensure_initialized() {
    if [[ "$MANIFEST_CLI_FLEET_ACTIVE" != "true" ]]; then
        local load_status=0
        load_fleet_config || load_status=$?
        [[ "$load_status" -eq 0 ]] || return "$load_status"
    fi
    return 0
}

# -----------------------------------------------------------------------------
# Function: _fleet_require_initialized
# -----------------------------------------------------------------------------
# Like _fleet_ensure_initialized but exits with error if not in fleet.
#
# ARGUMENTS:
#   $1 - Command name (for error message)
# -----------------------------------------------------------------------------
_fleet_require_initialized() {
    local command="$1" status=0

    _fleet_ensure_initialized || status=$?
    if [[ "$status" -eq 2 ]]; then
        # The fleet was found and refused, and the refusal named the cause.
        # Advice to go and find a fleet would send the user away from it.
        log_error "Command '$command' stopped: resolve the problem above and run it again."
        return 1
    elif [[ "$status" -ne 0 ]]; then
        log_error "Command '$command' requires fleet mode"
        log_error "Either:"
        log_error "  1. Run from a directory containing manifest.fleet.config.yaml"
        log_error "  2. Run 'manifest init fleet' to create a new fleet"
        log_error "  3. Set MANIFEST_CLI_FLEET_ROOT to point to fleet directory"
        return 1
    fi
    return 0
}

# =============================================================================
# COMMAND: fleet status
# =============================================================================

# -----------------------------------------------------------------------------
# Function: fleet_status
# -----------------------------------------------------------------------------
# Displays comprehensive fleet status including:
#   - Fleet metadata
#   - Service status (git state, version, branch)
#   - Dependency health
#   - Pending changes summary
#
# ARGUMENTS:
#   --verbose        Show detailed information for each service
#   --json           Output in JSON format (for scripting)
#
# EXAMPLE:
#   manifest status
#   manifest status --verbose
# -----------------------------------------------------------------------------
fleet_status() {
    local verbose=false
    local json_output=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --verbose) verbose=true; shift ;;
            --json) json_output=true; shift ;;
            *) shift ;;
        esac
    done

    # Ensure fleet is initialized
    if ! _fleet_ensure_initialized; then
        # Not in fleet mode - show single repo status hint
        echo "Not in fleet mode. Use 'manifest status' for single-repo status."
        echo ""
        echo "To initialize a fleet in this directory:"
        echo "  manifest init fleet"
        echo ""
        echo "To discover existing repos:"
        echo "  manifest discover fleet"
        return 0
    fi

    # Output JSON if requested
    if [[ "$json_output" == "true" ]]; then
        _fleet_status_json
        return 0
    fi

    # Header
    echo ""
    echo "╔══════════════════════════════════════════════════════════════════════╗"
    echo "║                        MANIFEST FLEET STATUS                         ║"
    echo "╚══════════════════════════════════════════════════════════════════════╝"
    echo ""

    # Fleet metadata
    echo "Fleet: $MANIFEST_CLI_FLEET_NAME"
    [[ -n "$MANIFEST_CLI_FLEET_DESCRIPTION" ]] && echo "       $MANIFEST_CLI_FLEET_DESCRIPTION"
    echo "Root:  $MANIFEST_CLI_FLEET_ROOT"
    echo ""

    # Fleet version (if enabled)
    if [[ "$MANIFEST_CLI_FLEET_VERSIONING" != "none" ]] && [[ -n "$MANIFEST_CLI_FLEET_VERSION" ]]; then
        echo "Fleet Version: $MANIFEST_CLI_FLEET_VERSION ($MANIFEST_CLI_FLEET_VERSIONING)"
        echo ""
    fi

    # Service count
    local service_count
    # shellcheck disable=SC2086
    service_count=$(set -- $MANIFEST_CLI_FLEET_SERVICES; echo $#)
    echo "Services: $service_count"
    echo ""

    # Service table header
    printf "┌─────────────────────────┬──────────┬──────────────┬─────────┐\n"
    printf "│ %-23s │ %-8s │ %-12s │ %-7s │\n" "SERVICE" "VERSION" "BRANCH" "STATUS"
    printf "├─────────────────────────┼──────────┼──────────────┼─────────┤\n"

    # Service details
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        local path=$(get_fleet_service_property "$service" "path")
        local expected_branch=$(get_fleet_service_property "$service" "branch" "main")
        local excluded=$(get_fleet_service_property "$service" "excluded" "false")

        # Get actual status from repo
        local version="N/A"
        local branch="N/A"
        local status="missing"
        local status_icon=""

        if [[ -d "$path" ]]; then
            if _is_git_repository "$path"; then
                version=$(_get_repo_version "$path")
                branch=$(git -C "$path" branch --show-current 2>/dev/null || echo "detached")

                # Determine status
                local dirty=$(git -C "$path" status --porcelain 2>/dev/null | head -1)
                if [[ -n "$dirty" ]]; then
                    status="dirty"
                    status_icon="*"
                elif [[ "$branch" != "$expected_branch" ]]; then
                    status="branch"
                    status_icon="~"
                else
                    status="ready"
                    status_icon="✓"
                fi
            else
                status="not-git"
            fi
        fi

        # Truncate long values for display
        local display_service="${service:0:23}"
        local display_version="${version:0:8}"
        local display_branch="${branch:0:12}"

        printf "│ %-23s │ %-8s │ %-12s │ %-1s %-5s │\n" \
            "$display_service" "$display_version" "$display_branch" "$status_icon" "$status"

        # Verbose output
        if [[ "$verbose" == "true" ]]; then
            printf "│   Path: %-63s │\n" "$path"
            local service_url
            service_url=$(get_fleet_service_property "$service" "url")
            if [[ -n "$service_url" ]]; then
                printf "│   URL:  %-63s │\n" "$service_url"
            fi
        fi
    done

    printf "└─────────────────────────┴──────────┴──────────────┴─────────┘\n"

    # Legend
    echo ""
    echo "Status: ✓ ready  * dirty  ~ wrong branch  missing/not-git"
    echo ""

    # Quick actions
    echo "Quick actions:"
    echo "  manifest update fleet             - Re-scan and add new repos"
    echo "  manifest update fleet --dry-run   - Preview new repos"
    echo "  manifest init fleet --connect     - Clone missing, pull existing"
    echo "  manifest ship fleet patch         - Coordinated release"
}

# -----------------------------------------------------------------------------
# Function: _fleet_status_json (internal)
# -----------------------------------------------------------------------------
# Outputs fleet status in JSON format.
# -----------------------------------------------------------------------------
_fleet_status_json() {
    # Helper: escape a string for safe JSON embedding
    _json_escape() {
        local s="$1"
        s="${s//\\/\\\\}"
        s="${s//\"/\\\"}"
        s="${s//$'\n'/\\n}"
        s="${s//$'\t'/\\t}"
        s="${s//$'\r'/\\r}"
        s="${s//$'\b'/\\b}"
        s="${s//$'\f'/\\f}"
        printf '%s' "$s"
    }

    echo "{"
    echo "  \"fleet\": {"
    echo "    \"name\": \"$(_json_escape "$MANIFEST_CLI_FLEET_NAME")\","
    echo "    \"root\": \"$(_json_escape "$MANIFEST_CLI_FLEET_ROOT")\","
    if [[ -n "${MANIFEST_CLI_FLEET_VERSION:-}" ]]; then
        echo "    \"version\": \"$(_json_escape "$MANIFEST_CLI_FLEET_VERSION")\","
    else
        echo "    \"version\": null,"
    fi
    echo "    \"versioning\": \"$MANIFEST_CLI_FLEET_VERSIONING\""
    echo "  },"
    echo "  \"services\": ["

    local first=true
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        [[ "$first" == "true" ]] || echo ","
        first=false

        local path=$(get_fleet_service_property "$service" "path")
        local version=$(_get_repo_version "$path" 2>/dev/null || echo "unknown")
        local branch=$(git -C "$path" branch --show-current 2>/dev/null || echo "unknown")
        local status="missing"
        [[ -d "$path" ]] && status="present"
        [[ -d "$path/.git" ]] && status="ready"

        echo -n "    {\"name\": \"$(_json_escape "$service")\", \"version\": \"$(_json_escape "$version")\", \"branch\": \"$(_json_escape "$branch")\", \"status\": \"$status\"}"
    done

    echo ""
    echo "  ]"
    echo "}"
}

# =============================================================================
# INTERNAL: fleet start (Phase 1 of init fleet)
# =============================================================================

# -----------------------------------------------------------------------------
# Function: _fleet_start (internal)
# -----------------------------------------------------------------------------
# Scans subdirectories and writes a TSV selection file. By default, the scan is
# exhaustive internally but the TSV is compact: users choose the repo depth for
# each top-level folder. Pass --all-folders for the old exhaustive TSV.
#
# Called from manifest_init_fleet (Phase 1) in modules/core/manifest-init.sh.
#
# ARGUMENTS:
#   --depth N|auto  Scan depth; auto deepens to repos found, capped (default: auto)
#   --all-folders   Write every scanned folder to manifest.fleet.tsv
#   --force         Overwrite existing manifest.fleet.tsv
# -----------------------------------------------------------------------------
_fleet_start() {
    local depth="auto"
    local force=false
    local all_folders=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --depth)
                if [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
                    log_error "--depth requires a numeric value"
                    return 1
                fi
                depth="$2"; shift 2 ;;
            --all-folders) all_folders=true; shift ;;
            --force) force=true; shift ;;
            *) shift ;;
        esac
    done

    local root_dir="$(pwd)"
    local start_file="$root_dir/manifest.fleet.tsv"
    # Resolve --depth (N|auto) to a concrete scan depth (§7.3).
    depth="$(manifest_fleet_resolve_depth "$depth" "$root_dir")" || return 1

    # Guard against overwriting a hand-edited file
    if [[ -f "$start_file" ]] && [[ "$force" != "true" ]]; then
        log_warning "Selection file already exists: $start_file"
        echo ""
        echo "  To edit and continue:    open manifest.fleet.tsv"
        echo "  To regenerate:           manifest init fleet --force"
        echo "  To initialize from it:   manifest init fleet"
        return 0
    fi

    echo ""
    echo "╔══════════════════════════════════════════════════════════════════════╗"
    echo "║                  MANIFEST INIT FLEET (PHASE 1/2)                    ║"
    echo "╚══════════════════════════════════════════════════════════════════════╝"
    echo ""
    echo "Scanning: $root_dir (depth: $depth)"
    if [[ "$all_folders" == "true" ]]; then
        echo "Inventory mode: all scanned folders"
    else
        echo "Inventory mode: repo-depth prompts"
    fi
    echo ""

    local discovered
    discovered=$(discover_all_directories "$root_dir" "$depth")

    if [[ -z "$discovered" ]]; then
        log_warning "No directories found in: $root_dir"
        return 0
    fi

    local rules="" fingerprint_mode="fingerprint"
    if [[ "$all_folders" != "true" ]]; then
        if [[ -t 0 && -r /dev/tty ]]; then
            rules=$(_fleet_prompt_repo_depth_rules "$discovered")
            fingerprint_mode="trusted"
        else
            rules=$(_fleet_default_repo_depth_rules "$discovered")
        fi
    fi

    local inventory
    inventory=$(filter_start_inventory_by_repo_depth "$discovered" "$rules" "$all_folders")

    if [[ -z "$inventory" ]]; then
        log_warning "No directories matched the selected repo-depth rules."
        echo "Use --all-folders to write the exhaustive directory inventory."
        return 0
    fi

    # Write TSV selection file
    if [[ "$all_folders" == "true" ]]; then
        generate_start_tsv "$inventory" "$root_dir" "$depth" "git-only" "$fingerprint_mode" > "$start_file"
    else
        generate_start_tsv "$inventory" "$root_dir" "$depth" "listed" "$fingerprint_mode" > "$start_file"
    fi

    # Count stats for summary
    local scanned_total=0 listed_total=0 git_count=0 plain_count=0
    local line
    while IFS= read -r line; do
        local fields=()
        _manifest_fleet_tsv_read_line "$line" fields
        local name="${fields[0]:-}"
        [[ -z "$name" ]] && continue
        scanned_total=$((scanned_total+1))
    done <<< "$discovered"
    while IFS= read -r line; do
        local fields=()
        _manifest_fleet_tsv_read_line "$line" fields
        local name="${fields[0]:-}"
        local has_git="${fields[7]:-}"
        [[ -z "$name" ]] && continue
        listed_total=$((listed_total+1))
        if [[ "$has_git" == "true" ]]; then
            git_count=$((git_count+1))
        else
            plain_count=$((plain_count+1))
        fi
    done <<< "$inventory"

    echo "Scan results:"
    echo "  Scanned directories: $scanned_total"
    echo "  Listed in TSV:       $listed_total"
    echo "  With git:            $git_count"
    if [[ "$all_folders" == "true" ]]; then
        echo "  Without git:         $plain_count (not selected by default)"
    else
        echo "  Without git:         $plain_count (selected by repo-depth rule)"
    fi
    echo ""
    echo "✓ Created: $start_file"
    echo ""
    echo "Next steps:"
    echo "  1. Review manifest.fleet.tsv — adjust SELECT if needed"
    echo "  2. Run 'manifest init fleet' to initialize selected directories"
    if [[ "$all_folders" != "true" ]]; then
        echo ""
        echo "Tip: use 'manifest init fleet --all-folders --force' for the exhaustive directory list."
    fi
    echo ""
}

# =============================================================================
# INTERNAL: directory initialization helper
# =============================================================================

# -----------------------------------------------------------------------------
# Function: _fleet_init_directory (internal)
# -----------------------------------------------------------------------------
# Bootstraps a single directory with git and .gitignore as needed, and
# (optionally) creates the GitHub repo behind it via `gh repo create`.
#
# ARGUMENTS:
#   $1 - Absolute path to the directory
#   $2 - has_git flag ("true" or "false")
#   $3 - create_visibility ("" / "private" / "public") — when set, after init
#        invokes _manifest_gh_repo_create (already idempotent vs. existing
#        origin). Caller is responsible for the one-time gh pre-flight.
#
# EXIT CODES:
#   0 - init ok (and gh ok / skipped / not requested)
#   1 - git init failed (real failure — permissions, disk full, etc.)
#   2 - init ok but gh repo create failed
#   3 - path missing on disk (TSV row points at a non-existent directory)
# -----------------------------------------------------------------------------
_fleet_init_directory() {
    local dir_path="$1"
    local has_git="$2"
    local create_visibility="${3:-}"

    if [[ ! -d "$dir_path" ]]; then
        log_warning "Directory not found, skipping: $dir_path"
        return 3
    fi

    # HAS_GIT in manifest.fleet.tsv is a cached observation, not apply-time
    # authority. Re-check the directory itself so a preserved/stale TSV cannot
    # make an ordinary child of the fleet-root repo inherit the parent's Git
    # identity and skip initialization.
    if ! _fleet_dir_is_own_git_repo "$dir_path"; then
        if [[ "$has_git" == "true" ]]; then
            log_warning "Stale fleet inventory says HAS_GIT=true; initializing the directory's own repository: $dir_path"
        fi
        if git init "$dir_path" >/dev/null; then
            echo "  ✓ git init: $(basename "$dir_path")"
        else
            log_error "git init failed: $dir_path"
            return 1
        fi
    fi

    if ! _fleet_dir_is_own_git_repo "$dir_path"; then
        log_error "Directory still does not own a Git repository after initialization: $dir_path"
        return 1
    fi

    # Ensure .gitignore exists
    if declare -F ensure_gitignore_smart >/dev/null 2>&1; then
        ensure_gitignore_smart "$dir_path" >/dev/null 2>&1
    fi

    if [[ -n "$create_visibility" ]]; then
        if ! _manifest_gh_repo_create "$dir_path" "$create_visibility"; then
            return 2
        fi
    fi

    return 0
}

# -----------------------------------------------------------------------------
# The coordination files — ONE source (TRACKER §77(c))
# -----------------------------------------------------------------------------
# The set of files a fleet coordination root may carry used to be stated three
# times: the .gitignore writer's re-include list, the stager's `for f in …`, and
# the staged-set verifier's `case`. They had already diverged — the .gitignore
# re-included the literal /FLEET_VERSION while the stager force-added whatever
# fleet.version_file named, so a custom version file was tracked by the stager
# and ignored by the .gitignore at the same time. §36's shape, one fact in three
# places. All three now read this list.
#
# The version file's NAME comes from fleet.version_file via
# _fleet_root_version_name (manifest-fleet-config.sh — the loader reads the same
# function, so the file the loader reads and the file the stager commits are one
# fact). Every other entry is fixed. Widening this set is a design decision
# recorded in TRACKER §77(a) — it is an ALLOWLIST and must stay one: a dirty root
# must never be able to sweep member repos or secrets into the coordination
# commit.
# -----------------------------------------------------------------------------

# One name per line, in the order the .gitignore lists them.
#
# The fixed five, then whatever `fleet.coordination_files` declares (§77(a)) —
# validated, deduplicated and resolved by _fleet_extra_coordination_files in
# manifest-fleet-config.sh. Declared names go LAST so the canonical ordering of
# the fixed set never shifts when one is added or removed; a reordering would
# make every existing root's .gitignore read `stale` and rewrite itself.
_fleet_coordination_files() {
    local root="$1"
    local version_name
    version_name="$(_fleet_root_version_name "$root")"
    printf '%s\n' .gitignore manifest.fleet.config.yaml manifest.fleet.tsv "$version_name" CHANGELOG_FLEET.md
    # Snapshot maps join the coordination allowlist once the first real fleet
    # ship records one. Preview can announce the prospective file without writing.
    if [[ "${_MANIFEST_CLI_FLEET_SNAPSHOT_PLANNED:-0}" == 1 ]] ||
       _manifest_fleet_snapshot_owned "$root/$(_manifest_fleet_snapshot_file)"; then
        _manifest_fleet_snapshot_file
    fi
    if declare -F _fleet_extra_coordination_files >/dev/null 2>&1; then
        _fleet_extra_coordination_files "$root"
    fi
}

# Everything a coordination commit may stage, root-relative, one per line: the
# coordination files above, then what `fleet.carry_docs` adds (TRACKER §134(d)).
# The stager, the staged-set verifier, the plan and the nothing-to-do test read
# THIS list. The .gitignore renderer does not: it re-includes the coordination
# files by name and gives the documentation its own block, because a re-include
# per document would have to be rewritten every time one is added.
_fleet_carried_paths() {
    local root="$1" path
    local -A seen=()
    while IFS= read -r path; do
        [[ -n "$path" && -z "${seen[$path]+set}" ]] || continue
        seen["$path"]=1
        printf '%s\n' "$path"
    done < <(
        _fleet_coordination_files "$root"
        if declare -F _fleet_carried_document_paths >/dev/null 2>&1; then
            _fleet_carried_document_paths "$root"
        fi
    )
}

# The .gitignore block for the carried documentation, or nothing when the key
# is off. ALLOWLIST form inside the folder: ignore everything beneath it, then
# re-include directories and the document types, then re-ignore hidden names.
# So git shows the operator exactly what the stager would add, and their own
# `git add .` can stage nothing the staged-set verifier would refuse. A block
# that only re-ignored secret shapes would let every other file through, and
# the first one staged would abort each later coordination commit.
#
# The two marker lines are how the staleness test and the carry-forward both
# recognise the block as Manifest's own (see _fleet_gitignore_normalize):
# without that, a carrying root would read `preserved-stale` forever, and a
# root that switched the key off would keep the subtree exposed.
_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN='# >>> manifest carried documentation (fleet.carry_docs). Managed block: rewritten by Manifest.'
_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END='# <<< manifest carried documentation'
# The carried-documentation block as FILE holds it, markers included; nothing
# when the file has none.
_fleet_gitignore_block_of() {
    [[ -f "$1" ]] || return 0
    BEGIN_MARK="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN" END_MARK="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END" awk '
        { line[NR] = $0 }
        END {
            open = 0
            for (i = 1; i <= NR; i++) {
                if (line[i] == ENVIRON["BEGIN_MARK"] && !open) open = i
                else if (open && line[i] == ENVIRON["END_MARK"]) {
                    for (j = open; j <= i; j++) print line[j]
                    exit
                }
            }
        }
    ' "$1"
}

# True when FILE opens the carried-documentation block and never closes it. Such
# a file is the operator's from the marker down, and Manifest writes nothing to
# it at all until the closing line is back.
_fleet_gitignore_block_is_truncated() {
    [[ -f "$1" ]] || return 1
    BEGIN_MARK="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN" END_MARK="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END" awk '
        $0 == ENVIRON["BEGIN_MARK"] && !open { open = 1; next }
        open && $0 == ENVIRON["END_MARK"] { open = 0 }
        END { exit (open ? 0 : 1) }
    ' "$1"
}

# stdin with the block replaced by BLOCK ($1, which may be empty): in place
# where one exists, appended where none does. Every other line passes through
# untouched — this is the one write Manifest makes to a .gitignore the operator
# has edited, and it touches only the lines between its own two markers.
_fleet_gitignore_with_block() {
    #
    # Only CLOSED blocks are replaced. With an opening marker that is never
    # closed the text comes back exactly as it went in — nothing replaced,
    # nothing appended — because every line below that marker is the operator's.
    BLOCK="$1" BEGIN_MARK="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN" END_MARK="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END" awk '
        { line[NR] = $0 }
        END {
            open = 0; blocks = 0
            for (i = 1; i <= NR; i++) {
                if (line[i] == ENVIRON["BEGIN_MARK"] && !open) open = i
                else if (open && line[i] == ENVIRON["END_MARK"]) {
                    blocks++
                    if (blocks == 1) first = open
                    for (j = open; j <= i; j++) drop[j] = 1
                    open = 0
                }
            }
            if (open) { for (i = 1; i <= NR; i++) print line[i]; exit }
            for (i = 1; i <= NR; i++) {
                if (blocks && i == first && ENVIRON["BLOCK"] != "") print ENVIRON["BLOCK"]
                if (i in drop) continue
                print line[i]
            }
            if (!blocks && ENVIRON["BLOCK"] != "") print ENVIRON["BLOCK"]
        }
    '
}

# The root .gitignore as THIS RUN will leave it, for a given decision. The plan
# asks its questions of this text, not of the file on disk.
_fleet_gitignore_future_text() {
    local root="$1" decision="$2"
    local file="$root/.gitignore"
    case "$decision" in
        create|empty-overwrite)
            _fleet_render_allowlist_gitignore "$root" ;;
        stale)
            local -a carry=()
            local n
            while IFS= read -r n; do [[ -n "$n" ]] && carry+=("$n"); done \
                < <(_fleet_gitignore_variable_include_names "$file")
            _fleet_render_allowlist_gitignore "$root" ${carry[@]+"${carry[@]}"} ;;
        preserved-block)
            _fleet_gitignore_with_block "$(_fleet_render_carried_docs_block "$root")" < "$file" ;;
        *)
            [[ -f "$file" ]] && cat "$file" ;;
    esac
}

# True when the .gitignore this run will commit differs from the one HEAD holds
# ONLY inside the carried-documentation block. Such a change is bookkeeping for
# the documents — a symlink appeared under the folder, say — and it must not
# stamp a fleet version any more than the document edit beside it does (found
# by the steward's second pass: adding a symlink under docs/ bumped a date
# fleet).
_fleet_gitignore_change_is_block_only() {
    local root="$1" decision="$2" committed future
    committed="$(git -C "$root" show "HEAD:./.gitignore" 2>/dev/null)" || return 1
    future="$(_fleet_gitignore_future_text "$root" "$decision")"
    [[ "$(_fleet_gitignore_with_block "" <<<"$committed")" == "$(_fleet_gitignore_with_block "" <<<"$future")" ]]
}

# GLOB with every letter as a two-case bracket, so a .gitignore rule matches on
# a case-sensitive filesystem the same names the enumerator (which folds case)
# accepts or refuses.
_fleet_gitignore_caseless() {
    local in="$1" out="" i ch
    for (( i = 0; i < ${#in}; i++ )); do
        ch="${in:i:1}"
        if [[ "$ch" == [A-Za-z] ]]; then
            out+="[${ch,,}${ch^^}]"
        else
            out+="$ch"
        fi
    done
    printf '%s' "$out"
}

# A literal path as a .gitignore pattern: glob characters and the backslash
# escaped, and trailing spaces kept (git drops an unescaped one).
_fleet_gitignore_escape() {
    local s="$1" tail=""
    s="${s//\\/\\\\}"
    s="${s//\*/\\*}"
    s="${s//\?/\\?}"
    s="${s//\[/\\[}"
    s="${s//\]/\\]}"
    while [[ "$s" == *" " ]]; do
        s="${s% }"
        tail+='\ '
    done
    printf '%s%s' "$s" "$tail"
}

_fleet_render_carried_docs_block() {
    local root="$1"
    declare -F _fleet_carry_docs_enabled >/dev/null 2>&1 || return 0
    _fleet_carry_docs_enabled "$root" || return 0

    printf '%s\n' "$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN"
    printf '!/CHANGELOG.md\n'

    local folder
    folder="$(_fleet_docs_root_folder "$root")"
    if [[ -z "$(_fleet_docs_folder_reject_reason "$root" "$folder")" ]]; then
        printf '!/%s/\n/%s/**\n!/%s/**/\n' "$folder" "$folder" "$folder"
        local ext glob unstageable
        while IFS= read -r ext; do
            [[ -n "$ext" ]] || continue
            printf '!/%s/**/*.%s\n' "$folder" "$(_fleet_gitignore_caseless "$ext")"
        done < <(_fleet_docs_extensions)
        # What the enumerator refuses although its extension is a document's:
        # a secret shape under the extension, anything hidden, and — by exact
        # path, because nothing about the name gives them away — each symlink
        # and nested repository now under the folder. Without these lines git
        # offers them to `git add .`, and one staged makes every coordination
        # commit refuse.
        while IFS= read -r glob; do
            [[ -n "$glob" ]] || continue
            printf '/%s/**/%s.*\n' "$folder" "$(_fleet_gitignore_caseless "$glob")"
        done < <(_fleet_secret_stem_globs)
        printf '/%s/**/.*\n' "$folder"
        while IFS= read -r -d '' unstageable; do
            [[ -n "$unstageable" && "$unstageable" != *$'\n'* ]] || continue
            printf '/%s\n' "$(_fleet_gitignore_escape "$unstageable")"
        done < <(_fleet_docs_unstageable_paths "$root" "$folder")
    fi

    if _fleet_docs_root_site_explicit "$root"; then
        local site workflow site_file
        site="$(_fleet_docs_root_site_folder "$root")"
        if [[ -n "$site" ]]; then
            # The site's own files by name, never the folder: see
            # _fleet_docs_site_files.
            printf '!/%s/\n/%s/**\n!/%s/**/\n' "$site" "$site" "$site"
            while IFS= read -r site_file; do
                [[ -n "$site_file" ]] && printf '!/%s/%s\n' "$site" "$(_fleet_gitignore_escape "$site_file")"
            done < <(_fleet_docs_site_files)
        fi
        workflow="$(_fleet_docs_site_workflow_path)"
        printf '!/.github/\n/.github/*\n!/.github/workflows/\n/.github/workflows/*\n!/%s\n' "$workflow"
    fi

    printf '%s\n' "$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END"
}

# -----------------------------------------------------------------------------
# Function: create_fleet_gitignore (internal)
# -----------------------------------------------------------------------------
# Writes an ALLOWLIST .gitignore for a fleet coordination root: ignore everything,
# then re-include ONLY Manifest's coordination files. This keeps the coordination
# repo from ever tracking member repos, service source, secrets, or workspace
# artifacts — the full fleet layout lives in manifest.fleet.tsv.
#
# No-clobber policy mirrors ensure_gitignore_smart(): an existing populated
# .gitignore is preserved and nothing is written beside it.
#
# Output (stdout): ".gitignore" | ".gitignore:empty-overwrite" | ".gitignore:preserved" | ""
# Returns 0 on success, 1 on write failure.
# -----------------------------------------------------------------------------
# The canonical allowlist .gitignore for ROOT, on stdout. Rendering is separate
# from writing so the DECISION function can compare a file on disk against what
# an apply would produce, instead of re-deriving the expected shape with a
# second set of greps — that second derivation is what let §77(c) ship fixed for
# the create path and broken for every existing root (§36, and §6's duplicated
# derivation).
#   $1        fleet root
#   $2..$n    extra names to re-include after the coordination set. Used by the
#             `stale` convergence to CARRY FORWARD re-include lines the file
#             already had, so converging a root can only ever ADD.
_fleet_render_allowlist_gitignore() {
    local root="$1"; shift
    local -a extra=("$@")
    cat << 'EOF'
# =============================================================================
# Manifest fleet — coordination repo .gitignore (ALLOWLIST model)
# =============================================================================
# This local-only git repo exists to satisfy Manifest's fleet-root requirement:
# date-versioned fleets commit FLEET_VERSION here, and the fleet config is tracked
# for the team. It tracks ONLY Manifest's coordination files — never member repos,
# service source, secrets, or workspace artifacts. The full fleet layout lives in
# manifest.fleet.tsv (the structure-of-record).
#
# Model: ignore everything, then re-include only the coordination files.

# Ignore everything…
/*

# …then re-include only the coordination files (all at the fleet root).
EOF
    local f
    local -a emitted=()
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        printf '!/%s\n' "$f"
        emitted+=("$f")
    done < <(_fleet_coordination_files "$root")
    # Carried-forward names, de-duplicated against what the coordination set
    # already emitted so a preserved line cannot appear twice.
    local e keep
    for e in ${extra[@]+"${extra[@]}"}; do
        [[ -n "$e" ]] || continue
        keep=true
        for f in ${emitted[@]+"${emitted[@]}"}; do
            [[ "$e" == "$f" ]] && { keep=false; break; }
        done
        [[ "$keep" == "true" ]] || continue
        printf '!/%s\n' "$e"
        emitted+=("$e")
    done
    _fleet_render_carried_docs_block "$root"
}

# Rename the staged sibling TMP over DEST, a file at the fleet root, keeping
# the mode DEST already has. On any failure DEST is untouched and TMP is gone.
#
# Not manifest_replace_file_atomically, on purpose: that helper writes THROUGH
# a symlink, and git does not read a linked .gitignore, so an allowlist written
# through one hides nothing (measured: `git add .` offered secrets.env). Here a
# link is replaced by a real file, which takes a new file's mode and not the
# link's own.
_fleet_land_staged_file() {
    local tmp="$1" dest="$2" mode
    if [[ -f "$dest" && ! -L "$dest" ]]; then
        if ! mode="$(manifest_file_mode "$dest")" || ! chmod "$mode" "$tmp" 2>/dev/null; then
            rm -f "$tmp" 2>/dev/null
            return 1
        fi
    elif [[ -d "$dest" ]]; then
        # `mv -f file dir` would move INTO the directory and report success.
        rm -f "$tmp" 2>/dev/null
        return 1
    fi
    mv -f "$tmp" "$dest" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

# Merge a scan into the roster at $2 and land it. Takes merge_update_tsv's
# arguments; its stderr (NEW:<n>, MIGRATED:<n>, or the reason for a refusal)
# is passed through. A merge that fails part way never reaches the roster.
_fleet_merge_tsv_in_place() {
    local start_file="$2" tmp="${2}.tmp.$$"
    if ! merge_update_tsv "$@" > "$tmp"; then
        rm -f "$tmp" 2>/dev/null
        return 1
    fi
    _fleet_land_staged_file "$tmp" "$start_file"
}

#   $1        destination .gitignore path
#   $2..$n    extra names to preserve (see the renderer)
_fleet_write_allowlist_gitignore() {
    local dest="$1"; shift
    local root
    root="$(dirname "$dest")"
    local tmp="${dest}.tmp.$$"
    # Write to a sibling temp then atomically rename, so an interrupted write
    # never leaves a truncated .gitignore (pattern: _manifest_config_atomic_write_timestamp).
    # The re-include lines are rendered from _fleet_coordination_files, the same
    # list the stager and its verifier read (§77(c)).
    if ! _fleet_render_allowlist_gitignore "$root" "$@" > "$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null
        return 1
    fi
    _fleet_land_staged_file "$tmp" "$dest"
}

# The coordination names that are FIXED for every fleet, i.e. every entry of
# _fleet_coordination_files except the configurable version file. Kept as its
# own function so the staleness test below can say "the re-include set differs
# only in the version-file line" without hardcoding a second copy of the list.
_fleet_fixed_coordination_files() {
    printf '%s\n' .gitignore manifest.fleet.config.yaml manifest.fleet.tsv CHANGELOG_FLEET.md
}

# Drop the re-include line for any name that is NOT one of the fixed four. What
# remains is byte-identical across every fleet regardless of fleet.version_file,
# so two normalized texts being equal means the two files differ ONLY in which
# version file they re-include.
_fleet_gitignore_normalize() {
    local fixed_pat
    fixed_pat="$(_fleet_fixed_coordination_files | paste -sd'|' -)"
    # The carried-documentation block is dropped whole, markers included. It
    # is Manifest's own and is regenerated from config on every render, so two
    # files that differ only in that block differ in nothing an operator wrote.
    #
    # A block is the lines from a begin marker to the NEXT end marker. A begin
    # marker with no end marker after it is NOT a block: everything below it is
    # the operator's, and reading it as Manifest's — which the first cut did —
    # made such a file compare equal to canonical, be rewritten whole, and lose
    # every line after the marker (found by the steward's third pass, with an
    # operator's own exclusion deleted and the excluded file committed). So the
    # lines are held and only a CLOSED block is dropped.
    awk -v fixed="$fixed_pat" -v begin="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN" -v end="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END" '
        BEGIN { n = split(fixed, a, "|"); for (i = 1; i <= n; i++) keep["!/" a[i]] = 1 }
        { line[NR] = $0 }
        END {
            open = 0
            for (i = 1; i <= NR; i++) {
                if (line[i] == begin && !open) open = i
                else if (open && line[i] == end) { for (j = open; j <= i; j++) drop[j] = 1; open = 0 }
            }
            for (i = 1; i <= NR; i++) {
                if (i in drop) continue
                if (line[i] ~ /^!\// && !(line[i] in keep)) continue
                print line[i]
            }
        }
    '
}

# The re-include names a file carries that are OUTSIDE the fixed four, one per
# line. These are the lines a convergence must carry forward: one of them may be
# a superseded version-file name, and any of them may be the operator's.
#
# There is deliberately no attempt to tell those two apart. The first cut tried,
# by counting: "the CLI has only ever written one variable line, so a count above
# one means the operator added it." That is true and useless — it says nothing
# about a count of exactly one, and a root where the operator deleted the
# re-include for a version file their scheme never creates and added one of their
# own has a count of one, normalizes identically to canonical, and was therefore
# classified as ours and REWRITTEN. Reproduced: `!/RUNBOOK.md` lost, and the
# announcement told the operator it had been their version file. The count was a
# proxy for authorship, and authorship is not recoverable from this file.
#
# So the write is additive instead and the question stops mattering: preserve
# every variable line, add whatever the coordination set is missing. A stale
# re-include for a file that does not exist is inert in git; a dropped operator
# line is not.
# True when FILE already re-includes NAME. Used so the two warnings state what
# is actually wrong instead of asserting it — a remediation that is already
# satisfied is worse than none, because following it changes nothing and the
# warning returns.
_fleet_gitignore_has_include() {
    grep -qxF "!/$2" "$1" 2>/dev/null
}

_fleet_gitignore_variable_include_names() {
    local file="$1"
    local fixed_pat
    fixed_pat="$(_fleet_fixed_coordination_files | paste -sd'|' -)"
    # Re-includes inside the carried-documentation block are NOT carried
    # forward: the block is rendered from config, so carrying its lines would
    # keep the subtree exposed after `fleet.carry_docs` is switched off.
    # Only a CLOSED block is skipped; see _fleet_gitignore_normalize.
    awk -v fixed="$fixed_pat" -v begin="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN" -v end="$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END" '
        BEGIN { n = split(fixed, a, "|"); for (i = 1; i <= n; i++) keep["!/" a[i]] = 1 }
        { line[NR] = $0 }
        END {
            open = 0
            for (i = 1; i <= NR; i++) {
                if (line[i] == begin && !open) open = i
                else if (open && line[i] == end) { for (j = open; j <= i; j++) drop[j] = 1; open = 0 }
            }
            for (i = 1; i <= NR; i++) {
                if (i in drop) continue
                l = line[i]
                if (l ~ /^!\// && !(l in keep)) { sub(/^!\//, "", l); if (!(l in seen)) { seen[l] = 1; print l } }
            }
        }
    ' "$file"
}

# The decision create_fleet_gitignore will take for ROOT, without taking it —
# so a preview can say what an apply would write and the two cannot disagree
# (the decision lives here and nowhere else).
#   create | empty-overwrite | current | stale | preserved-stale | preserved
#
# `stale` and `preserved-stale` were added 2026-09-07 (§77(c)). Before them this
# function answered `current` on the header + `/*` check ALONE and never looked
# at the re-include lines, so §77(c)'s one-list fix reached freshly created roots
# and no existing one: rename fleet.version_file on an initialised root and the
# .gitignore kept re-including the old name while the stager force-added the new
# one, leaving the new version file invisible to the operator's own `git add .`.
#
# `stale` means the MANAGED BLOCK is intact — every line outside the re-include
# set is byte-identical to what the writer produces — so the file can be
# regenerated without losing anything the operator wrote in it. It does NOT mean
# the re-include lines are all ours, and the first cut's attempt to claim that is
# recorded on _fleet_gitignore_variable_include_names above: authorship of a
# re-include line is not recoverable from the file, and the count-based proxy
# lost an operator's line on a fixture. The convergence is therefore ADDITIVE —
# it carries every existing variable line forward — which removes the need to
# know. Anything whose managed block has been edited is `preserved-stale`:
# announced, never written, because regenerating it would discard those edits.
_fleet_gitignore_decision() {
    local fleet_root="$1"
    local gitignore_file="$fleet_root/.gitignore"

    [[ -f "$gitignore_file" ]] || { echo "create"; return 0; }

    if grep -q 'coordination repo .gitignore (ALLOWLIST model)' "$gitignore_file" 2>/dev/null \
       && grep -qxF '/*' "$gitignore_file" 2>/dev/null; then
        # An opening block marker with no closing one: never written, in any
        # arm. Decided first, so no comparison below can read the operator's
        # lines under that marker as Manifest's.
        if _fleet_gitignore_block_is_truncated "$gitignore_file"; then
            echo "preserved-stale"; return 0
        fi
        # BOTH comparisons are against canonical rendered WITH the names the
        # file already carries. Using the bare canonical for the `current` test
        # made convergence non-idempotent: an additively converged file carries
        # an extra re-include forever, so it could never be byte-equal to the
        # bare rendering and every subsequent run answered `stale` and rewrote
        # it again. Caught by asserting a second decision reads `current`, which
        # is the only reason the test suite noticed.
        local -a carried=()
        local n
        while IFS= read -r n; do [[ -n "$n" ]] && carried+=("$n"); done \
            < <(_fleet_gitignore_variable_include_names "$gitignore_file")
        local canonical
        canonical="$(_fleet_render_allowlist_gitignore "$fleet_root" \
            ${carried[@]+"${carried[@]}"} 2>/dev/null)"
        if [[ "$(cat "$gitignore_file" 2>/dev/null)" == "$canonical" ]]; then
            echo "current"; return 0
        fi
        if [[ "$(_fleet_gitignore_normalize < "$gitignore_file")" \
              == "$(printf '%s\n' "$canonical" | _fleet_gitignore_normalize)" ]]; then
            echo "stale"; return 0
        fi
        # The operator has edited the file, so it is never regenerated. But the
        # carried-documentation block is Manifest's own, and when it is out of
        # date — the key was switched, or a symlink appeared under the folder —
        # leaving it would let git offer that link to `git add .` (found by the
        # steward's second pass). `preserved-block` rewrites the lines between
        # the two markers and nothing else.
        if [[ "$(_fleet_gitignore_block_of "$gitignore_file")" != "$(_fleet_render_carried_docs_block "$fleet_root" 2>/dev/null)" ]]; then
            echo "preserved-block"; return 0
        fi
        echo "preserved-stale"; return 0
    fi

    # Only a file with no text at all is replaced (TRACKER §3(b)). This used to
    # count rules, so a root .gitignore of comments - the operator's own text -
    # read as empty and was overwritten with the allowlist.
    if manifest_file_is_blank "$gitignore_file"; then
        echo "empty-overwrite"; return 0
    fi
    echo "preserved"
}

# True when DIR is itself the root of a git work tree (has its own .git), as
# opposed to merely being nested inside a parent repo. Reuses the discovery
# helper when loaded; falls back to a direct .git check so it is correct in any
# sourcing order.
_fleet_dir_is_own_git_repo() {
    local dir="$1"
    if declare -F _manifest_dir_is_own_git_repository >/dev/null 2>&1; then
        _manifest_dir_is_own_git_repository "$dir"
    elif declare -F manifest_discovery_is_git_repository >/dev/null 2>&1; then
        manifest_discovery_is_git_repository "$dir"
    else
        [[ -d "$dir/.git" ]] || [[ -f "$dir/.git" ]]
    fi
}

create_fleet_gitignore() {
    local fleet_root="$1"
    local gitignore_file="$fleet_root/.gitignore"

    case "$(_fleet_gitignore_decision "$fleet_root")" in
        create)
            _fleet_write_allowlist_gitignore "$gitignore_file" || return 1
            echo ".gitignore"; return 0
            ;;
        # Idempotent: an existing allowlist is already correct — clean no-op.
        current)
            return 0
            ;;
        empty-overwrite)
            _fleet_write_allowlist_gitignore "$gitignore_file" || return 1
            echo ".gitignore:empty-overwrite"; return 0
            ;;
        # Ours, and out of date: the re-include set no longer matches
        # _fleet_coordination_files. Provably carries nothing the operator
        # wrote (see the decision function), so converge it — announced,
        # because rewriting a tracked file the operator did not ask about is
        # exactly the silent-write class §73 was filed for.
        stale)
            # ADDITIVE: carry every existing variable re-include forward. One of
            # them may be a superseded version-file name and any of them may be
            # the operator's, and this file cannot tell them apart — so it keeps
            # both rather than guessing, and the announcement says only what it
            # ADDED. The first cut named the carried line as the outgoing
            # version file, which on an operator's line was simply false.
            local -a carry=()
            local n
            while IFS= read -r n; do [[ -n "$n" ]] && carry+=("$n"); done \
                < <(_fleet_gitignore_variable_include_names "$gitignore_file")
            local want
            want="$(_fleet_root_version_name "$fleet_root")"
            # Sample BEFORE the write. The write is what adds the line, so
            # asking afterwards always answers "present" and the message would
            # never take the branch it exists for.
            local had_want=false
            _fleet_gitignore_has_include "$gitignore_file" "$want" && had_want=true
            _fleet_write_allowlist_gitignore "$gitignore_file" \
                ${carry[@]+"${carry[@]}"} || return 1
            if declare -F log_warning >/dev/null 2>&1; then
                # Only CLAIM the version line was missing when it actually was.
                # Both arms used to assert it unconditionally, and neither
                # tested it: `stale` also fires when the set merely needs
                # reordering, and then the message named a line that was
                # already present.
                if [[ "$had_want" == "true" ]]; then
                    log_warning "Fleet root .gitignore was out of step with the coordination file list; rewrote it and kept every existing rule. Commit it with the coordination files."
                else
                    log_warning "Fleet root .gitignore did not re-include '${want}' (fleet.version_file); added it and kept every existing rule. Commit it with the coordination files."
                fi
            fi
            echo ".gitignore:stale-updated"; return 0
            ;;
        # The operator's file, with Manifest's own block out of date. Only the
        # block is written; the announcement says so.
        preserved-block)
            local new_block tmp="${gitignore_file}.tmp.$$"
            new_block="$(_fleet_render_carried_docs_block "$fleet_root")"
            if ! _fleet_gitignore_with_block "$new_block" < "$gitignore_file" > "$tmp" 2>/dev/null \
               || ! _fleet_land_staged_file "$tmp" "$gitignore_file"; then
                rm -f "$tmp" 2>/dev/null
                return 1
            fi
            if declare -F log_warning >/dev/null 2>&1; then
                log_warning "Fleet root .gitignore has local edits, so only Manifest's own carried-documentation block was updated; every other line is as you left it. Commit it with the coordination files."
            fi
            echo ".gitignore:block-updated"; return 0
            ;;
        # Diverged, but not provably ours. Never written — the operator's lines
        # exist BECAUSE Manifest has never rewritten this file. Say precisely
        # what is wrong so the one-line repair is obvious.
        preserved-stale)
            local want
            want="$(_fleet_root_version_name "$fleet_root")"
            if _fleet_gitignore_block_is_truncated "$gitignore_file" && declare -F log_warning >/dev/null 2>&1; then
                log_warning "Fleet root .gitignore opens Manifest's carried-documentation block and never closes it, so nothing in the file was changed. Put the closing line back ('$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END'), or delete the opening one."
            fi
            if declare -F log_warning >/dev/null 2>&1; then
                # `preserved-stale` means "the managed block was edited", which
                # is NOT the same as "the version line is missing" — the first
                # cut said the latter unconditionally. An operator who appended
                # one ordinary rule to an otherwise-correct root was told to add
                # a line that was already there: following the advice appends a
                # duplicate and the warning fires again next run, with no way to
                # clear it by doing as instructed.
                if _fleet_gitignore_has_include "$gitignore_file" "$want"; then
                    log_warning "Fleet root .gitignore has local edits to the managed block, so it was left alone. Its re-include for '${want}' is present and correct; no action needed unless you want Manifest to manage this file again."
                else
                    log_warning "Fleet root .gitignore does not re-include '${want}' (fleet.version_file) and has local edits, so it was left alone. Add the line '!/${want}' to keep that file visible to git."
                fi
            fi
            echo ".gitignore:preserved-stale"; return 0
            ;;
    esac

    # A curated .gitignore is already here and is not the allowlist. Never touch
    # it, and never write beside it — the coordination-repo allowlist is short
    # enough to state directly. A file of comments alone was overwritten until
    # the comments-only change; it is kept now, and it hides nothing, so say
    # what that leaves and how to get the allowlist.
    if ! grep -qvE '^[[:space:]]*(#|$)' "$gitignore_file" 2>/dev/null \
       && declare -F log_warning >/dev/null 2>&1; then
        log_warning "Fleet root .gitignore holds only comments, so it was kept and no allowlist was written. Member folders show as untracked in the coordination repository. Delete the file and run the command again to get the allowlist, or add '/*' and the re-include lines yourself."
    fi
    echo ".gitignore:preserved"
    return 0
}

# =============================================================================
# INTERNAL: fleet init (Phase 2 of init fleet)
# =============================================================================

# -----------------------------------------------------------------------------
# Function: _fleet_init (internal)
# -----------------------------------------------------------------------------
# Initializes a new fleet in the current directory.
#
# Called from manifest_init_fleet (Phase 2) in modules/core/manifest-init.sh.
#
# Reads the reviewed selections from manifest.fleet.tsv (written by Phase 1 /
# _fleet_start, or by `manifest init` on a fleet) and initializes the selected
# directories. Phase 2 requires the TSV — there is no auto-discovery fallback
# (that path was retired with the internal `--_autodiscover` flag once
# `manifest init` moved onto the two-phase rails).
#
# BEHAVIOR:
#   1. Reads selected directories from manifest.fleet.tsv
#   2. Bootstraps each directory (git init, .gitignore, optional gh repo)
#   3. Scaffolds each incomplete member via ensure_repo_scaffold (same shared
#      path as `init repo` — required files + crawl privacy + release gate +
#      .env.example). Members that already have the full init set are skipped.
#   4. Creates skeleton manifest.fleet.config.yaml + manifest.config.local.yaml
#   5. Validates the configuration
#
# ARGUMENTS:
#   --name NAME                  Fleet name (prompted if not provided)
#   --template                   Use minimal template (no comments)
#   --force                      Overwrite existing manifest.fleet.config.yaml
#   --create-repo-private        After init, gh-create a private GitHub repo per dir
#   --create-repo-public         After init, gh-create a public  GitHub repo per dir
#
# EXIT CODES:
#   0  All directories initialized (and gh ok if requested)
#   1  One or more directories failed to init or to create their gh repo
#   2  TSV references one or more directories that don't exist on disk
# -----------------------------------------------------------------------------
_fleet_init() {
    local fleet_name=""
    local minimal_template=false
    local force=false
    local create_repo_visibility=""
    local _fleet_init_status=0

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --name)
                if [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
                    log_error "--name requires a value"
                    return 1
                fi
                fleet_name="$2"; shift 2 ;;
            --template) minimal_template=true; shift ;;
            --force) force=true; shift ;;
            --create-repo-private)
                create_repo_visibility=$(_manifest_parse_create_repo_flag "$create_repo_visibility" "private") || return 1
                shift ;;
            --create-repo-public)
                create_repo_visibility=$(_manifest_parse_create_repo_flag "$create_repo_visibility" "public") || return 1
                shift ;;
            *) shift ;;
        esac
    done

    # Pre-flight gh ONCE before the per-row loop. _manifest_require_gh
    # memoizes the success result so subsequent calls inside
    # _fleet_init_directory are no-ops (TTL bounds staleness).
    if [[ -n "$create_repo_visibility" ]]; then
        _manifest_github_repo_target "$(pwd)/manifest-owner-probe" >/dev/null || return 1
        if ! _manifest_require_gh; then
            return 1
        fi
    fi

    local target_dir="$(pwd -P)"
    local config_file="$target_dir/manifest.fleet.config.yaml"
    local start_file="$target_dir/manifest.fleet.tsv"

    # Detect an already-initialized fleet. We deliberately do NOT bail here:
    # re-running `init fleet` on an existing fleet is an expected, idempotent
    # operation that backfills any members still missing their Manifest files
    # (no-clobber, see the scaffold loop below) WITHOUT disturbing the curated
    # config. When the config already exists and --force was not given we only
    # PRESERVE it (skip the regeneration block below); --force remains the
    # explicit "regenerate config from scratch" escape hatch.
    local config_preexisting=false
    if [[ -f "$config_file" ]] && [[ "$force" != "true" ]]; then
        config_preexisting=true
        log_info "Fleet already initialized — preserving config, backfilling members"
    fi

    # Phase 2 requires the reviewed selection file. It is written by Phase 1
    # (`manifest init fleet` with no TSV) or by `manifest init` on a fleet;
    # there is no auto-discovery fallback here.
    if [[ ! -f "$start_file" ]]; then
        log_warning "No selection file found."
        echo ""
        echo "  Run first:  manifest init fleet   (scan and select directories)"
        echo "  Or:         manifest init         (discover and register git repos)"
        return 1
    fi

    local selected
    selected=$(parse_start_tsv "$start_file") || return 1
    _fleet_assert_direct_init_selections "$target_dir" "$selected" || return 1

    echo ""
    echo "╔══════════════════════════════════════════════════════════════════════╗"
    echo "║                  MANIFEST INIT FLEET (PHASE 2/2)                    ║"
    echo "╚══════════════════════════════════════════════════════════════════════╝"
    echo ""

    # Get fleet name if not provided. Prompt only when interactive; a
    # non-interactive apply (-y in CI/automation, consent model C) must not
    # block on or abort at the prompt — it falls back to the directory-derived
    # default. (`read` on EOF returns non-zero, which would trip the CLI's
    # set -e — hence the TTY guard rather than a bare `read`.)
    if [[ -z "$fleet_name" ]]; then
        local default_name
        default_name=$(basename "$target_dir" | tr '[:upper:]' '[:lower:]' | tr '_' '-')
        # Only prompt when we're actually (re)generating the config. On a
        # preserve-run the name is cosmetic (config is untouched), so fall back
        # to the default silently rather than asking for a value we won't write.
        if [[ -t 0 ]] && [[ "$config_preexisting" != "true" ]]; then
            echo "Enter fleet name (default: $default_name):"
            read -r fleet_name || true
        fi
        fleet_name="${fleet_name:-$default_name}"
    fi

    echo "Initializing fleet: $fleet_name"
    echo "Location: $target_dir"
    echo ""

    # Generate skeleton manifest.fleet.config.yaml — but never clobber a curated
    # config on a re-run. When it already exists and --force was not given,
    # preserve it verbatim and fall through to the member backfill below.
    if [[ "$config_preexisting" == "true" ]]; then
        echo "Preserving existing manifest.fleet.config.yaml (use --force to regenerate)..."
        echo "✓ Preserved: $config_file"
    else
        echo "Creating manifest.fleet.config.yaml..."

        if [[ "$minimal_template" == "true" ]]; then
            _generate_minimal_manifest "$config_file" "$fleet_name"
        else
            _generate_full_manifest "$config_file" "$fleet_name"
        fi

        echo "✓ Created: $config_file"
    fi

    # Create manifest.config.local.yaml if it doesn't exist
    local local_config="$target_dir/manifest.config.local.yaml"
    if [[ ! -f "$local_config" ]]; then
        echo ""
        echo "Creating manifest.config.local.yaml..."
        cat > "$local_config" << 'EOF'
# Fleet-specific configuration (git-ignored)
# See manifest.fleet.config.yaml for fleet definition

fleet:
  mode: "auto"
  # parallel: true
  # push_strategy: "batched"
EOF
        echo "✓ Created: $local_config"
    fi

    # Ensure the fleet ROOT is itself a git repo with a coordination allowlist.
    # All fleet roots get this: date-versioned fleets must commit FLEET_VERSION
    # here, and every fleet benefits from a tracked, shareable config. The repo is
    # LOCAL-ONLY — no remote is added. The allowlist guarantees only coordination
    # files can ever be tracked (never member repos, service source, or secrets).
    echo ""
    if _fleet_dir_is_own_git_repo "$target_dir"; then
        echo "Fleet-root git repo: present"
    else
        if git -C "$target_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            log_warning "Fleet root is nested inside a parent git repo; creating a separate local-only coordination repo here."
        fi
        echo "Initializing fleet-root git repo (local-only, no remote)..."
        if git init -b main "$target_dir" >/dev/null 2>&1 || git init "$target_dir" >/dev/null 2>&1; then
            echo "✓ git init: $(basename "$target_dir")"
        else
            log_error "Could not git init fleet root: $target_dir (fleet ship needs a git root)"
            _fleet_init_status=1
        fi
    fi
    local _fleet_root_gi
    if _fleet_root_gi=$(create_fleet_gitignore "$target_dir"); then
        case "$_fleet_root_gi" in
            .gitignore) echo "✓ Created: $target_dir/.gitignore (coordination allowlist)" ;;
            .gitignore:empty-overwrite) echo "✓ Wrote coordination allowlist into empty $target_dir/.gitignore" ;;
            .gitignore:preserved) echo "✓ Preserved: $target_dir/.gitignore (existing file kept — coordination allowlist not applied)" ;;
            # The two §77(c) answers. Without arms here this path reported
            # nothing for a file it had just rewritten — the log_warning still
            # reaches the operator on stderr, but the ✓ summary silently
            # skipped a line, which is the surface-drift class §11 covers.
            .gitignore:stale-updated) echo "✓ Updated: $target_dir/.gitignore (re-include added for the configured version file; existing rules kept)" ;;
            .gitignore:preserved-stale) echo "✓ Preserved: $target_dir/.gitignore (locally edited — see the warning above for the one line to add)" ;;
            .gitignore:block-updated) echo "✓ Updated: $target_dir/.gitignore (only Manifest's carried-documentation block; your own lines kept)" ;;
        esac
    else
        log_error "Could not write fleet-root .gitignore in $target_dir"
        _fleet_init_status=1
    fi

    # --- Bootstrap the reviewed selections (start_file guaranteed present) ---
    if [[ -f "$start_file" ]]; then
        echo ""
        echo "Reading selections from: $start_file"

        if [[ -z "$selected" ]]; then
            log_warning "No directories selected in $start_file"
            echo "Edit the file and set SELECT to 'true' for directories to include."
            return 0
        fi

        # Bootstrap each selected directory (git init, .gitignore, optional gh).
        # Per-row outcomes accumulate into arrays so the fix-it block can name
        # the offending paths instead of just counting them.
        local init_count=0 gh_ok_count=0 scaffold_count=0 skipped_complete_count=0
        local missing_paths=() init_failed_paths=() gh_failed_paths=()
        echo ""
        echo "Initializing selected directories..."

        # parse_start_tsv emits NAME PATH HAS_GIT BRANCH — no remote URL since §45.
        while IFS=$'\t' read -r name path has_git branch; do
            [[ -z "$name" ]] && continue
            local abs_path="$target_dir/${path#./}"

            local _init_rc
            _fleet_init_directory "$abs_path" "$has_git" "$create_repo_visibility"
            _init_rc=$?
            case $_init_rc in
                0)
                    init_count=$((init_count+1))
                    [[ -n "$create_repo_visibility" ]] && gh_ok_count=$((gh_ok_count+1))
                    ;;
                1)
                    init_failed_paths+=("$path")
                    ;;
                2)
                    init_count=$((init_count+1))
                    gh_failed_paths+=("$path")
                    ;;
                3)
                    missing_paths+=("$path")
                    ;;
            esac

            # Make the member Manifest-trackable via the SAME shared scaffold
            # `init repo` uses (ensure_repo_scaffold). Pass over members that
            # already have the full init set — re-running fleet init must not
            # sprinkle .manifest sidecars onto complete repos. Incomplete
            # members still get no-clobber backfill of whatever is missing.
            # Run only when directory init succeeded (rc 0 / 2); skip rc 1/3.
            # NO commit (files land uncommitted, parity with `init repo`).
            #
            # `report` is passed EXPLICITLY, and the explicitness is the fix
            # (§73). ensure_repo_scaffold defaults its gitignore mode to
            # `upgrade`, and this call sends both stdout and stderr to
            # /dev/null — so a fleet init used to APPEND advised rules to every
            # incomplete member's existing .gitignore with the count
            # announcement discarded. That falsified the sentence in
            # manifest-init.sh that makes appending to a file Manifest does not
            # own defensible at all: "the count is always announced before it is
            # written". True on `init repo`, false here, and here is the path
            # that touches N repos at once.
            #
            # The mode governs ONE branch: an existing .gitignore that already
            # has real entries. A member with no .gitignore, or an empty one,
            # still gets a full generated file in `report` mode — so no member
            # is left unprotected by this change; what stops is the silent
            # mutation of a file the user maintains. Ship and refresh already
            # behave this way, which is what makes this the consistent choice
            # rather than a new policy.
            if [[ ( "$_init_rc" -eq 0 || "$_init_rc" -eq 2 ) ]] \
                && declare -F ensure_repo_scaffold >/dev/null 2>&1; then
                if declare -F manifest_repo_scaffold_is_complete >/dev/null 2>&1 \
                    && manifest_repo_scaffold_is_complete "$abs_path"; then
                    echo "  skip scaffold: $path (already initialized)"
                    skipped_complete_count=$((skipped_complete_count + 1))
                else
                    (
                        cd "$abs_path" || exit 0
                        export MANIFEST_CLI_PROJECT_ROOT="$abs_path"
                        ensure_repo_scaffold "$abs_path" report >/dev/null 2>&1
                    ) || true
                    scaffold_count=$((scaffold_count + 1))
                fi
            fi
        done <<< "$selected"

        local missing_count=${#missing_paths[@]}
        local init_failed_count=${#init_failed_paths[@]}
        local gh_failed_count=${#gh_failed_paths[@]}

        echo ""
        if (( missing_count > 0 || init_failed_count > 0 )); then
            echo "Initialized: $init_count   Missing: $missing_count   Failed: $init_failed_count"
        else
            echo "Initialized: $init_count"
        fi
        echo "Scaffolded:  $scaffold_count incomplete member(s); skipped $skipped_complete_count already-initialized"
        if [[ -n "$create_repo_visibility" ]]; then
            echo "GitHub ($create_repo_visibility): $gh_ok_count ready, $gh_failed_count failed"
        fi

        # Strict exit-code rule: real failures (init / gh) outrank config
        # errors (missing). CI/automation parses status without grepping
        # English; ordering matches severity.
        if (( init_failed_count > 0 || gh_failed_count > 0 )); then
            _fleet_init_status=1
        elif (( missing_count > 0 )); then
            _fleet_init_status=2
        fi

        if (( missing_count + init_failed_count + gh_failed_count > 0 )); then
            local p
            echo ""
            echo "Issues to resolve:"
            if (( missing_count > 0 )); then
                echo ""
                echo "  Missing paths (TSV references directories that don't exist):"
                for p in "${missing_paths[@]}"; do
                    echo "    - $p"
                done
                echo "    Fix: edit manifest.fleet.tsv to correct these paths or remove their"
                echo "         rows, then re-run: manifest init fleet --force"
            fi
            if (( init_failed_count > 0 )); then
                echo ""
                echo "  git init failed:"
                for p in "${init_failed_paths[@]}"; do
                    echo "    - $p"
                done
                echo "    Fix: check directory permissions / disk space, then re-run."
            fi
            if (( gh_failed_count > 0 )); then
                echo ""
                echo "  GitHub repo creation failed:"
                for p in "${gh_failed_paths[@]}"; do
                    echo "    - $p"
                done
                echo "    Fix: verify 'gh auth status' and that the repo name is available;"
                echo "         re-run after resolving, or create manually with:"
                echo "           gh repo create <name> --$create_repo_visibility --source=<path> --remote=origin"
            fi
        fi

        # Refresh the TSV's git metadata for any directories the loop just
        # git-init'd — but ONLY on a first-time apply. On a re-run/backfill
        # (config preexisting) the TSV is a curated membership list, so we
        # preserve it byte-for-byte exactly like the config: a merge rescan
        # would drop any curated row the (shallower, adaptive) scan doesn't
        # re-find. Users who want to re-scan run `manifest update fleet`.
        echo ""
        if [[ "$config_preexisting" == "true" ]]; then
            echo "Preserving manifest.fleet.tsv (curated membership — run 'manifest update fleet' to rescan)..."
            echo "✓ Preserved: $start_file"
        else
            echo "Refreshing manifest.fleet.tsv..."
            local all_dirs _refresh_depth
            # Rescan at the depth that PRODUCED this TSV (its recorded "# Depth:"
            # header), not a fresh `auto` resolve — otherwise a TSV written at an
            # explicit deeper --depth would be rewritten at the shallower adaptive
            # depth, dropping its deeper rows (§7.3). Fall back to auto if absent.
            _refresh_depth="$(_fleet_tsv_header_depth "$start_file")"
            if [[ -n "$_refresh_depth" ]]; then
                _refresh_depth="$(manifest_fleet_resolve_depth "$_refresh_depth" "$target_dir")" || _refresh_depth=5
            else
                _refresh_depth="$(manifest_fleet_resolve_depth auto "$target_dir")" || _refresh_depth=5
            fi
            all_dirs=$(discover_all_directories "$target_dir" "$_refresh_depth")
            if [[ -n "$all_dirs" ]]; then
                local _merge_stderr
                if _merge_stderr="$(_fleet_merge_tsv_in_place "$all_dirs" "$start_file" "$target_dir" "$_refresh_depth" 2>&1)"; then
                    echo "✓ Updated: $start_file"
                else
                    [[ -n "$_merge_stderr" ]] && printf '%s\n' "$_merge_stderr" >&2
                    log_error "manifest.fleet.tsv was not updated; the existing file is unchanged"
                    _fleet_init_status=1
                fi
            fi
        fi

        local service_count=0
        while IFS=$'\t' read -r _n _p _t _h _u _b _v; do
            [[ -z "$_n" ]] && continue
            service_count=$((service_count+1))
        done <<< "$selected"
        echo ""
        echo "✓ Fleet inventory: $service_count service(s) in manifest.fleet.tsv"
    fi

    # Validate the final configuration
    echo ""
    echo "Validating configuration..."
    if load_fleet_config "$target_dir"; then
        if validate_fleet_config; then
            echo ""
            echo "╔══════════════════════════════════════════════════════════════════════╗"
            echo "║                     FLEET INITIALIZED SUCCESSFULLY                   ║"
            echo "╚══════════════════════════════════════════════════════════════════════╝"
            echo ""
            echo "Next steps:"
            echo "  1. Review manifest.fleet.config.yaml and adjust service configuration"
            echo "  2. Run 'manifest status' to see fleet overview"
            echo "  3. Run 'manifest init fleet --connect -y' to clone/pull all services"
            echo "  4. Run 'manifest ship fleet patch' for first coordinated release"
            echo ""
        fi
    fi

    return $_fleet_init_status
}

# -----------------------------------------------------------------------------
# Function: _generate_minimal_manifest (internal)
# -----------------------------------------------------------------------------
_generate_minimal_manifest() {
    local config_file="$1"
    local fleet_name="$2"

    cat > "$config_file" << EOF
fleet:
  name: "$fleet_name"
  versioning: "date"
  carry_docs: true
EOF
}

# -----------------------------------------------------------------------------
# Function: _generate_full_manifest (internal)
# -----------------------------------------------------------------------------
_generate_full_manifest() {
    local config_file="$1"
    local fleet_name="$2"

    cat > "$config_file" << EOF
# =============================================================================
# MANIFEST FLEET CONFIGURATION
# =============================================================================
# Generated by: manifest init fleet
# Date: $(date -u '+%Y-%m-%d %H:%M:%S UTC')
#
# This file defines a collection of related repositories ("fleet") that
# Manifest CLI manages together for coordinated versioning and releases.
# =============================================================================

fleet:
  name: "$fleet_name"
  description: "Fleet managed by Manifest CLI"
  versioning: "date"
  version_file: "FLEET_VERSION"
  # Carry the fleet's documentation in this coordination repo: the documents
  # under docs/ (or the folder docs.fleet_root.folder names), staged by name.
  # Documents only — Markdown, text, PDF, images — and never a hidden or
  # secret-shaped file. Remove the line and the root carries its coordination
  # files alone.
  carry_docs: true

EOF

    # Add operations section
    cat >> "$config_file" << 'EOF'
# =============================================================================
# GITHUB TOPICS (opt-in; off while commented out)
# =============================================================================
# Derive GitHub topics from each member's dot-separated repo name and push
# the missing ones (additive-only) on `manifest update fleet -y`. Modes:
#   inner          fidence.service.accounting.avalara -> service, accounting
#   all-but-first  fidence.service.accounting.avalara -> service, accounting, avalara
#   all            every slug becomes a topic
# topics:
#   from_name: inner

# =============================================================================
# OPERATIONS
# =============================================================================
operations:
  default_bump: "patch"
  parallel: true
  max_parallel: 4

  commit:
    strategy: "per-service"

  push:
    strategy: "batched"

# =============================================================================
# CHANGELOG
# =============================================================================
changelog:
  unified:
    enabled: true
    file: "CHANGELOG_FLEET.md"
    include:
      summary_table: true
      breaking_changes: true
      per_service_sections: true
      compatibility_matrix: true

  per_service:
    enabled: true

# =============================================================================
# VALIDATION
# =============================================================================
# Fleet apply delegates each releaseable member to `manifest ship repo -y`,
# which auto-commits that member's pending changes as part of the release
# (subject to the gate-drift snapshot rules), so a fleet apply SHIPS dirty
# members rather than refusing them. Only `--require-clean` requires every tree to
# be clean and refuses otherwise. There is no validation: block here —
# config that advertised a toggle the CLI ignores was removed (see CLI
# TRACKER §2.8, following the require_expected_branch precedent).
EOF
}

# =============================================================================
# COMMAND: discover fleet (alias for update fleet --dry-run)
# =============================================================================

# -----------------------------------------------------------------------------
# Function: fleet_discover
# -----------------------------------------------------------------------------
# Alias for 'update fleet --dry-run'.
# All discovery logic now lives in fleet_update.
# -----------------------------------------------------------------------------
fleet_discover() {
    if [[ "${1:-}" == "help" || "${1:-}" == "--help" ]]; then
        _render_help \
            "manifest discover fleet [--depth N|auto] [--json] [--quiet]" \
            "Discover repositories for fleet membership without writing changes."
        return 0
    fi
    fleet_update --dry-run "$@"
}

# =============================================================================
# INTERNAL: fleet sync (called by 'manifest init fleet --connect')
# =============================================================================

# -----------------------------------------------------------------------------
# Function: _fleet_validate_clone_path (internal)
# -----------------------------------------------------------------------------
# Validates that a fleet service path is safely under MANIFEST_CLI_FLEET_ROOT.
# Pure string check — no filesystem writes, so a malformed config can't
# create stray directories outside the fleet root before being rejected.
#
# Rejects: absolute paths, empty paths, any '..' segment.
# (Symlink-based escapes are not covered by this check.)
#
# Returns: 0 if safe, 1 otherwise.
# -----------------------------------------------------------------------------
_fleet_validate_clone_path() {
    local path="$1"
    [[ -z "$path" ]] && return 1
    [[ "$path" = /* ]] && return 1
    case "/$path/" in
        */../*) return 1 ;;
    esac
    return 0
}

# -----------------------------------------------------------------------------
# Function: _fleet_sync (internal)
# -----------------------------------------------------------------------------
# Synchronizes all fleet services (clone missing, pull existing).
# Called from manifest_init_connect_fleet in modules/core/manifest-init-connect.sh.
#
# ARGUMENTS:
#   --parallel, -p   Run in parallel (default based on config)
#   --clone-only     Only clone missing, don't pull existing
#   --pull-only      Only pull existing, don't clone missing
# -----------------------------------------------------------------------------
_fleet_sync() {
    if ! _fleet_require_initialized "sync"; then
        return 1
    fi

    local parallel=$(get_fleet_config_value "parallel" "$MANIFEST_CLI_FLEET_DEFAULT_PARALLEL")
    local clone_only=false
    local pull_only=false
    local dry_run=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --parallel) parallel=true; shift ;;
            --clone-only) clone_only=true; shift ;;
            --pull-only) pull_only=true; shift ;;
            --dry-run) dry_run=true; shift ;;
            *) shift ;;
        esac
    done

    echo ""
    echo "╔══════════════════════════════════════════════════════════════════════╗"
    if [[ "$dry_run" == "true" ]]; then
        echo "║                  MANIFEST FLEET SYNC (DRY RUN)                       ║"
    else
        echo "║                         MANIFEST FLEET SYNC                          ║"
    fi
    echo "╚══════════════════════════════════════════════════════════════════════╝"
    echo ""

    if [[ "$dry_run" == "true" ]]; then
        _fleet_sync_dry_run "$clone_only" "$pull_only" "$parallel"
        return 0
    fi

    if [[ "$parallel" == "true" ]]; then
        _fleet_sync_parallel "$clone_only" "$pull_only"
    else
        _fleet_sync_sequential "$clone_only" "$pull_only"
    fi
}

# -----------------------------------------------------------------------------
# Function: _fleet_sync_dry_run (internal)
# -----------------------------------------------------------------------------
# Reports what _fleet_sync would do, without touching disk or network.
# Mirrors the decision logic in _fleet_sync_service so the preview matches
# the live run.
# -----------------------------------------------------------------------------
_fleet_sync_dry_run() {
    local clone_only="$1"
    local pull_only="$2"
    local parallel="${3:-false}"

    local total=0 would_clone=0 would_pull=0 would_skip=0 would_fail=0
    local service path url is_submodule

    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        ((total += 1))
        path=$(get_fleet_service_property "$service" "path")
        url=$(get_fleet_service_property "$service" "url")
        is_submodule=$(get_fleet_service_property "$service" "submodule" "false")

        if [[ ! -d "$path" ]]; then
            if [[ "$pull_only" == "true" ]]; then
                echo "  $service: would skip (pull-only, path missing)"
                ((would_skip += 1))
            elif [[ "$is_submodule" == "true" ]]; then
                echo "  $service: would fail (submodule path missing — needs parent 'submodule update --init')"
                ((would_fail += 1))
            elif [[ -z "$url" ]]; then
                echo "  $service: would fail (no URL)"
                ((would_fail += 1))
            elif ! _fleet_validate_clone_path "$path"; then
                echo "  $service: would fail (invalid path: $path)"
                ((would_fail += 1))
            else
                echo "  $service: would clone from $url -> $path"
                ((would_clone += 1))
            fi
        else
            if [[ "$clone_only" == "true" ]]; then
                echo "  $service: would skip (clone-only, path exists)"
                ((would_skip += 1))
            elif [[ ! -d "$path/.git" ]] && [[ "$is_submodule" != "true" ]]; then
                echo "  $service: would skip (not a git repo)"
                ((would_skip += 1))
            else
                echo "  $service: would pull --rebase ($path)"
                ((would_pull += 1))
            fi
        fi
    done

    echo ""
    echo "────────────────────────────────────────────────────────────────────────"
    echo "Plan: $would_clone clone, $would_pull pull, $would_skip skip, $would_fail fail (of $total total)"
    echo ""
    # Name the spelling the user typed. Hardcoding "manifest prep fleet" made
    # `manifest init fleet --connect` print a replay hint for the DEPRECATED
    # verb — a new command teaching the old one. _MANIFEST_CLI_INIT_CONNECT_ALIAS
    # is set only by the deprecated wrapper; default to the current spelling.
    local replay_command="${_MANIFEST_CLI_INIT_CONNECT_ALIAS:-manifest init fleet --connect}"
    [[ "$parallel" == "true" ]] && replay_command="$replay_command --parallel"
    [[ "$clone_only" == "true" ]] && replay_command="$replay_command --clone-only"
    [[ "$pull_only" == "true" ]] && replay_command="$replay_command --pull-only"
    manifest_execution_footer "$replay_command -y"
    echo ""
}

# -----------------------------------------------------------------------------
# Function: _fleet_sync_service (internal)
# -----------------------------------------------------------------------------
# Syncs a single fleet service (clone or pull). Writes result to a status file.
#
# ARGUMENTS:
#   $1 - service name
#   $2 - clone_only flag
#   $3 - pull_only flag
#   $4 - result directory (for parallel mode status tracking)
# -----------------------------------------------------------------------------
_fleet_sync_service() {
    local service="$1"
    local clone_only="$2"
    local pull_only="$3"
    local result_dir="$4"

    local path url branch is_submodule
    path=$(get_fleet_service_property "$service" "path")
    url=$(get_fleet_service_property "$service" "url")
    branch=$(get_fleet_service_property "$service" "branch" "main")
    is_submodule=$(get_fleet_service_property "$service" "submodule" "false")

    if [[ ! -d "$path" ]]; then
        # Need to clone
        if [[ "$pull_only" == "true" ]]; then
            echo "  $service: ⏭ Skipping (pull-only mode)"
            [[ -n "$result_dir" ]] && echo "skip" > "$result_dir/$service"
            return 0
        fi

        # Submodules must be hydrated from the parent repo (.gitmodules), not
        # cloned standalone — otherwise the parent's gitlink stays broken.
        if [[ "$is_submodule" == "true" ]]; then
            echo "  $service: ✗ Submodule path missing — run 'git submodule update --init' from the parent repo"
            [[ -n "$result_dir" ]] && echo "fail" > "$result_dir/$service"
            return 1
        fi

        if [[ -z "$url" ]]; then
            echo "  $service: ✗ Cannot clone: no URL specified"
            [[ -n "$result_dir" ]] && echo "fail" > "$result_dir/$service"
            return 1
        fi

        # Validate path is safely under fleet root (pure check, no side effects)
        if ! _fleet_validate_clone_path "$path"; then
            echo "  $service: ✗ Invalid path (outside fleet root or contains '..'): $path"
            [[ -n "$result_dir" ]] && echo "fail" > "$result_dir/$service"
            return 1
        fi

        # Safe to create parent directory now that path is validated.
        mkdir -p "$MANIFEST_CLI_FLEET_ROOT/$(dirname "$path")"

        # Redacted on the way out: both URL sources strip credentials before
        # storing (§45), so this is defence in depth rather than the barrier —
        # but it is a bare echo, and §2's class is precisely the bare echoes that
        # never reach manifest_redact.
        echo "  $service: → Cloning from $(manifest_redact "$url")..."
        # Clone without --branch and checkout afterward — tolerates remotes
        # whose default branch differs from the configured branch.
        local clone_out
        if ! clone_out=$(git clone "$url" "$path" 2>&1); then
            local last_lines
            last_lines=$(printf '%s' "$clone_out" | tail -3 | tr '\n' ' ')
            echo "  $service: ✗ Clone failed: $last_lines"
            [[ -n "$result_dir" ]] && echo "fail" > "$result_dir/$service"
            return 1
        fi

        if [[ -n "$branch" ]]; then
            local current_branch
            current_branch=$(git -C "$path" symbolic-ref --short -q HEAD 2>/dev/null || echo "")
            if [[ -n "$current_branch" && "$current_branch" != "$branch" ]]; then
                if ! git -C "$path" checkout "$branch" >/dev/null 2>&1; then
                    echo "  $service: ⚠ Cloned, but couldn't checkout '$branch' (default: $current_branch)"
                fi
            fi
        fi

        echo "  $service: ✓ Cloned successfully"
        [[ -n "$result_dir" ]] && echo "clone" > "$result_dir/$service"
        return 0
    else
        # Already exists - pull
        if [[ "$clone_only" == "true" ]]; then
            echo "  $service: ⏭ Skipping (clone-only mode)"
            [[ -n "$result_dir" ]] && echo "skip" > "$result_dir/$service"
            return 0
        fi

        if [[ ! -d "$path/.git" ]] && [[ "$is_submodule" != "true" ]]; then
            echo "  $service: ⚠ Not a git repository"
            [[ -n "$result_dir" ]] && echo "skip" > "$result_dir/$service"
            return 0
        fi

        local pull_output
        if pull_output=$(git -C "$path" pull --rebase 2>&1); then
            echo "  $service: ✓ Updated"
            [[ -n "$result_dir" ]] && echo "pull" > "$result_dir/$service"
            return 0
        else
            echo "  $service: ⚠ Pull failed: $(echo "$pull_output" | tail -1)"
            [[ -n "$result_dir" ]] && echo "fail" > "$result_dir/$service"
            return 1
        fi
    fi
}

# -----------------------------------------------------------------------------
# Function: _fleet_sync_print_summary (internal)
# -----------------------------------------------------------------------------
# Tallies per-service status files written by _fleet_sync_service and prints
# the summary line. Shared between sequential and parallel paths so a single
# helper change updates both.
# -----------------------------------------------------------------------------
_fleet_sync_print_summary() {
    local result_dir="$1"
    local total="$2"

    local cloned=0 pulled=0 failed=0
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        local result_file="$result_dir/$service"
        [[ -f "$result_file" ]] || continue
        local result
        result=$(<"$result_file")
        case "$result" in
            clone) cloned=$((cloned+1)) ;;
            pull)  pulled=$((pulled+1)) ;;
            fail)  failed=$((failed+1)) ;;
        esac
    done

    echo ""
    echo "────────────────────────────────────────────────────────────────────────"
    echo "Summary: $cloned cloned, $pulled pulled, $failed failed (of $total total)"
    echo ""
}

# -----------------------------------------------------------------------------
# Function: _fleet_sync_sequential (internal)
# -----------------------------------------------------------------------------
_fleet_sync_sequential() {
    local clone_only="$1"
    local pull_only="$2"

    local result_dir
    result_dir=$(mktemp -d "$(manifest_make_scratch_path fleet)/sync.XXXXXXXX")

    local total=0
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        total=$((total+1))
        echo "[$total] $service"
        _fleet_sync_service "$service" "$clone_only" "$pull_only" "$result_dir" || true
    done

    _fleet_sync_print_summary "$result_dir" "$total"
    rm -rf "$result_dir"
}

# -----------------------------------------------------------------------------
# Function: _fleet_sync_parallel (internal)
# -----------------------------------------------------------------------------
_fleet_sync_parallel() {
    local clone_only="$1"
    local pull_only="$2"

    echo "Running in parallel mode..."
    echo ""

    local result_dir
    result_dir=$(mktemp -d "$(manifest_make_scratch_path fleet)/sync.XXXXXXXX")

    local pids=()
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        _fleet_sync_service "$service" "$clone_only" "$pull_only" "$result_dir" &
        pids+=($!)
    done

    local pid
    for pid in "${pids[@]}"; do
        wait "$pid" || true
    done

    local total=0
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        total=$((total+1))
    done

    _fleet_sync_print_summary "$result_dir" "$total"
    rm -rf "$result_dir"
}

# =============================================================================
# COMMAND: update fleet
# =============================================================================

# -----------------------------------------------------------------------------
# Function: fleet_update
# -----------------------------------------------------------------------------
# Re-scans the workspace and adds newly discovered repos to manifest.fleet.config.yaml.
#
# Also serves as the single discovery entry point. Use --dry-run to preview
# changes without writing (this is what 'discover fleet' does).
#
# ARGUMENTS:
#   --depth N|auto Scan depth; auto deepens to repos found, capped (default: auto)
#   --dry-run      Preview only — do not modify manifest.fleet.config.yaml
#   --json         Output JSON summary (implies --dry-run)
#   --quiet        Only output new repo lines, for scripting (implies --dry-run)
#
# EXAMPLE:
#   manifest update fleet
#   manifest update fleet --depth 3
#   manifest update fleet --dry-run
# -----------------------------------------------------------------------------
fleet_update() {
    local depth="auto"
    local depth_explicit=false
    local skip_init_check=false
    local dry_run=true
    local json_output=false
    local quiet=false
    local execution_mode="preview"
    local _local_only=false
    local remaining_args=()

    if ! manifest_execution_parse execution_mode _local_only remaining_args "$@"; then
        return 1
    fi
    [[ "$execution_mode" == "apply" ]] && dry_run=false
    set -- "${remaining_args[@]}"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --depth)
                if [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
                    log_error "--depth requires a numeric value"
                    return 1
                fi
                depth="$2"; depth_explicit=true; shift 2 ;;
            --_from-init) skip_init_check=true; shift ;;
            --json) json_output=true; dry_run=true; shift ;;
            --quiet) quiet=true; dry_run=true; shift ;;
            --help|help)
                _render_help \
                    "manifest update fleet [-y|--yes] [--dry-run] [--depth N|auto] [--json] [--quiet]" \
                    "Re-scan fleet membership and add newly discovered repositories." \
                    "Options" "  --dry-run    Explicit preview; do not modify manifest.fleet.config.yaml
  -y, --yes    Apply fleet membership updates
  --depth N|auto  Scan depth; auto deepens to the shallowest level with repos, capped (default: auto)
  --json       Output JSON summary
  --quiet      Only output new repo lines"
                return 0
                ;;
            -*)
                # A switch this parser does not know is refused, not dropped:
                # dropping `-q` here once turned a one-line scripting output
                # into the full banner with exit 0.
                _render_help_error \
                    "Unknown option: $1" \
                    "manifest update fleet [-y|--yes] [--dry-run] [--depth N|auto] [--json] [--quiet]"
                return 1
                ;;
            *) shift ;;
        esac
    done

    local root_dir="${MANIFEST_CLI_FLEET_ROOT:-$(pwd)}"
    # When no explicit --depth was given, rescan at the depth that PRODUCED the
    # existing TSV (its recorded "# Depth:" header) rather than re-resolving
    # `auto`. On a mixed-depth workspace `auto` settles at the shallowest level
    # with a repo; a regenerate re-emits only re-discovered paths, so a
    # shallower rescan would silently drop the curated deeper rows of a TSV
    # written at an explicit deeper --depth (§7.3). Mirrors the init Phase-2
    # refresh (_fleet_init). Falls back to `auto` when no TSV/header is present.
    if [[ "$depth_explicit" != "true" ]]; then
        local _tsv_header_depth
        _tsv_header_depth="$(_fleet_tsv_header_depth "$root_dir/manifest.fleet.tsv")"
        [[ -n "$_tsv_header_depth" ]] && depth="$_tsv_header_depth"
    fi
    # Resolve --depth (N|auto) to a concrete scan depth (§7.3). The JSON
    # fast-summary path below keeps its own intentionally shallow fixed probe.
    depth="$(manifest_fleet_resolve_depth "$depth" "$root_dir")" || return 1

    # --- JSON summary mode (fast, limited depth) ---
    if [[ "$json_output" == "true" ]]; then
        local discovered
        discovered=$(discover_fleet_repos "$root_dir" 3)  # Limited depth for speed

        local total=0
        while IFS=$'\t' read -r name path rest; do
            [[ -z "$name" ]] && continue
            total=$((total+1))
        done <<< "$discovered"

        cat << EOF
{
  "total": $total,
  "root": "$root_dir"
}
EOF
        return 0
    fi

    # --- Quiet mode (new repos only, for scripting) ---
    if [[ "$quiet" == "true" ]]; then
        local discovered
        discovered=$(discover_fleet_repos "$root_dir" "$depth")

        local config_file
        config_file=$(_fleet_resolve_config "$root_dir")

        if [[ -f "$config_file" ]]; then
            local diff_output
            diff_output=$(diff_discovered_repos "$discovered" "$config_file")
            get_new_repos "$diff_output"
        else
            echo "$discovered"
        fi
        return 0
    fi

    # --- Standard / dry-run mode ---

    # When called standalone, require fleet to be initialized.
    # When called from _fleet_init (--_from-init), skip — config was just created.
    if [[ "$skip_init_check" != "true" ]]; then
        if ! _fleet_require_initialized "update"; then
            return 1
        fi
    fi

    # Resolve config file
    local config_file
    config_file=$(_fleet_resolve_config "$root_dir")

    # §9.1: an invalid topics.from_name fails loud BEFORE any mutation —
    # a typo must never silently disable topic projection.
    manifest_fleet_topics_mode "$config_file" >/dev/null || return 1

    local header_label="MANIFEST FLEET UPDATE"
    [[ "$dry_run" == "true" ]] && header_label="MANIFEST FLEET UPDATE (dry-run)"

    echo ""
    echo "╔══════════════════════════════════════════════════════════════════════╗"
    printf "║  %-68s  ║\n" "$header_label"
    echo "╚══════════════════════════════════════════════════════════════════════╝"
    echo ""
    echo "Scanning: $root_dir"
    echo ""

    local discovered
    discovered=$(discover_fleet_repos "$root_dir" "$depth")

    local diff_output
    diff_output=$(diff_discovered_repos "$discovered" "$config_file")

    # Count changes in a single pass
    local new_count=0 removed_count=0 changed_count=0 unchanged_count=0
    while IFS= read -r _line; do
        case "${_line:0:1}" in
            +) new_count=$((new_count + 1)) ;;
            -) removed_count=$((removed_count + 1)) ;;
            '~') changed_count=$((changed_count + 1)) ;;
            =) unchanged_count=$((unchanged_count + 1)) ;;
        esac
    done <<< "$diff_output"

    echo "Fleet scan results:"
    echo "  + New:       $new_count"
    echo "  - Missing:   $removed_count"
    echo "  ~ Changed:   $changed_count"
    echo "  = Unchanged: $unchanged_count"
    echo ""

    # Handle new repos
    if [[ "$new_count" -gt 0 ]]; then
        if [[ "$dry_run" == "true" ]]; then
            echo "New repositories (not in manifest):"
        else
            echo "Adding new repositories:"
        fi
        echo ""
        echo "$diff_output" | grep "^+" | while IFS=$'\t' read -r status name path branch version url is_sub; do
            printf "  + %-25s %s\n" "$name" "$path"
        done
        echo ""

        if [[ "$dry_run" == "true" ]]; then
            echo "To add these services, run:"
            echo "  manifest update fleet --depth $depth -y"
        else
            local new_repos
            new_repos=$(get_new_repos "$diff_output")

            local yaml_content
            yaml_content=$(generate_manifest_additions "$new_repos")

            if ! grep -q "^services:" "$config_file"; then
                # TSV-based fleet: roster is manifest.fleet.tsv (reconciled below),
                # not a config services: map — nothing to append to the config.
                echo "✓ Fleet roster tracked in manifest.fleet.tsv (reconciled below)"
            elif append_services_to_manifest "$config_file" "$yaml_content"; then
                echo "✓ Added $new_count service(s) to $config_file"
            else
                log_error "Failed to update $config_file"
                return 1
            fi

            # Ensure .gitignore in newly discovered repos
            _fleet_ensure_gitignores "$root_dir" "$new_repos"
        fi
    else
        echo "✓ No new repositories found."
    fi

    # Report missing repos (informational — don't auto-remove)
    if [[ "$removed_count" -gt 0 ]]; then
        echo ""
        log_warning "Missing repositories (in manifest but not on disk):"
        echo "$diff_output" | grep "^-" | while IFS=$'\t' read -r status name path rest; do
            printf "  - %-25s %s\n" "$name" "$path"
        done
        echo ""
        echo "  Run 'manifest init fleet --connect -y' to clone missing repos,"
        echo "  or remove them from manifest.fleet.config.yaml manually."
    fi

    # Edit manifest.fleet.tsv in place (merge_update_tsv append mode): preserve
    # every existing row verbatim and APPEND only newly discovered repos. An
    # update never overwrites, reorders, or drops curated rows. With no existing
    # TSV, append falls through to regenerating one from the scan.
    local start_file="$root_dir/manifest.fleet.tsv"
    local had_tsv=false
    [[ -f "$start_file" ]] && had_tsv=true
    local all_dirs
    all_dirs=$(discover_all_directories "$root_dir" "$depth")
    local refresh_inventory
    refresh_inventory=$(filter_start_inventory_git_repos "$all_dirs")

    if [[ -n "$refresh_inventory" ]]; then
        local tsv_stderr tsv_new_count=0
        # In dry-run, compute the append count by writing to a discarded stream
        # so the preview is honest without touching the file.
        if [[ "$dry_run" == "true" ]]; then
            tsv_stderr=$(merge_update_tsv "$refresh_inventory" "$start_file" "$root_dir" "$depth" append 2>&1 >/dev/null)
        else
            if ! tsv_stderr=$(_fleet_merge_tsv_in_place "$refresh_inventory" "$start_file" "$root_dir" "$depth" append 2>&1); then
                [[ -n "$tsv_stderr" ]] && printf '%s\n' "$tsv_stderr" >&2
                log_error "manifest.fleet.tsv was not updated; the existing file is unchanged"
                return 1
            fi
        fi
        [[ "$tsv_stderr" =~ NEW:([0-9]+) ]] && tsv_new_count="${BASH_REMATCH[1]}"

        echo ""
        if [[ "$dry_run" == "true" ]]; then
            if [[ "$had_tsv" == "true" ]]; then
                echo "Would update manifest.fleet.tsv ($tsv_new_count new repo(s) appended; existing rows preserved)"
            else
                echo "Would create manifest.fleet.tsv from current scan ($tsv_new_count repo(s))"
            fi
        elif [[ "$tsv_new_count" -gt 0 ]]; then
            echo "✓ Updated manifest.fleet.tsv ($tsv_new_count new repo(s) appended; existing rows preserved)"
        else
            echo "✓ manifest.fleet.tsv already current (no new repos; existing rows preserved)"
        fi
    fi

    # §9.1: project repo-name slugs onto GitHub topics (opt-in; silent no-op
    # when topics.from_name is unset).
    manifest_fleet_topics_run "$root_dir" "$config_file" "$dry_run" || return 1

    echo ""
}

# =============================================================================
# COMMAND: topics fleet
# =============================================================================

# -----------------------------------------------------------------------------
# Function: fleet_topics
# -----------------------------------------------------------------------------
# Direct entry to the §9.1 topics projection: preview the per-member topic
# delta by default, push it with -y. Runs the same single hook as `manifest
# update fleet` and the quiet post-ship pass — on demand, with full output.
# -----------------------------------------------------------------------------
fleet_topics() {
    local execution_mode="preview"
    local _local_only=false
    local remaining_args=()
    if ! manifest_execution_parse execution_mode _local_only remaining_args "$@"; then
        return 1
    fi
    set -- "${remaining_args[@]}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|help)
                _render_help \
                    "manifest topics fleet [-y|--yes] [--dry-run]" \
                    "Turn the parts of each repo's dotted name into GitHub topics. Only adds topics; never removes one." \
                    "Options" "  --dry-run    Explicit preview; no GitHub writes
  -y, --yes    Push the missing topics"
                return 0
                ;;
            *)
                log_error "Unknown option for 'manifest topics fleet': $1"
                return 1
                ;;
        esac
    done

    if ! _fleet_require_initialized "topics"; then
        return 1
    fi

    local root_dir="${MANIFEST_CLI_FLEET_ROOT:-$(pwd)}"
    local config_file
    config_file=$(_fleet_resolve_config "$root_dir") || return 1

    local mode
    mode=$(manifest_fleet_topics_mode "$config_file") || return 1
    if [[ -z "$mode" ]]; then
        echo "Topics are off. Enable with topics.from_name in manifest.fleet.config.yaml"
        echo "(inner | all | all-but-first), or for this machine only:"
        # --layer goes BEFORE the key: after it, config set reads it as a stray
        # argument and plans a write to the local layer. And -y, or nothing is written.
        echo "  manifest config set --layer global topics.from_name inner -y"
        return 0
    fi

    local dry_run=true
    [[ "$execution_mode" == "apply" ]] && dry_run=false

    manifest_fleet_topics_run "$root_dir" "$config_file" "$dry_run" "false" "manifest topics fleet -y" || return 1

    if [[ "$dry_run" == "true" ]]; then
        return "$(manifest_preview_exit_code)"
    fi
}

# =============================================================================
# COMMAND: fleet ship
# =============================================================================

_fleet_service_count() {
    local count=0
    local service
    for service in $1; do
        count=$((count + 1))
    done
    echo "$count"
}

_fleet_scope_block() {
    local count
    count="$(_fleet_service_count "$MANIFEST_CLI_FLEET_SERVICES")"

    echo ""
    echo "Fleet scope"
    echo "-----------"
    printf "  %-10s %s\n" "Fleet:" "${MANIFEST_CLI_FLEET_NAME:-unnamed-fleet}"
    printf "  %-10s %s\n" "Root:" "${MANIFEST_CLI_FLEET_ROOT:-$(pwd)}"
    printf "  %-10s %s\n" "Config:" "${MANIFEST_CLI_FLEET_CONFIG_FILE:-manifest.fleet.config.yaml}"
    printf "  %-10s %s\n" "Scope:" "fleet"
    printf "  %-10s %s\n" "Mutation:" "fleet repositories listed below"
    printf "  %-10s %s\n" "Services:" "$count"
}

# A member whose release.strategy is "pr" must never be shipped directly by
# `manifest ship fleet`: its release has to land through a reviewed pull request
# (`manifest pr fleet ...`). This is the single self-describing config field
# `release.strategy` (values: none | direct | pr) — not a separate boolean knob.
# Returns 0 when the member is PR-gated, 1 otherwise.
_fleet_service_pr_gated() {
    local service="$1"
    local release_strategy
    release_strategy=$(get_fleet_service_property "$service" "release_strategy" "")
    [[ "$release_strategy" == "pr" ]]
}

_fleet_service_config_skip_reason() {
    local service="$1"
    local excluded release_enabled release_strategy

    excluded=$(get_fleet_service_property "$service" "excluded" "false")
    if [[ "$excluded" == "true" ]]; then
        echo "excluded"
        return 0
    fi

    # Direct fleet shipping must not inspect PR-gated members. They are
    # surfaced in the plan as a routing decision, then fail closed on apply.
    if _fleet_service_pr_gated "$service"; then
        echo "pr-gated"
        return 0
    fi

    release_enabled=$(get_fleet_service_property "$service" "release_enabled" "")
    if [[ -n "$release_enabled" ]] && is_falsy "$release_enabled"; then
        echo "release disabled"
        return 0
    fi

    release_strategy=$(get_fleet_service_property "$service" "release_strategy" "")
    case "$release_strategy" in
        none)
            echo "release strategy none"
            return 0
            ;;
        direct|"")
            return 1
            ;;
        *)
            echo "unsupported release strategy: $release_strategy"
            return 0
            ;;
    esac
}

_fleet_service_dirty_summary() {
    local path="$1"
    if declare -F manifest_git_changes_dirty_summary >/dev/null 2>&1; then
        manifest_git_changes_dirty_summary "$path"
        return 0
    fi

    [[ -n "$path" && -d "$path/.git" ]] || return 0
    local porcelain modified untracked
    porcelain=$(git -C "$path" status --porcelain 2>/dev/null \
        | awk '$2 != "formula/manifest.rb" && NF > 0 { print }' || true)
    [[ -n "$porcelain" ]] || return 0
    modified=$({ printf '%s\n' "$porcelain" | grep -cv '^??'; } 2>/dev/null || true)
    untracked=$({ printf '%s\n' "$porcelain" | grep -c '^??'; } 2>/dev/null || true)
    : "${modified:=0}" "${untracked:=0}"
    printf '%dm+%du' "$modified" "$untracked"
}

_fleet_service_has_release_changes() {
    local path="$1"
    [[ -n "$path" && -d "$path/.git" ]] || return 1

    if [[ -n "$(_fleet_service_dirty_summary "$path")" ]]; then
        return 0
    fi

    local current tag tag_commit head_commit
    current="$(_fleet_plan_current_version "$path")"
    [[ -n "$current" ]] || return 1

    if declare -F manifest_release_tag_name >/dev/null 2>&1; then
        tag="$(manifest_release_tag_name "$current")"
    else
        tag="v${current#v}"
    fi

    if ! git -C "$path" rev-parse -q --verify "refs/tags/$tag^{commit}" >/dev/null 2>&1; then
        return 0
    fi

    tag_commit="$(git -C "$path" rev-parse "refs/tags/$tag^{commit}" 2>/dev/null || true)"
    head_commit="$(git -C "$path" rev-parse HEAD 2>/dev/null || true)"
    if [[ -z "$tag_commit" || -z "$head_commit" ]]; then
        return 0
    fi
    if [[ "$tag_commit" == "$head_commit" ]]; then
        return 1
    fi

    local changed_files
    changed_files="$(git -C "$path" diff --name-only "$tag_commit..$head_commit" 2>/dev/null \
        | awk '$0 != "formula/manifest.rb" && NF > 0 { print }' || true)"
    if [[ -n "$changed_files" ]]; then
        return 0
    fi

    return 1
}

_fleet_service_static_release_reason() {
    local service="$1"
    local path="$2"
    local config_skip

    if config_skip=$(_fleet_service_config_skip_reason "$service"); then
        echo "$config_skip"
        return 1
    fi
    if [[ -z "$path" || ! -d "$path" ]]; then
        echo "missing path"
        return 1
    fi
    if [[ ! -d "$path/.git" ]]; then
        echo "not a git repo"
        return 1
    fi

    local release_enabled
    release_enabled=$(get_fleet_service_property "$service" "release_enabled" "")
    if [[ -n "$release_enabled" ]] && is_truthy "$release_enabled"; then
        echo "release enabled"
        return 0
    fi

    local release_strategy
    release_strategy=$(get_fleet_service_property "$service" "release_strategy" "")
    case "$release_strategy" in
        direct)
            echo "release strategy direct"
            return 0
            ;;
        "")
            ;;
        *)
            # Unsupported values are handled by _fleet_service_config_skip_reason
            # before any repo probes; this branch is kept as a defensive fallback.
            echo "unsupported release strategy: $release_strategy"
            return 1
            ;;
    esac

    case "$service:$path" in
        *homebrew*tap*|*Homebrew*Tap*)
            echo "formula-only"
            return 1
            ;;
    esac

    local root_dir="${MANIFEST_CLI_FLEET_ROOT:-$(pwd)}"
    if [[ "$path" == "." || "$path" == "$root_dir" || "$(cd "$path" 2>/dev/null && pwd)" == "$root_dir" ]]; then
        echo "fleet root infrastructure"
        return 1
    fi

    if [[ -f "$path/VERSION" ]]; then
        echo "has VERSION"
        return 0
    fi

    echo "no VERSION"
    return 1
}

# Does this member hold an unfinished release of its current VERSION? Reads the
# member's own in-flight record through the repo-side probe. The probe takes
# the version from the member's HEAD and the tag from the record itself, so the
# answer does not depend on which configuration this process has loaded (the
# fleet plan runs under the root's, and a member may set its own tag prefix).
# Echoes "<version>|<tag>|<stopped_at>|<log>"; returns 0 when unfinished. A
# pure read.
_fleet_service_unfinished() {
    local path="$1" probe
    [[ -n "$path" && -d "$path/.git" ]] || return 1
    declare -F manifest_ship_repo_unfinished >/dev/null 2>&1 || return 1
    probe="$(MANIFEST_CLI_PROJECT_ROOT="$path" manifest_ship_repo_unfinished || true)"
    [[ "$probe" == unfinished\|* ]] || return 1
    printf '%s' "${probe#unfinished|}"
}

# Can this member's unfinished release be finished from where it stands? The
# same preconditions the member's own finish checks, read with the record's
# version and tag. $2 is _fleet_service_unfinished's output. Returns 0 when it
# can; otherwise 1 with a short reason on stdout.
_fleet_service_finish_block_reason() {
    local path="$1" info="$2"
    local version tag rest probe code detail
    version="${info%%|*}"; rest="${info#*|}"; tag="${rest%%|*}"
    declare -F manifest_ship_repo_finish_eligible >/dev/null 2>&1 || return 0
    probe="$(MANIFEST_CLI_PROJECT_ROOT="$path" manifest_ship_repo_finish_eligible "$version" "$tag" || true)"
    code="${probe%%|*}"; detail="${probe##*|}"
    [[ "$code" == "eligible" ]] && return 0
    echo "unfinished v${version}: ${code}${detail:+ — $detail}"
    return 1
}

_fleet_service_release_reason() {
    local service="$1"
    local path="$2"
    local force_bump="${3:-false}"
    local reason

    if ! reason=$(_fleet_service_static_release_reason "$service" "$path"); then
        echo "$reason"
        return 1
    fi
    # A member stranded after its tag is a clean tree AT its tag, which the
    # "no changes" gate below would skip as done. It is releaseable: its ship
    # finishes that release (it replaces `ship fleet resume`).
    if [[ "$force_bump" != "true" ]] && _fleet_service_unfinished "$path" >/dev/null; then
        echo "$reason"
        return 0
    fi
    # --force-bump bypasses ONLY the dynamic "no changes since tag" gate. The
    # static/policy gates above (excluded, pr-gated, release-disabled, no VERSION,
    # tap, fleet root) are always honored — force-bump never ships those.
    if [[ "$force_bump" != "true" ]] && ! _fleet_service_has_release_changes "$path"; then
        # A member parked on another branch with nothing new is skipped, never
        # branch-checked (the pre-flight only examines releaseable members), so
        # the skip used to read exactly like a member that was simply done.
        # Name the branch when it is not the roster's (§83).
        local roster_branch cur_branch
        roster_branch="$(get_fleet_service_property "$service" "branch" "${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}")"
        cur_branch="$(git -C "$path" branch --show-current 2>/dev/null || true)"
        if [[ -n "$cur_branch" && "$cur_branch" != "$roster_branch" ]]; then
            echo "no changes; on $cur_branch, not $roster_branch"
        else
            echo "no changes"
        fi
        return 1
    fi

    echo "$reason"
    return 0
}

# Probes whether the caller can write under <path>/.git. Sandboxed
# environments (Claude Code, restricted CI runners) frequently allow reads
# but deny mutations under .git/, which surfaces as a partial-ship failure
# mid-iteration. Pre-flighting the probe per member lets fleet apply refuse
# before any state is written.
_fleet_preflight_git_writable() {
    local path="$1"
    [[ -d "$path/.git" ]] || return 1
    local probe="$path/.git/.manifest-preflight-$$"
    if : > "$probe" 2>/dev/null; then
        rm -f "$probe" 2>/dev/null
        return 0
    fi
    return 1
}

# Iterates fleet members and refuses fleet apply if any releaseable member's
# .git is not writable. Skipped members (excluded, missing path, not a git
# repo, release disabled, etc.) are not probed — fleet apply never writes
# into them.
_fleet_preflight_git_writability() {
    local force_bump="${1:-false}"
    local failed=()
    local service path reason
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        path=$(get_fleet_service_property "$service" "path")
        if ! reason=$(_fleet_service_release_reason "$service" "$path" "$force_bump"); then
            continue
        fi
        if ! _fleet_preflight_git_writable "$path"; then
            failed+=("$service ($path)")
        fi
    done

    if [[ ${#failed[@]} -eq 0 ]]; then
        return 0
    fi

    log_error "Pre-flight: .git write denied for ${#failed[@]} fleet member(s):"
    local entry
    for entry in "${failed[@]}"; do
        echo "  - $entry"
    done
    echo ""
    echo "Likely cause: sandboxed environment denying writes under .git/."
    echo "Remediation:  rerun outside the sandbox or under elevated permissions."
    echo "Pre-flight refused before any mutation; no fleet member was modified."
    return 1
}

# Refuses fleet apply if any releaseable member has HEAD on a branch other than
# the one its release would push. Same correctness guard as the single-repo
# path (manifest_assert_release_branch) — releasing off the default branch tags
# the wrong commit and pushes a stale default branch. Reports every offender at
# once so the user can fix the whole fleet before retrying. Skipped members are
# not checked — fleet apply never ships them.
_fleet_preflight_on_default_branch() {
    local force_bump="${1:-false}"
    local failed=0
    local service path reason
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        path=$(get_fleet_service_property "$service" "path")
        if ! reason=$(_fleet_service_release_reason "$service" "$path" "$force_bump"); then
            continue
        fi
        # The branch a member releases from is the ROSTER's word for it, not the
        # coordination root's git.default_branch: member config resolves only
        # inside the per-member subshell, so a member on `master` under a `main`
        # root was refused here before its own configuration was ever read (§83).
        local member_branch
        member_branch="$(get_fleet_service_property "$service" "branch" "${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}")"
        if ! MANIFEST_CLI_GIT_DEFAULT_BRANCH="$member_branch" manifest_assert_release_branch "$path" "  "; then
            failed=1
        fi
    done

    [[ $failed -eq 0 ]] && return 0

    echo ""
    echo "Pre-flight refused before any mutation; no fleet member was shipped."
    return 1
}

# Gate (apply-only, non-local) for releaseable members with no pushable 'origin'.
# A non-local ship of such a member commits + tags locally but silently skips the
# push and GitHub Release, stranding the release on disk — what stranded the
# D-IDENT-17 members. For each offender we first try to REPAIR it from the fleet
# config: `services.<name>.url` is the declared structure-of-record, so when it
# holds a well-formed git URL we wire it up with `git remote add origin <url>` (a
# local config write, no network). That declaration used to live in the roster's
# REMOTE_URL column; §45 removed it, because the roster is committed and pushed
# and a credentialed URL in it is published irrecoverably. Only a member that
# still has no usable remote after that — no local origin AND no declared URL to
# adopt — is an offender, and any
# offender refuses the whole apply before the release mutations run. Mirrors the
# fail-closed shape of _fleet_preflight_on_default_branch. Not called for --local
# ships, which never push and so can never strand.
_fleet_preflight_no_empty_remote() {
    local force_bump="${1:-false}"
    local offenders=()
    local repaired=()
    local service path url reason
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        path=$(get_fleet_service_property "$service" "path")
        if ! reason=$(_fleet_service_release_reason "$service" "$path" "$force_bump"); then
            continue
        fi
        # Already has a usable origin → nothing to do.
        if git -C "$path" remote get-url origin >/dev/null 2>&1; then
            continue
        fi
        url=$(get_fleet_service_property "$service" "url")
        # Adopt the declared URL only when it actually parses as a git remote.
        # This guards against a blank or garbled declaration — a stray branch
        # name like "main" never matches and is refused rather than wired up as
        # a bogus remote.
        if [[ "$url" =~ ^(git@|https://|ssh://|file://) ]] \
            && git -C "$path" remote add origin "$url" 2>/dev/null; then
            repaired+=("$(_fleet_plan_service_display_name "$service" "$path") → $(manifest_redact "$url")")
            continue
        fi
        offenders+=("$(_fleet_plan_service_display_name "$service" "$path") ($path)")
    done

    if [[ ${#repaired[@]} -gt 0 ]]; then
        echo ""
        echo "Wired up 'origin' for ${#repaired[@]} member(s) from the fleet config (local only, no push yet):"
        local r
        for r in "${repaired[@]}"; do
            echo "  - $r"
        done
    fi

    [[ ${#offenders[@]} -eq 0 ]] && return 0

    log_error "Pre-flight: ${#offenders[@]} releaseable fleet member(s) have no 'origin' remote and no usable url declared in the fleet config:"
    local entry
    for entry in "${offenders[@]}"; do
        echo "  - $entry"
    done
    echo ""
    echo "Reason:      a non-local ship would commit + tag locally but cannot push or cut a"
    echo "             GitHub Release — the release would strand on disk."
    echo "Fix:         add a remote ('git remote add origin <url>'), declare the member's url"
    echo "             under services.<name>.url in manifest.fleet.config.yaml, or run with"
    echo "             --local to ship local-only on purpose."
    echo "Pre-flight refused before the release mutations; no fleet member was shipped."
    return 1
}

# Fail-closed gate: `manifest ship fleet` must never directly ship a PR-gated
# member (release.strategy: pr) — its release has to land through a reviewed
# pull request. If any selected member is PR-gated, apply refuses before any
# mutation and emits a structured error plus the exact `manifest pr fleet ... -y`
# replay command. The preview (_fleet_ship_plan) already lists these members so
# the refusal is never a surprise. Skipping them silently would leave the fleet
# half-shipped, which §1.1 exists to prevent.
_fleet_preflight_no_pr_gated() {
    local gated=()
    local service path
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        if _fleet_service_pr_gated "$service"; then
            path=$(get_fleet_service_property "$service" "path")
            gated+=("$(_fleet_plan_service_display_name "$service" "$path") ($path)")
        fi
    done

    [[ ${#gated[@]} -eq 0 ]] && return 0

    log_error "Pre-flight: ${#gated[@]} fleet member(s) are PR-gated (release.strategy: pr) and cannot be shipped directly:"
    local entry
    for entry in "${gated[@]}"; do
        echo "  - $entry"
    done
    echo ""
    echo "Reason:      a PR-gated member's release must land through a reviewed pull request,"
    echo "             not a direct \`manifest ship fleet\` tag-and-push."
    echo "Replay:      manifest pr fleet -y"
    echo "Pre-flight refused before any mutation; no fleet member was shipped."
    return 1
}

# Optional fleet-root policy gate. A coordination workspace may provide this
# executable to enforce cross-repository policy that cannot live in an
# individual member's release gate (for example, verified dependency drift).
# It runs only on apply, before any mutation, and fails closed.
# Run GATE with both streams captured to CAPTURE, printing a heartbeat while it
# runs so a long gate (image pulls, a full suite) is visibly alive rather than
# indistinguishable from a hung ship (§80's silence, §83). Returns the gate's
# own exit status. MANIFEST_CLI_FLEET_GATE_HEARTBEAT_SECONDS sets the cadence
# (default 30; 0 disables) — an env knob for tests, not a config key.
#
# The GATE stays in the foreground, so it keeps the terminal's stdin and gets
# the terminal's SIGINT exactly as it did when it streamed. It is the heartbeat
# TICKER that goes to the background. The first cut had this inverted, and a
# backgrounded gate starts with SIGINT ignored (bash's rule for `&` without job
# control), so Ctrl-C killed the ship and left the gate running as an orphan
# with its capture file (found by the pre-commit steward review). The ticker
# watches this shell's pid and stops on its own within a second of it going
# away, so an interrupt leaves nothing behind in either shape.
_fleet_run_gate_captured() {
    local gate="$1" capture="$2"
    local interval="${MANIFEST_CLI_FLEET_GATE_HEARTBEAT_SECONDS:-30}"
    [[ "$interval" =~ ^[0-9]+$ ]] || interval=30
    local ticker="" rc=0 parent=$BASHPID
    if [[ "$interval" -gt 0 ]]; then
        (
            elapsed=0
            while kill -0 "$parent" 2>/dev/null; do
                sleep 1
                elapsed=$((elapsed + 1))
                if (( elapsed % interval == 0 )); then
                    echo "   workspace policy gate still running (${elapsed}s)…"
                fi
            done
        ) &
        ticker=$!
    fi
    "$gate" >"$capture" 2>&1 || rc=$?
    if [[ -n "$ticker" ]]; then
        kill "$ticker" 2>/dev/null || true
        wait "$ticker" 2>/dev/null || true
    fi
    return "$rc"
}

_fleet_preflight_workspace_policy() {
    local root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    local gate="$root/scripts/manifest-fleet-preflight.sh"
    [[ -f "$gate" ]] || return 0
    if [[ ! -x "$gate" ]]; then
        log_error "Pre-flight: workspace policy gate is not executable: $gate"
        echo "Pre-flight refused before any mutation; no fleet member was shipped."
        return 1
    fi
    echo "Running workspace policy gate..."

    # Captured, not streamed (§83): a gate that pulls images wrote 21k lines
    # of progress into the terminal, and the fleet process had no run log to
    # keep them in. Now the whole output goes to the run log (when one exists)
    # and the terminal gets a heartbeat, one line on success, and the tail on
    # failure. Without a scratch file the gate streams live, as before.
    local capture="" scratch rc=0
    scratch="$(manifest_make_scratch_path fleet-gate 2>/dev/null || true)"
    [[ -n "$scratch" ]] && capture="$(mktemp "$scratch/gate.XXXXXXXX" 2>/dev/null || true)"
    if [[ -z "$capture" ]]; then
        "$gate" || rc=$?
    else
        _fleet_run_gate_captured "$gate" "$capture" || rc=$?
        local lines
        # `grep -c` on an EMPTY file prints 0 AND exits 1, so `|| echo 0` made
        # this the two-line string "0\n0" and the arithmetic below threw. A
        # gate that fails without a word is exactly the case the tail is for.
        lines="$(grep -c '' "$capture" 2>/dev/null || true)"
        [[ "$lines" =~ ^[0-9]+$ ]] || lines=0
        if [[ -n "${MANIFEST_CLI_SHIP_LOG_FILE:-}" ]]; then
            manifest_ship_log_step "workspace_gate" "$rc" "$(cat "$capture" 2>/dev/null || true)"
        fi
        if [[ "$rc" -ne 0 ]]; then
            local shown=40
            [[ "$lines" -lt "$shown" ]] && shown="$lines"
            echo "Workspace policy gate: FAILED (exit $rc). Last $shown of $lines line(s):"
            tail -n 40 "$capture" 2>/dev/null | sed 's/^/   | /'
            if [[ -n "${MANIFEST_CLI_SHIP_LOG_FILE:-}" ]]; then
                echo "   full output: $MANIFEST_CLI_SHIP_LOG_FILE"
            fi
        else
            if [[ -n "${MANIFEST_CLI_SHIP_LOG_FILE:-}" ]]; then
                echo "Workspace policy gate: OK ($lines line(s) captured to the run log)"
            else
                echo "Workspace policy gate: OK ($lines line(s) captured)"
            fi
        fi
        rm -f "$capture" 2>/dev/null || true
    fi
    if [[ "$rc" -ne 0 ]]; then
        log_error "Pre-flight: workspace policy gate failed."
        echo "Pre-flight refused before any mutation; no fleet member was shipped."
        return 1
    fi
    return 0
}

# Preview-side counterpart of _fleet_preflight_workspace_policy. Apply refuses
# on that gate, so a preview that stays silent about it can recommend a -y that
# is guaranteed to refuse (found live 2026-08-21: a 19-releaseable plan whose
# policy gate hard-fails on blocking findings).
#
# The gate is NOT executed by default. It is a workspace-supplied script the CLI
# does not own: in someone else's fleet it may be slow, or have side effects, and
# a preview that runs arbitrary repo code is not a preview. So the default names
# the gate and says apply will run it; set
# MANIFEST_CLI_FLEET_PREVIEW_POLICY_GATE=run to opt in to executing it and
# seeing the real verdict. Anything other than an explicit "run" announces, so an
# unrecognized value fails safe toward not executing.
#
# (This default was `run` when the feature was written and was inverted on
# 2026-08-21, before either behavior shipped. The argument that settled it: the
# earlier reasoning — "apply runs the same script a keystroke later, so preview
# isn't widening the trust boundary" — holds for the fleet you own and not for
# the fleets this CLI gets installed against.)
#
# Executability IS still checked either way. That is a stat, not an execution,
# and a non-executable gate makes apply refuse, so it is worth forecasting free.
#
# Never fails the preview itself: the verdict only changes the closing
# recommendation. Sets _MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT to one of
# absent|ok|failed|announced.
_fleet_preview_workspace_policy() {
    _MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT="absent"
    local root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    local gate="$root/scripts/manifest-fleet-preflight.sh"
    [[ -f "$gate" ]] || return 0

    echo ""
    if [[ ! -x "$gate" ]]; then
        _MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT="failed"
        echo "Workspace policy gate: scripts/manifest-fleet-preflight.sh is not executable — apply would REFUSE."
        return 0
    fi
    if [[ "${MANIFEST_CLI_FLEET_PREVIEW_POLICY_GATE:-announce}" != "run" ]]; then
        _MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT="announced"
        echo "Workspace policy gate: scripts/manifest-fleet-preflight.sh (not run in preview; apply refuses if it fails)"
        return 0
    fi

    echo "Workspace policy gate: running scripts/manifest-fleet-preflight.sh (apply refuses if it fails)..."
    local gate_log rc=0
    if ! gate_log=$(mktemp "${TMPDIR:-/tmp}/manifest-fleet-gate.XXXXXX"); then
        _MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT="failed"
        echo "Workspace policy gate: could not create a scratch log — treating as failed."
        return 0
    fi
    if "$gate" >"$gate_log" 2>&1; then
        _MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT="ok"
        echo "Workspace policy gate: OK"
    else
        rc=$?
        _MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT="failed"
        echo "Workspace policy gate: FAILED (exit $rc) — apply would REFUSE before any mutation. Last lines:"
        tail -n 12 "$gate_log" | sed 's/^/  | /'
    fi
    rm -f "$gate_log"
    return 0
}

# §9.27(a) preview-side counterpart of the per-member CI verdict pre-flight.
# Apply binds each member's release to origin's latest completed `tests` run
# (manifest_ship_ci_verdict_preflight, run inside each member's ship), so an
# honest preview names that gate — but preview makes ZERO gh calls, so this
# ANNOUNCES only and queries nothing (same posture as the workspace policy
# gate announcement above). When release.require_ci_green=false the override
# is announced the same way, so a preview never implies a refusal the apply
# will not perform. Never fails the preview.
_fleet_preview_ci_verdict() {
    echo ""
    if is_falsy "${MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN:-true}"; then
        echo "CI verdict gate: release.require_ci_green=false — apply reports each member's latest completed 'tests' run without refusing (not queried in preview)"
    else
        echo "CI verdict gate: latest completed 'tests' workflow run on each member's origin default branch (not queried in preview; apply will refuse a member if CI is red)"
    fi
    return 0
}

# Returns the user-facing service name for plan output. YAML keys are
# intentionally dot-free for variable-name compatibility (see
# manifest-fleet-config.sh `tr '[:lower:]-.' '[:upper:]__'`), so the
# basename of `path` is the source of truth for the dotted display
# form. Falls back to the slug for workspace-root entries where the
# basename would be uninformative.
_fleet_plan_service_display_name() {
    local service="$1"
    local path="$2"
    local root_dir="${MANIFEST_CLI_FLEET_ROOT:-$(pwd)}"
    local resolved="${path%/}"
    resolved="${resolved%/.}"

    if [[ -z "$resolved" || "$resolved" == "." || "$resolved" == "$root_dir" ]]; then
        echo "$service"
        return
    fi

    local candidate
    candidate=$(basename "$resolved")
    if [[ -z "$candidate" || "$candidate" == "." ]]; then
        echo "$service"
        return
    fi
    echo "$candidate"
}

# Branch cell for the ship plan: the member's ACTUAL current branch — matching
# the apply guard (manifest_assert_release_branch), the --json output, and
# `fleet status`, NOT the configured target branch (which is always the default
# and so could never reveal a checkout on the wrong branch). Releaseable members
# whose HEAD is off the release branch get a trailing "!" so the preview shows
# what apply will refuse. Non-git paths render as "—"; detached HEAD as
# "detached". Long names are truncated to keep the column aligned.
# $3 (optional): the branch this member releases from — the roster's word,
# passed by the plan so the table, the skip reason and the pre-flight judge a
# member by the SAME branch (§83). Falls back to the root's default.
_fleet_plan_branch_cell() {
    local path="$1" releaseable="$2"
    local expected="${3:-${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}}"
    if ! git -C "$path" rev-parse --git-dir >/dev/null 2>&1; then
        echo "—"
        return
    fi
    local cur
    cur="$(git -C "$path" branch --show-current 2>/dev/null)"
    [[ -z "$cur" ]] && cur="detached"
    if [[ "$releaseable" == "true" && "$cur" != "$expected" ]]; then
        echo "${cur:0:10}!"
    else
        echo "${cur:0:12}"
    fi
}

_fleet_plan_current_version() {
    local path="$1"
    [[ -n "$path" && -f "$path/VERSION" ]] || return 0
    tr -d '[:space:]' < "$path/VERSION" 2>/dev/null || true
}

_fleet_plan_version_surface_report() {
    local labels_name="$1"
    local paths_name="$2"
    local -n _surface_labels="$labels_name"
    local -n _surface_paths="$paths_name"

    [[ "${#_surface_paths[@]}" -gt 0 ]] || return 0
    declare -F manifest_version_surface_scan >/dev/null 2>&1 || return 0
    manifest_version_surfaces_enabled || return 0

    local mode
    mode="$(manifest_version_surface_notification_mode)"
    [[ "$mode" != "off" ]] || return 0

    local total_noncanonical=0 repos_with_surfaces=0
    local rows=()
    local i path label id role kind relationship rel_file version_value
    for i in "${!_surface_paths[@]}"; do
        path="${_surface_paths[$i]}"
        label="${_surface_labels[$i]}"
        [[ -d "$path" ]] || continue
        local repo_noncanonical=0 repo_rows=()
        while IFS=$'\t' read -r id role kind relationship rel_file version_value; do
            [[ -n "$rel_file" ]] || continue
            [[ "$relationship" != "canonical" ]] || continue
            repo_noncanonical=$((repo_noncanonical + 1))
            repo_rows+=("$(printf "    %-30s %-32s %-18s %-8s %s" "$label" "$rel_file" "$role" "$kind" "${version_value:-unknown}")")
        done < <(manifest_version_surface_scan "$path" 2>/dev/null || true)
        if [[ "$repo_noncanonical" -gt 0 ]]; then
            repos_with_surfaces=$((repos_with_surfaces + 1))
            total_noncanonical=$((total_noncanonical + repo_noncanonical))
            if [[ "$mode" == "list" ]]; then
                rows+=("${repo_rows[@]}")
            fi
        fi
    done

    [[ "$total_noncanonical" -gt 0 ]] || return 0
    echo ""
    echo "Version surfaces: ${total_noncanonical} noncanonical detected across ${repos_with_surfaces} releaseable repo(s)"
    echo "  Read-only in this preview; only explicit version.sync targets are rewritten during ship."
    if [[ "$mode" == "list" && "${#rows[@]}" -gt 0 ]]; then
        local row
        printf "    %-30s %-32s %-18s %-8s %s\n" "Service" "Path" "Role" "Kind" "Version"
        for row in "${rows[@]}"; do
            printf "%s\n" "$row"
        done
    fi
}

_fleet_ship_plan() {
    local increment_type="$1"
    local local_only="$2"
    local force_bump="${3:-false}"
    local releaseable_count=0
    local skipped_count=0

    echo ""
    echo "Fleet ship plan ($increment_type)"
    echo ""
    echo "Included repositories"
    printf '%-30s %-12s %-15s %-7s %-9s %-13s %s\n' "Service" "Branch" "Version" "Dirty" "Effect" "Decision" "Path / reason"
    printf '%-30s %-12s %-15s %-7s %-9s %-13s %s\n' "-------" "------" "-------" "-----" "------" "--------" "-------------"

    local service path reason effect decision branch display_name dirty version current next config_skip
    local unfinished="" unfinished_count=0 unfinished_block="" unfinished_blocked_count=0
    local offbranch_count=0
    local pr_gated_count=0
    local emptyremote_count=0
    # Salient inputs for the fleet plan fingerprint: the increment type, the
    # local/remote mode, and each releaseable member's name + version transition.
    # Same shape -> same digest, so a preview and its apply can be compared.
    local fp_parts=("ship-fleet" "$increment_type" "$local_only")
    local surface_labels=()
    local surface_paths=()
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        path=$(get_fleet_service_property "$service" "path")
        display_name=$(_fleet_plan_service_display_name "$service" "$path")
        if config_skip=$(_fleet_service_config_skip_reason "$service"); then
            branch="—"
            version="—"
            dirty=""
            if [[ "$config_skip" == "pr-gated" ]]; then
                # PR-gated members are listed separately from plain skips: apply will
                # refuse them (fail-closed) and route their release through review.
                pr_gated_count=$((pr_gated_count + 1))
                printf '%-30s %-12s %-15s %-7s %-9s %-13s %s\n' "$display_name" "$branch" "$version" "$dirty" "pr-gate" "needs PR" "$path (release.strategy: pr)"
            else
                skipped_count=$((skipped_count + 1))
                printf '%-30s %-12s %-15s %-7s %-9s %-13s %s\n' "$display_name" "$branch" "$version" "$dirty" "read" "skip" "$path ($config_skip)"
            fi
            continue
        fi

        dirty=$(_fleet_service_dirty_summary "$path")
        current="$(_fleet_plan_current_version "$path")"
        if reason=$(_fleet_service_release_reason "$service" "$path" "$force_bump"); then
            releaseable_count=$((releaseable_count + 1))
            effect="release"
            unfinished=""
            if [[ "$force_bump" == "true" ]]; then
                decision="would force"
            elif unfinished="$(_fleet_service_unfinished "$path")"; then
                # An unfinished release takes this member's run: it is finished,
                # not bumped. --local cannot finish (finishing is a push), and
                # the apply refuses before touching any member.
                unfinished_count=$((unfinished_count + 1))
                effect="finish"
                unfinished_block=""
                if [[ "$local_only" == "true" ]]; then
                    decision="BLOCKED"
                    unfinished_block="--local cannot finish it"
                elif ! unfinished_block="$(_fleet_service_finish_block_reason "$path" "$unfinished")"; then
                    # Same preconditions the member's own finish checks, read
                    # here so the plan and the apply cannot disagree.
                    decision="BLOCKED"
                    unfinished_blocked_count=$((unfinished_blocked_count + 1))
                else
                    unfinished_block=""
                    decision="would finish"
                fi
            elif [[ "$local_only" == "true" ]]; then
                decision="would local"
            else
                decision="would ship"
            fi
            # Actual current branch; a trailing "!" marks members apply will refuse.
            branch=$(_fleet_plan_branch_cell "$path" true "$(get_fleet_service_property "$service" "branch" "${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}")")
            [[ "$branch" == *"!" ]] && offbranch_count=$((offbranch_count + 1))
            # A release-enabled member with no origin remote can only ship
            # local-only: the per-member ship will commit + tag but silently
            # skip the push and GitHub Release, stranding the release on disk.
            # Count it here so apply/preview can warn loudly (not silently).
            if [[ "$local_only" != "true" ]] \
                && ! git -C "$path" remote get-url origin >/dev/null 2>&1; then
                emptyremote_count=$((emptyremote_count + 1))
            fi
            # Per-member next version, computed against the member's own VERSION.
            next="$( (cd "$path" 2>/dev/null && get_next_version "$increment_type" 2>/dev/null) || echo "")"
            if [[ -n "$unfinished" ]]; then
                # No transition: the member stays at this version.
                version="${current} (finish)"
            elif [[ -n "$current" && -n "$next" ]]; then
                version="${current}->${next}"
            elif [[ -n "$current" ]]; then
                version="${current}->?"
            else
                version="—"
            fi
            if [[ -n "$unfinished" && -n "$unfinished_block" ]]; then
                printf '%-30s %-12s %-15s %-7s %-9s %-13s %s\n' "$display_name" "$branch" "$version" "$dirty" "$effect" "$decision" "$path ($unfinished_block)"
            else
                printf '%-30s %-12s %-15s %-7s %-9s %-13s %s\n' "$display_name" "$branch" "$version" "$dirty" "$effect" "$decision" "$path"
            fi
            fp_parts+=("${display_name}:${version}")
            surface_labels+=("$display_name")
            surface_paths+=("$path")
        else
            skipped_count=$((skipped_count + 1))
            # Skipped members never ship, so no off-branch marker is applied.
            branch=$(_fleet_plan_branch_cell "$path" false "$(get_fleet_service_property "$service" "branch" "${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}")")
            version="${current:-—}"
            printf '%-30s %-12s %-15s %-7s %-9s %-13s %s\n' "$display_name" "$branch" "$version" "$dirty" "read" "skip" "$path ($reason)"
        fi
    done

    echo ""
    echo "Plan summary: $releaseable_count releaseable, $pr_gated_count pr-gated, $skipped_count skipped"
    if [[ "$force_bump" == "true" ]]; then
        echo "force-bump: members with no changes since their tag are included (forward-only — new commit + tag, no history rewrite). Policy-gated members (pr-gated, release-disabled) are still skipped."
    fi
    _fleet_plan_version_surface_report surface_labels surface_paths
    # Fleet plan fingerprint, rendered through the shared plan-table renderer so
    # it reads identically to the single-repo preview. Exported for the caller to
    # persist (preview) and re-compare (apply) — CLI tracker §2.2.
    MANIFEST_CLI_FLEET_PLAN_FINGERPRINT="$(manifest_plan_fingerprint "${fp_parts[@]}")"
    # Exported so the caller's preview-mode _fleet_root_release reflects the real
    # plan (honest dry-run) instead of assuming a release will happen.
    MANIFEST_CLI_FLEET_PLAN_RELEASEABLE_COUNT="$releaseable_count"
    manifest_plan_render_fingerprint_line "$MANIFEST_CLI_FLEET_PLAN_FINGERPRINT"
    if [[ $unfinished_count -gt 0 && "$local_only" == "true" ]]; then
        echo ""
        echo "⚠️  ${unfinished_count} member(s) marked 'BLOCKED' hold an unfinished release, and --local cannot finish one (finishing pushes)."
        echo "    Apply refuses before touching any member. Finish them first:"
        echo "        manifest ship fleet $increment_type -y"
        echo "    or add --force-bump to leave them as they are."
    elif [[ $unfinished_count -gt 0 ]]; then
        echo ""
        echo "ℹ️  ${unfinished_count} member(s) shown 'would finish' were tagged by a ship that did not complete."
        echo "    Apply finishes each (push, post-push gate, GitHub Release, tap formula where configured)"
        echo "    WITHOUT bumping it; run the fleet ship again afterwards to release anything new in those members."
        echo "    --force-bump leaves them unfinished and bumps them — and, as always, it also releases every"
        echo "    other eligible member whether or not it has changes. To leave ONE member unfinished and ship"
        echo "    the rest normally, run 'manifest ship repo $increment_type --force-bump -y' inside that member first."
        if [[ $unfinished_blocked_count -gt 0 ]]; then
            echo ""
            echo "⚠️  ${unfinished_blocked_count} of them are marked 'BLOCKED': the release cannot be finished from that member's"
            echo "    current state (the reason is beside its path). Apply refuses before touching any member."
        fi
    fi
    if [[ $pr_gated_count -gt 0 ]]; then
        echo ""
        echo "⚠️  ${pr_gated_count} member(s) shown 'needs PR' are PR-gated (release.strategy: pr)."
        echo "    Apply refuses these (fail-closed): a PR-gated release must land through a"
        echo "    reviewed pull request, not a direct ship. Release them with:"
        echo "        manifest pr fleet -y"
    fi
    if [[ $offbranch_count -gt 0 ]]; then
        local _rel_branch="${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}"
        echo ""
        echo "⚠️  ${offbranch_count} releaseable member(s) marked '!' have HEAD off their release branch (the roster's branch for that member, else '${_rel_branch}')."
        echo "    Apply refuses these (manifest_assert_release_branch): the version commit and tag"
        echo "    would land off that branch. Move the work onto it before re-running with -y."
    fi
    if [[ $emptyremote_count -gt 0 ]]; then
        echo ""
        echo "⚠️  ${emptyremote_count} releaseable member(s) have no 'origin' remote configured."
        echo "    A non-local ship of these will commit + tag locally but cannot push or cut a"
        echo "    GitHub Release — the release strands on disk silently. Add a remote (git remote"
        echo "    add origin <url>) before shipping, or run with --local to ship local-only on purpose."
    fi
    return 0
}

# Ship-failure classification is shared with the orchestrator's failure report
# — see core/manifest-ship-classify.sh (RED-001: this module's own copy of the
# post-push step set omitted completion_clean, so a member whose push succeeded
# but failed at completion_clean was offered rollback advice for a release that
# was already public). manifest-core.sh loads the orchestrator (which sources
# it) before this module, but this module is also sourced on its own — by tests
# and by subshells that pull in only part of the tree — so guarantee it here.
if ! declare -f manifest_ship_recovery_mode >/dev/null 2>&1; then
    _manifest_fleet_classify_modules_dir="${MANIFEST_CLI_CORE_MODULES_DIR:-}"
    if [ -z "$_manifest_fleet_classify_modules_dir" ]; then
        _manifest_fleet_classify_modules_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    fi
    # shellcheck disable=SC1091
    source "$_manifest_fleet_classify_modules_dir/core/manifest-ship-classify.sh"
    unset _manifest_fleet_classify_modules_dir
fi

# Reads a key=value status file written by the orchestrator and prints a
# structured fleet-level recovery report. Classifies the failed member into
# one of:
#   pushed-then-stranded - release is on origin; formula/release-notes stranded; DO NOT rollback
#   partial-push         - push reached some remotes but not all; DO NOT rollback
#   local-only           - failure before push; no public state on origin
#   unknown              - status file missing or unparsable (rare; child crashed before emit)
# Reads `completed`, `not_started`, `skipped` arrays from caller scope.
_fleet_emit_recovery_report() {
    local failed_service="$1"
    local failed_path="$2"
    local status_file="$3"
    local increment_type="$4"
    local local_only="$5"

    local result="unknown" failure_step="unknown" push_status="unknown"
    local homebrew_status="unknown" version="" tag="" commits_created="unknown"
    if [[ -f "$status_file" ]]; then
        local k v
        while IFS='=' read -r k v; do
            case "$k" in
                result)          result="$v" ;;
                failure_step)    failure_step="$v" ;;
                push_status)     push_status="$v" ;;
                homebrew_status) homebrew_status="$v" ;;
                version)         version="$v" ;;
                tag)             tag="$v" ;;
                commits_created) commits_created="$v" ;;
            esac
        done < "$status_file"
    fi

    # The shared classifier decides whether rollback may be advised, so this
    # report and the orchestrator's failure report can never diverge (RED-001).
    local recovery_mode
    recovery_mode="$(manifest_ship_recovery_mode "$push_status" "$failure_step" "$commits_created")"

    local category recovery_line resume_cmd retry_cmd
    # The member's own ship plans the finish; -y applies it without bumping.
    local finish_cmd="cd $failed_path && manifest ship repo $increment_type -y   (finishes v${version:-?}; bumps nothing)"
    if [[ "$recovery_mode" == "post-push" ]]; then
        category="pushed-then-stranded"
        recovery_line="Release v${version:-?} is live (tag ${tag:-?} on origin). Formula/release stranded. DO NOT rollback."
        resume_cmd="$finish_cmd"
        retry_cmd=""
    elif [[ "$recovery_mode" == "partial-push" ]]; then
        category="partial-push"
        recovery_line="Push reached some remotes but not all for v${version:-?} (tag ${tag:-?}); the release is public where it landed. DO NOT rollback — see the member's report above for per-remote retries."
        resume_cmd="$finish_cmd"
        retry_cmd=""
    elif manifest_ship_step_is_finish "$failure_step"; then
        # The member was FINISHING a release: its release commit and tag already
        # existed and an earlier attempt may have published them, so "no remote
        # state" and any local rollback would both be wrong here.
        category="unfinished"
        recovery_line="Finishing v${version:-?} stopped at ${failure_step}. The release commit and tag ${tag:-?} already existed, and an earlier attempt may have published them. DO NOT rollback."
        resume_cmd="$finish_cmd"
        retry_cmd=""
    elif [[ "$push_status" == "failed" || "$result" == "failed" ]]; then
        category="local-only"
        # §9.10: only a VERIFIED positive commit count may claim a local
        # rollback is safe. Zero commits means a hard reset would erase
        # uncommitted work; an unverifiable count advises nothing destructive.
        case "$(manifest_ship_commits_created_class "$commits_created")" in
            positive)
                recovery_line="Failure before public push; no remote state for this member. Safe to retry or rollback locally."
                ;;
            zero)
                recovery_line="Failure before public push; no remote state for this member. Nothing was committed — do NOT hard-reset (it would erase uncommitted work). Safe to retry."
                ;;
            *)
                recovery_line="Failure before public push; no remote state for this member. Safe to retry. (Commits-created count unverified; not advising a local rollback.)"
                ;;
        esac
        # A member that failed before its push has a release to FINISH only if
        # its tag was made; the same command plans whichever applies, so one
        # line serves both.
        resume_cmd=""
        retry_cmd="cd $failed_path && manifest ship repo $increment_type -y"
    else
        category="unknown"
        recovery_line="Per-member status file missing; see the failure report above for recovery commands."
        resume_cmd=""
        retry_cmd=""
    fi

    echo ""
    echo "Fleet ship: partial completion"
    echo "==============================="
    echo "  Fleet:     ${MANIFEST_CLI_FLEET_NAME:-unknown}"
    echo "  Increment: $increment_type"
    [[ "$local_only" == "true" ]] && echo "  Mode:      --local"
    echo ""

    echo "  Completed (${#completed[@]}):"
    if [[ ${#completed[@]} -eq 0 ]]; then
        echo "    (none)"
    else
        local entry svc sfile sver rest
        for entry in "${completed[@]}"; do
            svc="${entry%%|*}"
            rest="${entry#*|}"
            sfile="${rest#*|}"
            sver=""
            if [[ -f "$sfile" ]]; then
                sver=$(grep '^version=' "$sfile" 2>/dev/null | cut -d= -f2-)
            fi
            echo "    ✅ $svc → v${sver:-?}"
        done
    fi
    echo ""

    echo "  Failed (1):"
    echo "    ❌ $failed_service ($failed_path)"
    echo "       step:     $failure_step"
    echo "       category: $category"
    echo "       $recovery_line"
    if [[ -n "$resume_cmd" ]]; then
        echo "       Finish:   $resume_cmd"
    fi
    if [[ -n "$retry_cmd" ]]; then
        echo "       Retry:    $retry_cmd"
    fi
    echo ""

    echo "  Not started (${#not_started[@]}):"
    if [[ ${#not_started[@]} -eq 0 ]]; then
        echo "    (none)"
    else
        local entry ns_svc ns_path
        for entry in "${not_started[@]}"; do
            ns_svc="${entry%%|*}"
            ns_path="${entry#*|}"
            echo "    ⏸  $ns_svc ($ns_path)"
        done
    fi
    echo ""

    echo "  Skipped (${#skipped[@]}):"
    if [[ ${#skipped[@]} -eq 0 ]]; then
        echo "    (none)"
    else
        local entry sk_svc sk_path sk_reason rest
        for entry in "${skipped[@]}"; do
            sk_svc="${entry%%|*}"
            rest="${entry#*|}"
            sk_path="${rest%%|*}"
            sk_reason="${rest#*|}"
            echo "    ⏭  $sk_svc ($sk_reason)"
        done
    fi
    echo ""
}

# -----------------------------------------------------------------------------
# Function: fleet_ship
# -----------------------------------------------------------------------------
# Highest-level coordinated fleet workflow:
#   preview by default -> direct ship of releaseable services with -y.
# -----------------------------------------------------------------------------
# Single-flight fleet lock
# -----------------------------------------------------------------------------
# Serialize concurrent `manifest ship fleet ... -y` runs in the same workspace
# so two invocations cannot race on shared per-member state (VERSION bumps, tag
# creation, Homebrew tap formula publishes). Portable mkdir-based mutex — `flock` is
# absent on stock macOS. A lock left by a dead holder is reclaimed; a lock held
# by a live process — including one on another host when $HOME is on shared
# storage — is never broken.

# Lock dir for the current workspace, keyed by the canonicalized fleet root so
# that `.`, an absolute path, and a symlinked path all resolve to one lock.
_fleet_lock_dir_path() {
    local ws_root hash
    ws_root="$(cd "${MANIFEST_CLI_FLEET_ROOT:-$PWD}" 2>/dev/null && pwd -P)" \
        || ws_root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    hash="$(printf '%s' "$ws_root" | _manifest_hash_short)"
    printf '%s/fleet-%s.lock.d' "$(manifest_install_paths_locks_dir)" "${hash:0:16}"
}

# The lock mechanism lives in system/manifest-lock.sh and is shared with the
# config lock. These thin wrappers keep the fleet-specific names and messages;
# holder identity, PID-reuse detection, cross-host safety and stale reclaim are
# the shared implementation. Keeping one copy is the point — see TRACKER §6
# on duplicated derivations that agree only until they don't.
#
# manifest-core.sh sources manifest-lock.sh before this module, but this module
# is also sourced on its own — by tests and by subshells that pull in only part
# of the tree. An undefined lock primitive there would surface as a failure
# *while taking the ship lock*, so guarantee it rather than assume load order.
if ! declare -f _manifest_lock_acquire_dir >/dev/null 2>&1; then
    _manifest_fleet_lock_modules_dir="${MANIFEST_CLI_CORE_MODULES_DIR:-}"
    if [ -z "$_manifest_fleet_lock_modules_dir" ]; then
        _manifest_fleet_lock_modules_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    fi
    # shellcheck disable=SC1091
    source "$_manifest_fleet_lock_modules_dir/system/manifest-lock.sh"
    unset _manifest_fleet_lock_modules_dir
fi

_fleet_proc_start_token() {
    _manifest_lock_proc_start_token "$@"
}

_fleet_dir_mtime_epoch() {
    _manifest_lock_dir_mtime_epoch "$@"
}

_fleet_lock_holder_alive() {
    _manifest_lock_holder_alive "$1" "${MANIFEST_CLI_FLEET_LOCK_GRACE_SECONDS:-15}"
}

_fleet_lock_write_holder() {
    _manifest_lock_write_holder "$@"
}

# $2, when given, names the fleet member whose repository lock this is: that
# lock is held by any release of the repository, not only by a fleet ship.
_fleet_lock_acquire() {
    local lock_dir="$1" member="${2:-}"
    if _manifest_lock_acquire_dir \
            "$lock_dir" \
            "${MANIFEST_CLI_FLEET_LOCK_ATTEMPTS:-50}" \
            "${MANIFEST_CLI_FLEET_LOCK_GRACE_SECONDS:-15}" \
            "fleet lock"; then
        return 0
    fi
    if [[ -n "$member" ]]; then
        log_error "Cannot lock fleet member $member: another release of that repository is running."
    else
        log_error "Another fleet ship is already running for this workspace."
    fi
    if [ -r "$lock_dir/holder" ]; then
        log_error "  Lock holder: $(tr '\n' ' ' < "$lock_dir/holder" 2>/dev/null)"
    fi
    log_error "  Lock: $lock_dir"
    log_error "  If no other run is active, remove that directory and retry."
    return 1
}

_fleet_lock_release() {
    _manifest_lock_release_dir "$@"
}

_fleet_ship_lock_members() {
    local -n held_locks="$1" member_keys="$2"
    local -A owners=()
    local service path lock
    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        path="$(get_fleet_service_property "$service" path)"
        _fleet_service_static_release_reason "$service" "$path" >/dev/null || continue
        lock="$(MANIFEST_CLI_PROJECT_ROOT="$path" _manifest_repo_lock_dir_path)" || return 1
        if [[ -n "${owners[$lock]:-}" && "${owners[$lock]}" != "$service" ]]; then
            log_error "Fleet members ${owners[$lock]} and $service share one Git repository. Select one release checkout."
            return 1
        fi
        owners["$lock"]="$service"
        member_keys["$service"]="$(MANIFEST_CLI_PROJECT_ROOT="$path" _manifest_repo_lock_git_root)" || return 1
    done
    while IFS= read -r lock; do
        [[ -n "$lock" ]] || continue
        if ! _fleet_lock_acquire "$lock" "${owners[$lock]}"; then
            log_error "No member release was started."
            return 1
        fi
        held_locks+=("$lock")
    done < <(printf '%s\n' "${!owners[@]}" | LC_ALL=C sort)
}

_fleet_ship_release_locks() {
    local fleet_lock="$1" scratch="$2" lock
    shift 2
    for lock in "$@"; do _fleet_lock_release "$lock" || true; done
    _fleet_lock_release "$fleet_lock" || true
    if [[ -n "$scratch" ]]; then rm -rf "$scratch" 2>/dev/null || true; fi
}

# PR orchestration belongs under `manifest pr fleet ...`, never here.
# -----------------------------------------------------------------------------
# -----------------------------------------------------------------------------
# Function: _fleet_next_version (internal)
# -----------------------------------------------------------------------------
# Compute the next FLEET-level version for a versioning scheme.
#   $1 scheme         none | date | semver | increment
#   $2 current        current FLEET_VERSION value (may be empty)
#   $3 increment_type patch | minor | major | revision (used by semver)
# Echoes the next version; echoes nothing for scheme=none.
# -----------------------------------------------------------------------------
_fleet_next_version() {
    local scheme="$1" current="$2" increment_type="${3:-patch}"
    case "$scheme" in
        none|"")
            return 0
            ;;
        date)
            # Full authoritative UTC timestamp: date + time to the second,
            # sourced from Manifest's trusted NTP/HTTPS time service (not the
            # local clock) so the fleet version is tamper-evident and ordered by
            # real wall-clock. The seconds component makes every ship unique, so
            # no same-day counter is needed. `current` is intentionally ignored —
            # each bump is a fresh stamp; the YYYY.MM.DD.HHMMSS shape is lexically
            # sortable (newer > older, including across the legacy date-only value)
            # and tag-safe (digits and dots only). Falls back to the local clock
            # only if the time service is unavailable.
            local fmt='+%Y.%m.%d.%H%M%S'
            if declare -F get_time_timestamp >/dev/null 2>&1; then
                get_time_timestamp >/dev/null 2>&1
                format_timestamp "${MANIFEST_CLI_TIME_TIMESTAMP:-$(date -u +%s)}" "$fmt" \
                    2>/dev/null || date -u "$fmt"
            else
                date -u "$fmt"
            fi
            ;;
        increment)
            if [[ "$current" =~ ^[0-9]+$ ]]; then
                echo "$((current + 1))"
            else
                echo "1"
            fi
            ;;
        semver|*)
            # Delegates to the one implementation (modules/core/manifest-shared-functions.sh).
            # This branch used to carry its own copy, with the same tail-lumping
            # read that made a 5-segment FLEET_VERSION bump DOWNWARD, and the
            # same carried-revision divergence from what the repo writer does.
            local _fnv_type="$increment_type"
            manifest_version_level "$_fnv_type" >/dev/null 2>&1 || _fnv_type="patch"
            manifest_version_next "${current:-0.0.0}" "$_fnv_type" || return 1
            ;;
    esac
}

# -----------------------------------------------------------------------------
# Function: _fleet_root_has_unpushed_commits (internal)
# -----------------------------------------------------------------------------
# True when the coordination root's current branch is ahead of its configured
# upstream — i.e. it carries committed-but-unpushed work. Read-only (safe in
# preview). False (non-zero) when no upstream is configured, so the caller falls
# back to the member-shipped trigger and never bumps speculatively.
# -----------------------------------------------------------------------------
_fleet_root_has_unpushed_commits() {
    local root="$1" upstream ahead
    upstream="$(git -C "$root" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null)" || return 1
    [[ -n "$upstream" ]] || return 1
    ahead="$(git -C "$root" rev-list --count "${upstream}..HEAD" 2>/dev/null || echo 0)"
    [[ "${ahead:-0}" -gt 0 ]]
}

# -----------------------------------------------------------------------------
# Fleet-root write primitives (internal)
# -----------------------------------------------------------------------------
# Shared by _fleet_root_release (the tail step of `ship fleet`) and
# fleet_ship_manager (`ship fleet manager`, the root-only scope). Two writers to
# the same repo must be the SAME writer, or the security property below holds
# for one of them and is re-implemented — a little differently — for the other.
# -----------------------------------------------------------------------------

# Make ROOT a coordination git repo with the allowlist .gitignore in place.
# Idempotent.
_fleet_root_ensure_repo() {
    local root="$1"
    if ! _fleet_dir_is_own_git_repo "$root"; then
        git init -b main "$root" >/dev/null 2>&1 || git init "$root" >/dev/null 2>&1 || {
            log_error "Fleet root: could not git init $root"; return 1; }
    fi
    create_fleet_gitignore "$root" >/dev/null || {
        log_error "Fleet root: could not write allowlist .gitignore"; return 1; }
    return 0
}

# Write the fleet version file atomically (sibling temp + rename).
#   $1 root   $2 version_name   $3 value
_fleet_root_write_version_file() {
    local root="$1" version_name="$2" value="$3"
    local version_file="$root/$version_name"
    local tmp="${version_file}.tmp.$$"
    if ! printf '%s\n' "$value" > "$tmp" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null
        log_error "Fleet root: could not write $version_name"; return 1
    fi
    _fleet_land_staged_file "$tmp" "$version_file" || {
        log_error "Fleet root: rename of $version_name failed"; return 1; }
    return 0
}

# True when a .gitignore decision is one that WRITES the allowlist. After such
# a write every carried path is re-included, so a plan made beforehand has to
# read a carried file as addable even while the file on disk still ignores it.
_fleet_gitignore_decision_writes() {
    case "$1" in
        create|empty-overwrite|stale|preserved-block) return 0 ;;
    esac
    return 1
}

# Among the carried paths "$@", those a .gitignore BELOW the root would still
# hide once this run has written the root's own, one per line.
#
# Why this cannot be asked of the root as it stands: while the root .gitignore
# still hides the docs folder, git never reads a .gitignore inside it, so
# `check-ignore` blames the root rule for every file beneath — including one
# that docs/.gitignore will go on hiding after the rewrite. The first fix read
# that answer and forced the add; the preview, the subject and the outcome
# line then named a file the stager could not add.
#
# So the question is put to git with the ignore files AS THEY WILL BE: a
# throwaway repository holding the canonical root .gitignore and a copy of each
# .gitignore found under the documentation and site folders. Only those can
# out-rank the root's re-includes; .git/info/exclude and the user's global
# excludes rank below it. Built only when such a file exists, which is rare.
# The same probe answers for a root .gitignore the operator has edited
# (`preserved-block`): there the root file itself may hide a document, so the
# probe runs whether or not a deeper file exists.
#   $1 root   $2 the .gitignore decision   $3.. carried paths
_fleet_root_hidden_by_nested_ignore() {
    local root="$1" decision="$2"; shift 2
    [[ $# -gt 0 ]] || return 0
    declare -F _fleet_carry_docs_enabled >/dev/null 2>&1 || return 0
    _fleet_carry_docs_enabled "$root" || return 0

    local folder site dir nested rel
    local -a nested_ignores=()
    folder="$(_fleet_docs_root_folder "$root")"
    site=""
    _fleet_docs_root_site_explicit "$root" && site="$(_fleet_docs_root_site_folder "$root")"
    for dir in "$folder" "$site"; do
        [[ -n "$dir" && -d "$root/$dir" ]] || continue
        [[ -z "$(_fleet_docs_folder_reject_reason "$root" "$dir")" ]] || continue
        while IFS= read -r -d '' nested; do
            nested_ignores+=("${nested#"$root"/}")
        done < <(find "$root/$dir" -name .git -prune -o -name .gitignore -type f -print0 2>/dev/null)
    done
    [[ ${#nested_ignores[@]} -gt 0 || "$decision" == "preserved-block" ]] || return 0

    local probe
    probe="$(mktemp -d "${TMPDIR:-/tmp}/manifest-fleet-ignore.XXXXXX")" || return 0
    if git init -q "$probe" >/dev/null 2>&1 \
       && _fleet_gitignore_future_text "$root" "$decision" > "$probe/.gitignore" 2>/dev/null; then
        for rel in "${nested_ignores[@]}"; do
            mkdir -p "$probe/$(dirname "$rel")" 2>/dev/null
            cp "$root/$rel" "$probe/$rel" 2>/dev/null || true
        done
        for rel in "$@"; do
            git -C "$probe" check-ignore -q -- "$rel" 2>/dev/null && printf '%s\n' "$rel"
        done
    fi
    rm -rf "$probe"
    return 0
}

# The carried paths a coordination commit would newly stage, one per line.
# ONE predictor for the manager plan, the nothing-to-do test and the release
# preview (TRACKER §134(b2)). It used to be a plain `git add --dry-run` in three
# copies, asked against the .gitignore ON DISK while the apply rewrites that
# file first — so the first commit of a newly declared file was in the apply and
# in none of the preview, the commit subject or the outcome line.
#   $1 root   $2 the .gitignore decision for this run
_fleet_root_pending_paths() {
    local root="$1" decision="${2:-current}"
    local version_name snapshot path force
    version_name="$(_fleet_root_version_name "$root")"
    snapshot="$(_manifest_fleet_snapshot_file)"
    local -A documents=()
    if declare -F _fleet_carried_document_paths >/dev/null 2>&1; then
        while IFS= read -r path; do
            [[ -n "$path" ]] && documents["$path"]=1
        done < <(_fleet_carried_document_paths "$root")
    fi
    # On a run that rewrites the root .gitignore, what a deeper .gitignore will
    # still hide afterwards. See the function for why it is asked this way.
    local -A future_hidden=()
    if _fleet_gitignore_decision_writes "$decision" && [[ ${#documents[@]} -gt 0 ]]; then
        while IFS= read -r path; do
            [[ -n "$path" ]] && future_hidden["$path"]=1
        done < <(_fleet_root_hidden_by_nested_ignore "$root" "$decision" "${!documents[@]}")
    fi
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        [[ -z "${future_hidden[$path]+set}" ]] || continue
        if [[ ! -f "$root/$path" ]]; then
            # A carried DOCUMENT that is tracked and gone from disk: its
            # deletion is a change this root carries. Coordination files keep
            # their old rule — absent means nothing to stage.
            [[ -n "${documents[$path]+set}" ]] || continue
            git -C "$root" ls-files --error-unmatch -- "$path" >/dev/null 2>&1 || continue
        fi
        force=false
        [[ "$path" == "$version_name" || "$path" == "$snapshot" ]] && force=true
        # On `preserved-block` only the block changes, so only what the block
        # carries is read through it; a coordination file stays a plain add.
        if [[ "$decision" == "preserved-block" && -z "${documents[$path]+set}" ]]; then
            :
        elif [[ "$force" != "true" ]] && _fleet_gitignore_decision_writes "$decision"; then
            # Forced, because the root .gitignore that hides it now is about to
            # be rewritten — unless git already names a DIFFERENT file as the
            # one hiding it. (The case where the root rule masks a deeper one
            # is future_hidden, above.)
            force=true
            if git -C "$root" check-ignore -q -- "$path" 2>/dev/null; then
                local hidden_by
                hidden_by="$(git -C "$root" check-ignore -v -- "$path" 2>/dev/null || true)"
                [[ "${hidden_by%%:*}" == ".gitignore" ]] || force=false
            fi
        fi
        if [[ "$force" == "true" ]]; then
            git -C "$root" add -f --dry-run -- "$path" 2>/dev/null | grep -q . && printf '%s\n' "$path"
        else
            git -C "$root" add --dry-run -- "$path" 2>/dev/null | grep -q . && printf '%s\n' "$path"
        fi
    done < <(_fleet_carried_paths "$root")
    return 0
}

# The paths among "$@" whose content NEWLY carries a private-key header,
# space-joined on stdout. The repo ship has refused such a commit since §2(a);
# the fleet root's commit ran no content scan at all, and `fleet.carry_docs`
# widens what that commit pushes — to a folder of prose, where a pasted key is
# exactly the accident to expect (found by the project-coordinator review,
# reproduced with a docs/NOTES.md). Same pattern, same rule as the repo path: a
# key HEAD already holds has been pushed, so it is not a reason to refuse.
#   $1 root   $2 "index" (what is staged) | "worktree" (what would be)
_fleet_root_key_material_hits() {
    local root="$1" source="$2"; shift 2
    local pattern="${_MANIFEST_CLI_KEY_MATERIAL_PATTERN:-}"
    [[ -n "$pattern" ]] || return 0
    local path count head_count blob hits="" head_blobs=""
    for path in "$@"; do
        count=0
        if [[ "$source" == "index" ]]; then
            git -C "$root" cat-file -e ":./$path" 2>/dev/null || continue
            count="$(git -C "$root" show ":./$path" 2>/dev/null | grep -c -E -- "$pattern" || true)"
            blob="$(git -C "$root" rev-parse ":./$path" 2>/dev/null || true)"
        else
            [[ -f "$root/$path" ]] || continue
            count="$(grep -c -E -- "$pattern" "$root/$path" 2>/dev/null || true)"
            blob="$(git -C "$root" hash-object -- "$root/$path" 2>/dev/null || true)"
        fi
        [[ "$count" =~ ^[0-9]+$ && "$count" -gt 0 ]] || continue
        # Already pushed, by COUNT: HEAD's copy of this path holds at least as
        # many headers. A count, not a yes/no — a file that already held one
        # key took a second, different one without a word (steward, round 2).
        head_count=0
        if git -C "$root" cat-file -e "HEAD:./$path" 2>/dev/null; then
            head_count="$(git -C "$root" show "HEAD:./$path" 2>/dev/null | grep -c -E -- "$pattern" || true)"
        fi
        [[ "$head_count" =~ ^[0-9]+$ ]] || head_count=0
        [[ "$count" -le "$head_count" ]] && continue
        # Already pushed, by CONTENT: the same bytes sit in HEAD under another
        # name. A rename of a file whose key HEAD holds is not a new key.
        if [[ -n "$blob" ]]; then
            [[ -n "$head_blobs" ]] || head_blobs="$(git -C "$root" ls-tree -r HEAD 2>/dev/null | awk '{ print $3 }')"
            grep -qxF -- "$blob" <<<"$head_blobs" && continue
        fi
        hits="${hits:+$hits }$path"
    done
    printf '%s' "$hits"
}

# "a,b,c" for up to four names; "a,b,c and N more" beyond that. A root that
# carries documentation can commit dozens of files at once, and a commit
# subject is not the place to list them.
_fleet_join_capped() {
    local -a items=("$@")
    local count=${#items[@]}
    if [[ "$count" -le 4 ]]; then
        (IFS=','; printf '%s' "${items[*]}")
        return 0
    fi
    (IFS=','; printf '%s' "${items[*]:0:3}")
    printf ' and %d more' "$((count - 3))"
}

# -----------------------------------------------------------------------------
# What the root is NOT carrying (TRACKER §134(a))
# -----------------------------------------------------------------------------
# "nothing to commit or push" used to be the whole report at a root holding a
# hand-written document, a document tracked by hand and then edited, a folder
# un-ignored by hand, or a declared file a hand-written .gitignore hides — four
# shapes, and in none of them did any line name a path. Every surface that
# commits at the root now ends by naming what it leaves behind and the one step
# that would carry it. A disclosure, never a refusal: the exit status is
# unchanged, so a root with a deliberate stray file keeps working.
#
# One line per path: "<path><TAB><why, and what would carry it>". Five sources,
# each capped; member paths and nested repositories are never listed, because
# every member is one and none of them belongs in the root.
#   $1 root   $2 the .gitignore decision for this run (default: decide now)
_MANIFEST_CLI_FLEET_UNCARRIED_CAP=10
_fleet_root_uncarried() {
    local root="$1" decision="${2:-}"
    _fleet_dir_is_own_git_repo "$root" || return 0
    [[ -n "$decision" ]] || decision="$(_fleet_gitignore_decision "$root")"

    local path
    local -A carried=() members=() listed=()
    while IFS= read -r path; do
        [[ -n "$path" ]] && carried["$path"]=1
    done < <(_fleet_carried_paths "$root" 2>/dev/null)
    while IFS= read -r path; do
        [[ -n "$path" ]] && members["$path"]=1
    done < <(_fleet_member_relpaths "$root")

    # True when PATH is a member, sits inside one, or is a git repository.
    _fleet_uncarried_is_member() {
        local candidate="${1%/}" member
        [[ -n "${members[$candidate]+set}" ]] && return 0
        for member in "${!members[@]}"; do
            [[ "$candidate" == "$member/"* ]] && return 0
        done
        [[ -e "$root/$candidate/.git" ]] && return 0
        return 1
    }

    # ONE cap and ONE summary row for all five sources. Each used to carry its
    # own copy of both, and the header then counted a summary row as one path.
    # `count` and `more` are this function's locals, reset before each source.
    #   take: true when the path may be printed; it is counted either way.
    #   rest: the "(and N more …)" row, with N in the second field as "+N" so
    #         the printer can add the paths it stands for.
    _fleet_uncarried_take() {
        if (( count >= _MANIFEST_CLI_FLEET_UNCARRIED_CAP )); then more=$((more + 1)); return 1; fi
        count=$((count + 1))
    }
    _fleet_uncarried_rest() {
        (( more > 0 )) && printf '%s\t%s\n' "(and $more more $1)" "+$more"
        return 0
    }

    local config_name="manifest.fleet.config.yaml"
    local carry_on=false folder="" folder_reject=""
    if declare -F _fleet_carry_docs_enabled >/dev/null 2>&1; then
        _fleet_carry_docs_enabled "$root" && carry_on=true
        folder="$(_fleet_docs_root_folder "$root")"
        folder_reject="$(_fleet_docs_folder_reject_reason "$root" "$folder")"
    fi

    local count more

    # 1. Tracked, changed, and outside what this root carries.
    count=0; more=0
    while IFS= read -r path; do
        [[ -n "$path" && -z "${carried[$path]+set}" && -z "${listed[$path]+set}" ]] || continue
        _fleet_uncarried_is_member "$path" && continue
        listed["$path"]=1
        _fleet_uncarried_take || continue
        if [[ "$carry_on" != "true" && -n "$folder" && -z "$folder_reject" && "$path" == "$folder/"* ]]; then
            _fleet_docs_file_check "$path"
            if [[ -z "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]]; then
                printf '%s\t%s\n' "$path" "a tracked document in the fleet docs folder, changed; set fleet.carry_docs: true in $config_name to carry it"
                continue
            fi
        fi
        printf '%s\t%s\n' "$path" "tracked here and changed, but not a file this root carries; commit it with git yourself, or move it into a member"
    done < <(git -C "$root" diff --name-only -z 2>/dev/null | tr '\0' '\n')
    _fleet_uncarried_rest "tracked files with changes"

    # When this run is about to WRITE the allowlist where none exists, "not
    # ignored" is true for one more moment only: afterwards everything outside
    # the allowlist is ignored. So source 2 has nothing durable to say, and
    # source 5 reads every stray top-level file as one the allowlist will hide.
    local allowlist_pending=false
    case "$decision" in create|empty-overwrite) allowlist_pending=true ;; esac

    # 2. Untracked, and not ignored: git shows it, the stager will not add it.
    count=0; more=0
    [[ "$allowlist_pending" == "true" ]] || while IFS= read -r path; do
        [[ -n "$path" && -z "${carried[${path%/}]+set}" && -z "${listed[$path]+set}" ]] || continue
        _fleet_uncarried_is_member "$path" && continue
        # The docs folder gets its own, more useful, lines below.
        [[ -n "$folder" && -z "$folder_reject" && ( "$path" == "$folder/" || "$path" == "$folder/"* ) ]] && continue
        # git reports an untracked directory as ONE line. If the stager is
        # about to add files beneath it, the directory is carried, not left.
        if [[ "$path" == */ ]]; then
            local carried_path holds_carried=false
            for carried_path in "${!carried[@]}"; do
                [[ "$carried_path" == "$path"* ]] && { holds_carried=true; break; }
            done
            [[ "$holds_carried" == "true" ]] && continue
        fi
        listed["$path"]=1
        _fleet_uncarried_take || continue
        printf '%s\t%s\n' "$path" "untracked and not ignored: git will show it, and this root will not commit it"
    done < <(git -C "$root" ls-files --others --exclude-standard --directory --no-empty-directory -z 2>/dev/null | tr '\0' '\n')
    _fleet_uncarried_rest "untracked paths"

    # 3. The fleet documentation folder.
    if [[ -n "$folder" && -d "$root/$folder" ]]; then
        if [[ -n "$folder_reject" ]]; then
            # Only worth a line when somebody asked for it to be carried.
            [[ "$carry_on" == "true" ]] && printf '%s\t%s\n' "$folder/" "fleet.carry_docs is on, but this folder $folder_reject"
        else
            local file rel nested skip
            local -a nested_repos=()
            while IFS= read -r -d '' nested; do
                nested_repos+=("$nested")
            done < <(_fleet_docs_nested_repos "$root/$folder")
            # What the root's repository already tracks under the folder (its
            # index), read ONCE. A tracked file whose working copy changed is
            # source 1's line; one that has not changed is in the repository
            # and is not left behind. The on-arm used to name every such file
            # on every run: a schema committed by hand could never leave the
            # report.
            #
            # `staged` is what the index holds that HEAD does not. Source 1
            # compares the working copy with the index, so a change that is
            # staged and not committed is invisible to it; in the on-arm such a
            # file is named here, as it was before the tracked set existed.
            local -A tracked=() staged=()
            while IFS= read -r -d '' rel; do
                [[ -n "$rel" ]] && tracked["$rel"]=1
            done < <(git -C "$root" ls-files -z -- "$folder" 2>/dev/null)
            while IFS= read -r -d '' rel; do
                [[ -n "$rel" ]] && staged["$rel"]=1
            done < <(git -C "$root" diff --cached --name-only -z -- "$folder" 2>/dev/null)
            count=0; more=0
            while IFS= read -r -d '' file; do
                rel="${file#"$root"/}"
                [[ -z "${listed[$rel]+set}" ]] || continue
                [[ -n "${tracked[$rel]+set}" && ( "$carry_on" != "true" || -z "${staged[$rel]+set}" ) ]] && continue
                skip=false
                for nested in ${nested_repos[@]+"${nested_repos[@]}"}; do
                    [[ "$file" == "$nested"* ]] && { skip=true; break; }
                done
                # A nested repository gets ONE line, below — not one per file,
                # which would spend the whole cap on its .git internals.
                [[ "$skip" == "true" ]] && continue
                _fleet_docs_file_check "$rel"
                if [[ "$carry_on" == "true" ]]; then
                    # On: carried files are fine; say why the others are not.
                    [[ -L "$file" ]] && _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="is a symbolic link"
                    [[ -n "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]] || continue
                    # Hidden files are tool state far more often than documents.
                    [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is hidden"* ]] && continue
                    listed["$rel"]=1
                    _fleet_uncarried_take || continue
                    printf '%s\t%s\n' "$rel" "in the carried folder, but $_MANIFEST_CLI_FLEET_NAME_CHECK_REASON"
                else
                    # Off: name the documents that would be carried, and that
                    # no commit holds, with the one key that carries them.
                    [[ -L "$file" || -n "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]] && continue
                    listed["$rel"]=1
                    _fleet_uncarried_take || continue
                    printf '%s\t%s\n' "$rel" "a document in the fleet docs folder, in no commit; set fleet.carry_docs: true in $config_name to carry it"
                fi
            done < <(find "$root/$folder" \( -type f -o -type l \) -print0 2>/dev/null | LC_ALL=C sort -z)
            _fleet_uncarried_rest "files under $folder/"
            if [[ "$carry_on" == "true" ]]; then
                for nested in ${nested_repos[@]+"${nested_repos[@]}"}; do
                    printf '%s\t%s\n' "${nested#"$root"/}" "in the carried folder, but is a nested git repository; nothing inside it is carried"
                done
            fi
        fi
    fi

    # 4. Carried by declaration, and hidden by a .gitignore this run will not
    #    rewrite: the stager's `git add` fails on it and moves on.
    if ! _fleet_gitignore_decision_writes "$decision"; then
        local version_name snapshot ignored_by
        version_name="$(_fleet_root_version_name "$root")"
        snapshot="$(_manifest_fleet_snapshot_file)"
        count=0; more=0
        for path in "${!carried[@]}"; do
            [[ -f "$root/$path" ]] || continue
            # These two are force-added, so a rule cannot hide them.
            [[ "$path" == "$version_name" || "$path" == "$snapshot" ]] && continue
            # -q decides; -v only names the rule. Asked alone, -v also answers
            # for a path whose LAST matching rule is a re-include, which is a
            # file git will add — and that read every carried document as hidden
            # by the very line that carries it.
            git -C "$root" check-ignore -q -- "$path" 2>/dev/null || continue
            ignored_by="$(git -C "$root" check-ignore -v -- "$path" 2>/dev/null)" || continue
            [[ -n "$ignored_by" ]] || continue
            listed["$path"]=1
            _fleet_uncarried_take || continue
            ignored_by="${ignored_by%%$'\t'*}"
            printf '%s\t%s\n' "$path" "set to be carried, but ignored by ${ignored_by%:*} (rule '${ignored_by##*:}'); remove that rule or the file is never committed"
        done
        _fleet_uncarried_rest "declared files a rule hides"
    fi

    # 5. Ordinary files at the top level that the root's ignore rules hide.
    #    Not hidden names and not directories: every member is a directory, and
    #    a dotfile at a root is tool state far more often than a document.
    local entry name reject
    count=0; more=0
    for entry in "$root"/*; do
        [[ -f "$entry" && ! -L "$entry" ]] || continue
        name="${entry##*/}"
        [[ -z "${carried[$name]+set}" && -z "${listed[$name]+set}" ]] || continue
        git -C "$root" ls-files --error-unmatch -- "$name" >/dev/null 2>&1 && continue
        if [[ "$allowlist_pending" != "true" ]]; then
            git -C "$root" check-ignore -q -- "$name" 2>/dev/null || continue
        fi
        listed["$name"]=1
        _fleet_uncarried_take || continue
        reject="$(_fleet_coordination_name_reject_reason "$name" "" "$root")"
        if [[ -n "$reject" ]]; then
            printf '%s\t%s\n' "$name" "ignored here, and cannot be declared: the name $reject"
        else
            printf '%s\t%s\n' "$name" "ignored here; add it to fleet.coordination_files in $config_name to carry it"
        fi
    done
    _fleet_uncarried_rest "ignored files at the root"

    unset -f _fleet_uncarried_is_member _fleet_uncarried_take _fleet_uncarried_rest
    return 0
}

# Print the report under a fleet-root heading. Silent when there is nothing to
# say, so a clean root's output is what it always was.
#   $1 root   $2 .gitignore decision (optional)
_fleet_root_report_uncarried() {
    local root="$1" decision="${2:-}"
    local rows
    rows="$(_fleet_root_uncarried "$root" "$decision")"
    [[ -n "$rows" ]] || return 0
    # The header counts PATHS. A "(and N more …)" row stands for N of them; it
    # was counted as one, so thirteen schemas and a README were "12 path(s)".
    #
    # Only a row SHAPED like the summary is read as one. Rows are lines and
    # fields are tabs, so a file name holding a tab and a line break arrives as
    # two rows, and the first can end in "+500" — or in "+08", which is not an
    # octal number and stopped the run. Hence the shape test, the digit limit
    # and the explicit base. A name written to imitate the whole summary row
    # could still add to the count; it cannot stop the run.
    local total=0 path why
    local -a lines=()
    while IFS=$'\t' read -r path why; do
        [[ -n "$path" ]] || continue
        if [[ "$path" == "(and "*" more "*")" && "$why" =~ ^\+([0-9]{1,9})$ ]]; then
            total=$((total + 10#${BASH_REMATCH[1]}))
            lines+=("      $path")
        else
            total=$((total + 1))
            lines+=("      $path${why:+ — $why}")
        fi
    done <<<"$rows"
    echo "  - fleet root: $total path(s) here are NOT carried by this root:"
    printf '%s\n' "${lines[@]}"
    return 0
}

# Stage ONLY the coordination files, by name; refuse the commit if ANYTHING else
# is staged; commit with MESSAGE.
#
# SECURITY: never `git add .`/-A. The allowlist is _fleet_coordination_files, the
# same list the .gitignore re-includes, so a dirty root can never sweep member
# repos, source, or secrets into the coordination repo — and a file outside the
# list that the USER staged by hand is refused rather than committed.
#
#   $1 root   $2 commit message
# Returns 0 when a commit was made; 3 when the staged set was empty
# (idempotent); 1 on refusal or a failed commit — the executor has by then
# replayed everything git and its hooks printed and named the cause (§82).
# Nothing on stdout is a protocol: callers switch on the return code.
_fleet_root_commit_coordination() {
    local root="$1" message="$2"
    local version_name
    version_name="$(_fleet_root_version_name "$root")"
    local f
    local -a allowlist=()
    while IFS= read -r f; do
        [[ -n "$f" ]] && allowlist+=("$f")
    done < <(_fleet_carried_paths "$root")
    # What fleet.carry_docs adds. Only for these is a file gone from disk still
    # something to stage: a deleted document is a change the root carries.
    local -A documents=()
    if declare -F _fleet_carried_document_paths >/dev/null 2>&1; then
        while IFS= read -r f; do
            [[ -n "$f" ]] && documents["$f"]=1
        done < <(_fleet_carried_document_paths "$root")
    fi

    # Record what the caller already had staged BEFORE this run touches the
    # index, so the abort path below can undo exactly what this run added and
    # nothing else (TRACKER §3 — it used to run a pathspec-less `git reset`,
    # which discarded the user's entire staged set on refusal).
    # Names from git are read NUL-separated everywhere in this function. In
    # line output git QUOTES a name with a non-ASCII byte, a quote or a
    # backslash, and a quoted name equals nothing on the allowlist — so a
    # document called café.md was staged by this run and then refused by this
    # run's own verifier (found by the pre-commit steward review).
    local line
    local -A preexisting_staged=()
    while IFS= read -r -d '' line; do
        [[ -n "$line" ]] && preexisting_staged["$line"]=1
    done < <(git -C "$root" diff --cached --name-only -z 2>/dev/null)

    local -a staged_by_run=()
    for f in "${allowlist[@]}"; do
        if [[ ! -f "$root/$f" ]]; then
            [[ -n "${documents[$f]+set}" ]] || continue
            git -C "$root" ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || continue
        fi
        if [[ "$f" == "$version_name" || "$f" == "$(_manifest_fleet_snapshot_file)" ]]; then
            # Force-added: coordination by definition, even under a custom name
            # that a preserved (non-allowlist) .gitignore happens to ignore.
            git -C "$root" add -f -- "$f" 2>/dev/null || continue
        else
            git -C "$root" add -- "$f" 2>/dev/null || continue
        fi
        [[ -n "${preexisting_staged[$f]+set}" ]] || staged_by_run+=("$f")
    done

    # Defense-in-depth: refuse to commit if ANYTHING outside the allowlist is staged.
    local bad="" allowed
    local -a staged_names=()
    while IFS= read -r -d '' line; do
        [[ -n "$line" ]] || continue
        staged_names+=("$line")
        allowed=false
        for f in "${allowlist[@]}"; do
            [[ "$line" == "$f" ]] && { allowed=true; break; }
        done
        [[ "$allowed" == "true" ]] || bad="$bad $line"
    done < <(git -C "$root" diff --cached --name-only -z 2>/dev/null)
    if [[ -n "$bad" ]]; then
        log_error "Fleet-root commit ABORTED: non-coordination files staged at the root:$bad"
        log_error "Refusing to commit — this would leak workspace content into the coordination repo."
        # Unstage only what this run staged. The offending paths were staged by
        # the user, and unstaging those would reverse a staging decision this
        # code has no business touching.
        if [[ ${#staged_by_run[@]} -gt 0 ]]; then
            git -C "$root" reset -q -- "${staged_by_run[@]}" >/dev/null 2>&1 || true
        fi
        return 1
    fi

    # Nothing staged -> idempotent skip. Reported as a RETURN CODE, not a word
    # on stdout: this function's stdout used to be its protocol ("committed" /
    # "nothing", captured with $( ) at both callers), which is exactly why the
    # commit's own output had to be thrown away — a hook's refusal printed to
    # stdout would have corrupted the token. Return codes leave stdout free for
    # whatever git and its hooks say (§82).
    if [[ ${#staged_names[@]} -eq 0 ]]; then
        return 3
    fi

    # Content, last: nothing with a private-key header newly in it is committed
    # from a fleet root. The manager's plan refuses the same thing before any
    # write; this is the check that holds for every caller.
    local key_hits
    key_hits="$(_fleet_root_key_material_hits "$root" index "${staged_names[@]}")"
    if [[ -n "$key_hits" ]]; then
        log_error "Fleet-root commit ABORTED: private key material (a PEM, OpenPGP or PuTTY header) in: $key_hits"
        log_error "Nothing was committed. Remove the key from the file, or keep the file out of what this root carries. If the file was only renamed and edited, commit the rename on its own first: unchanged bytes HEAD already holds are not refused."
        if [[ ${#staged_by_run[@]} -gt 0 ]]; then
            git -C "$root" reset -q -- "${staged_by_run[@]}" >/dev/null 2>&1 || true
        fi
        return 1
    fi

    local rc=0
    manifest_git_commit "$root" "$message" || rc=$?
    case "$rc" in
        0|3) return "$rc" ;;
    esac

    # The commit was refused. The executor has already replayed what git and
    # its hooks printed and named the cause; this used to be "is git
    # user.name/user.email configured?", a guess that was wrong every time a
    # hook said no. Symmetric with the refusal path above: undo exactly what
    # THIS run staged, keep the files as written — the stamped version file is
    # the only record of the version this run meant to land — and say what is
    # left and how to finish.
    if [[ ${#staged_by_run[@]} -gt 0 ]]; then
        git -C "$root" reset -q -- "${staged_by_run[@]}" >/dev/null 2>&1 || true
    fi
    # Say exactly what the index holds now: what this run had added is undone;
    # what the user had staged before the run (the version file included, if
    # they had staged it — the stamp overwrote its content on disk) stays.
    local remaining
    remaining="$(git -C "$root" diff --cached --name-only 2>/dev/null || true)"
    remaining="${remaining//$'\n'/ }"
    log_error "Fleet root: the coordination commit was not made. Undone: this run's staging of ${staged_by_run[*]:-nothing}. Still staged from before this run: ${remaining:-nothing}. The stamped version file keeps its new content on disk either way — it is the only record of the intended version. Once the cause above is fixed, 'manifest ship fleet manager -y' commits the coordination files; 'git -C \"$root\" checkout -- <file>' discards one."
    return 1
}

# Push ROOT's current branch to origin. A silent no-op (0) when local_only or
# when no origin is configured. Returns 1 when the push cannot happen or fails;
# both fleet ship and manager-only ship report an incomplete push as failure.
#   $1 root   $2 local_only
_fleet_root_push() {
    local root="$1" local_only="$2"
    [[ "$local_only" != "true" ]] || return 0
    git -C "$root" remote get-url origin >/dev/null 2>&1 || return 0
    local branch
    if ! branch="$(git -C "$root" symbolic-ref --short -q HEAD 2>/dev/null)" || [[ -z "$branch" ]]; then
        # Pushing "main" from a detached HEAD would publish a branch the user is
        # not on; the old fallback did exactly that.
        log_error "Fleet root: HEAD is detached; nothing pushed."
        return 1
    fi
    # Set the upstream on the first push so _fleet_root_has_unpushed_commits can
    # answer next time; never rewrite an upstream that already exists.
    local -a push_args=(push)
    git -C "$root" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1 || push_args+=(-u)
    if git -C "$root" "${push_args[@]}" origin "$branch" >/dev/null 2>&1; then
        echo "  - fleet root: pushed $branch"
        return 0
    fi
    return 1
}

# -----------------------------------------------------------------------------
# Function: _fleet_root_release (internal)
# -----------------------------------------------------------------------------
# After a fleet ship, bump + commit the fleet-level version file at the
# coordination root. SECURITY: stages ONLY coordination files (by name) and
# verifies the staged set before committing — never `git add .`/-A — so a dirty
# root can never sweep member repos, source, or secrets into the commit.
#
#   $1 increment_type   $2 execution_mode (preview|apply)
#   $3 local_only (true|false)   $4 completed_count (members that shipped)
# Fires when a member shipped OR the coordination root itself carries unpushed
# commits (a root-only release: coordination docs/config that landed without any
# member bump — the version stamp marks the fleet state and the branch push
# lands the pending root commits). Idempotent: no-op when scheme=none, neither
# trigger holds, or the version is unchanged. Returns non-zero on real failure
# (caller treats it as a warning — members have already shipped).
#
# For a change to the coordination files THEMSELVES — no member shipped, nothing
# committed yet — the scope is `manifest ship fleet manager` (fleet_ship_manager).
# -----------------------------------------------------------------------------
# The fleet version HEAD actually carries — as opposed to what the loader read
# from the file on DISK (MANIFEST_CLI_FLEET_VERSION). Empty on an unborn HEAD
# or when the file is not tracked. `HEAD:./name`, not `HEAD:name`: a bare path
# after the colon is relative to the repository's top level, so a fleet root
# that is a subdirectory of a larger repo would read the wrong file.
_fleet_root_committed_version() {
    local root="$1" name="$2" v
    v="$(git -C "$root" show "HEAD:./$name" 2>/dev/null || true)"
    v="${v//[[:space:]]/}"
    printf '%s' "$v"
}

# The version stamped on DISK that HEAD does not carry, or nothing (§83). Both
# sides are compared whitespace-stripped: a trailing space or a CRLF in the
# file is not a pending stamp, and the first cut read it as one and committed
# the corrupted file under a bump subject (found by the pre-commit steward
# review). Empty when HEAD has no committed version to compare against — an
# unborn HEAD, an untracked file — so a first init never "lands" anything.
# ONE comparison for the release tail, the manager and the nothing-to-do stop.
_fleet_root_pending_version() {
    local root="$1" name="$2" disk="$3" committed
    disk="${disk//[[:space:]]/}"
    committed="$(_fleet_root_committed_version "$root" "$name")"
    if [[ -n "$committed" && -n "$disk" && "$disk" != "$committed" ]]; then
        printf '%s' "$disk"
    fi
}

# Record and print the fleet root's outcome for this run. ONE renderer for
# preview and apply (§83): "no root bump" used to be conveyed by omission alone,
# and the default scheme is `none`, so most fleets never saw a root line at all.
# The closing block reads _MANIFEST_CLI_FLEET_ROOT_OUTCOME.
_MANIFEST_CLI_FLEET_ROOT_OUTCOME=""
_fleet_root_outcome() {
    _MANIFEST_CLI_FLEET_ROOT_OUTCOME="$1"
    echo "  - fleet root: $1"
}

_fleet_root_release() {
    local increment_type="$1" execution_mode="$2" local_only="$3" completed_count="${4:-0}"
    local scheme="${MANIFEST_CLI_FLEET_VERSIONING:-none}"
    local root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    _MANIFEST_CLI_FLEET_ROOT_OUTCOME=""

    # Manager work is part of every fleet ship, including unversioned fleets
    # and runs with no member releases. Reuse its planner and allowlisted writer.
    # The fleet apply already owns the lock; preview never acquires it.
    if [[ "$scheme" == "none" ]] || { [[ "$completed_count" -le 0 ]] && ! _fleet_root_has_unpushed_commits "$root"; }; then
        _fleet_manager_run "$execution_mode" "$local_only" "$increment_type" false held
        return $?
    fi

    local version_name current pending next
    version_name="$(_fleet_root_version_name "$root")"
    current="${MANIFEST_CLI_FLEET_VERSION:-}"
    current="${current//[[:space:]]/}"
    # A stamp on disk that HEAD does not carry is usually one an earlier run
    # wrote and could not commit (a refused hook, say) — or a hand edit, which
    # is why the messages below do not claim to know. It lands first, as its
    # own commit; the bump for THIS release counts from it. A retry used to
    # read the dirty file as "current" and stamp again, burning a number the
    # fleet never had.
    pending="$(_fleet_root_pending_version "$root" "$version_name" "$current")"
    next="$(_fleet_next_version "$scheme" "$current" "$increment_type")"
    [[ -n "$next" && "$next" != "$current" ]] || next=""

    if [[ -z "$next" && -z "$pending" ]]; then
        # A date stamp can be unchanged within the same second. The manager
        # still has to commit coordination edits or push existing commits.
        _fleet_manager_run "$execution_mode" "$local_only" "$increment_type" false held
        return $?
    fi

    if [[ "$execution_mode" != "apply" ]]; then
        if [[ -n "$pending" ]]; then
            echo "  - fleet root: would land the pending fleet version $pending ($version_name is stamped on disk, not committed)"
        fi
        if [[ -n "$next" ]]; then
            _fleet_root_outcome "would bump fleet version ${current:-(unset)} → $next (commit $version_name)"
        else
            _fleet_root_outcome "would land the pending fleet version $pending"
        fi
        # The bump commit stages every carried path with a change, not the
        # version file alone, and this preview used to name only that one.
        if _fleet_dir_is_own_git_repo "$root"; then
            local release_decision also_path
            local -a also=()
            release_decision="$(_fleet_gitignore_decision "$root")"
            while IFS= read -r also_path; do
                [[ -n "$also_path" && "$also_path" != "$version_name" ]] && also+=("$also_path")
            done < <(_fleet_root_pending_paths "$root" "$release_decision")
            if [[ ${#also[@]} -gt 0 ]]; then
                echo "  - fleet root: that commit would also carry ${#also[@]} other file(s):"
                for also_path in "${also[@]}"; do
                    echo "      $also_path"
                done
            fi
            _fleet_root_report_uncarried "$root" "$release_decision"
        fi
        return 0
    fi

    if ! _fleet_root_ensure_repo "$root"; then
        _fleet_root_outcome "FAILED: the coordination root could not be prepared (see above)"
        return 1
    fi

    local commit_rc=0
    if [[ -n "$pending" ]]; then
        _fleet_root_commit_coordination "$root" "chore(fleet): bump fleet version to $pending" || commit_rc=$?
        case "$commit_rc" in
            0) echo "  - fleet root: landed the pending fleet version $pending (was stamped on disk, not committed)" ;;
            3) ;;
            *) _fleet_root_outcome "FAILED: the pending fleet version $pending could not be committed (see above); $version_name still holds it on disk"
               return 1 ;;
        esac
        if [[ -z "$next" ]]; then
            _fleet_manager_run "$execution_mode" "$local_only" "$increment_type" false held
            return $?
        fi
    fi

    if ! _fleet_root_write_version_file "$root" "$version_name" "$next"; then
        _fleet_root_outcome "FAILED: could not write $version_name (see above)"
        return 1
    fi
    commit_rc=0
    _fleet_root_commit_coordination "$root" "chore(fleet): bump fleet version to $next" || commit_rc=$?
    case "$commit_rc" in
        0) ;;
        # Version file unchanged on disk -> nothing staged -> idempotent skip.
        3) _fleet_manager_run "$execution_mode" "$local_only" "$increment_type" false held
           return $? ;;
        *) _fleet_root_outcome "FAILED: the coordination commit was refused (see above); $version_name is stamped $next on disk, not committed"
           return 1 ;;
    esac

    # Push only on a non-local ship, and only when a remote is configured. A
    # failed push leaves the fleet incomplete, even though the commit is local.
    if ! _fleet_root_push "$root" "$local_only"; then
        log_warning "Fleet-root release: push failed; the fleet version commit is local."
        _fleet_root_outcome "committed fleet version $next; PUSH FAILED (the commit is local)"
        return 1
    fi
    if [[ "$local_only" == "true" ]]; then
        _fleet_root_outcome "committed fleet version $next (local: not pushed)"
    elif git -C "$root" remote get-url origin >/dev/null 2>&1; then
        _fleet_root_outcome "committed fleet version $next and pushed"
    else
        _fleet_root_outcome "committed fleet version $next (no origin remote; nothing to push)"
    fi
    _fleet_root_report_uncarried "$root"
    return 0
}

# -----------------------------------------------------------------------------
# COMMAND: ship fleet manager
# -----------------------------------------------------------------------------
# Commit and push the fleet COORDINATION ROOT only (TRACKER §77(b)).
#
# The root is a git repo carrying the coordination files — fleet config, roster
# TSV, allowlist .gitignore, fleet changelog, fleet version file. `ship fleet`
# walks every member and reaches the root only as a tail step, and that step
# fires only when a member shipped or the root already carried unpushed
# commits — so a change to the coordination files themselves had no way to land
# except a full fleet ship in which every member was a no-op. This verb is the
# missing scope.
#
# The root does NOT get the repo release treatment: no VERSION bump, no tag, no
# GitHub release, no Homebrew. It is not a product. When the fleet has a
# versioning scheme, the fleet version file is stamped alongside the commit —
# the same stamp the root-only release makes — so the fleet state stays marked.
#
# Writes go through the primitives above: staging by allowlist name with the
# staged-set verifier, so a dirty root can never sweep member repos or secrets
# into the coordination repo. Members are never touched.
#
#   manifest ship fleet manager [patch|minor|major|revision] [-y|--yes] [--dry-run] [--local]
# -----------------------------------------------------------------------------
_fleet_manager_scope_block() {
    local root="$1"
    echo ""
    echo "Fleet scope"
    echo "-----------"
    printf "  %-10s %s\n" "Fleet:" "${MANIFEST_CLI_FLEET_NAME:-unnamed-fleet}"
    printf "  %-10s %s\n" "Root:" "$root"
    printf "  %-10s %s\n" "Config:" "${MANIFEST_CLI_FLEET_CONFIG_FILE:-manifest.fleet.config.yaml}"
    printf "  %-10s %s\n" "Scope:" "fleet manager"
    printf "  %-10s %s\n" "Mutation:" "the coordination root only — members are not touched"
}

# True when NAME is already in the array named by $1 (nameref).
_fleet_manager_list_has() {
    local -n _list_ref="$1"
    local needle="$2" item
    for item in "${_list_ref[@]}"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

fleet_ship_manager() {
    local execution_mode="preview"
    local local_only=false
    local remaining_args=()
    if ! manifest_execution_parse execution_mode local_only remaining_args "$@"; then
        return 1
    fi
    set -- "${remaining_args[@]}"

    local increment_type="patch" bump_requested=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            patch|minor|major|revision)
                increment_type="$1"; bump_requested=true; shift ;;
            --help)
                cat << 'EOF'
Usage: manifest ship fleet manager [patch|minor|major|revision] [-y|--yes] [--dry-run] [--local]

Commit and push the fleet coordination root ONLY — the fleet config, the roster
(manifest.fleet.tsv), the allowlist .gitignore, CHANGELOG_FLEET.md, the fleet
version file, any file named under fleet.coordination_files and, with
fleet.carry_docs: true, the documents in the fleet docs folder. Members are not
touched, and the root gets no release treatment (no VERSION bump, tag, GitHub
release or Homebrew).

Options:
  --dry-run                 Explicit preview; no writes, commits, or pushes
  -y, --yes                 Apply: commit the coordination files and push
  --local                   With -y, commit only — no push
  patch|minor|major|revision
                            Stamp the fleet version file even when nothing else
                            changed. Only fleet.versioning: semver reads the
                            word; the date and increment schemes ignore it.
                            Without it, a stamp accompanies a commit and is
                            never made on its own.

Flow:
  preview: name the files that would be committed, the stamp, and the push
  -y:      allowlist .gitignore -> stamp (if fleet.versioning != none) -> commit -> push

Nothing outside the coordination allowlist is ever staged. A root with other
files already staged is refused before any commit. Paths at the root that are
not carried are named at the end of the preview and of the apply, each with the
one step that would carry it.
EOF
                return 0 ;;
            *)
                log_error "Unknown option for 'manifest ship fleet manager': $1"
                return 1 ;;
        esac
    done

    if ! _fleet_require_initialized "ship fleet manager"; then
        return 1
    fi

    _fleet_manager_run "$execution_mode" "$local_only" "$increment_type" "$bump_requested"
}

# Shared manager planner/executor. Only the fleet release tail passes "held":
# it already owns the same lock, so taking it again would refuse our own run.
_fleet_manager_run() {
    local execution_mode="$1" local_only="$2" increment_type="$3" bump_requested="$4"
    local lock_mode="${5:-acquire}"

    local root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    local scheme="${MANIFEST_CLI_FLEET_VERSIONING:-none}"
    local version_name
    version_name="$(_fleet_root_version_name "$root")"
    local is_repo=true
    _fleet_dir_is_own_git_repo "$root" || is_repo=false

    # ---- plan (read-only; the apply below acts on exactly this) -------------
    local f line allowed
    local -a allowlist=() to_commit=() staged_bad=()
    while IFS= read -r f; do
        [[ -n "$f" ]] && allowlist+=("$f")
    done < <(_fleet_carried_paths "$root")
    # What fleet.carry_docs adds, kept apart for one decision below: a commit
    # of documents alone does not stamp a fleet version (TRACKER §134 D4).
    local -A document_paths=()
    if declare -F _fleet_carried_document_paths >/dev/null 2>&1; then
        while IFS= read -r f; do
            [[ -n "$f" ]] && document_paths["$f"]=1
        done < <(_fleet_carried_document_paths "$root")
    fi
    # Decided BEFORE the plan reads the index: whether this run rewrites the
    # .gitignore changes which carried files git will let it add.
    local gitignore_decision
    gitignore_decision="$(_fleet_gitignore_decision "$root")"

    if [[ "$is_repo" == "true" ]]; then
        # Already staged: what a commit would carry, and what would make it refuse.
        while IFS= read -r -d '' line; do
            [[ -n "$line" ]] || continue
            allowed=false
            for f in "${allowlist[@]}"; do
                [[ "$line" == "$f" ]] && { allowed=true; break; }
            done
            if [[ "$allowed" == "true" ]]; then
                to_commit+=("$line")
            else
                staged_bad+=("$line")
            fi
        done < <(git -C "$root" diff --cached --name-only -z 2>/dev/null)
        # Not yet staged: exactly what the stager's `git add` would pick up,
        # asked of the one predictor the nothing-to-do test and the release
        # preview also read. It answers "would adding this change the index" for
        # modified, untracked and deleted alike, stays silent for a clean file,
        # and reads the .gitignore as this run will leave it — the piece the
        # first version lacked, which is how a newly declared file was committed
        # by the apply and named by nothing (TRACKER §134(b2)).
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            _fleet_manager_list_has to_commit "$f" && continue
            to_commit+=("$f")
        done < <(_fleet_root_pending_paths "$root" "$gitignore_decision")
    else
        # Not a repository yet: everything carried that exists will be staged —
        # except what a .gitignore inside the documentation folder hides.
        local -A hidden_at_init=()
        while IFS= read -r f; do
            [[ -n "$f" ]] && hidden_at_init["$f"]=1
        done < <(_fleet_root_hidden_by_nested_ignore "$root" create ${document_paths[@]+"${!document_paths[@]}"})
        for f in "${allowlist[@]}"; do
            [[ -f "$root/$f" && -z "${hidden_at_init[$f]+set}" ]] && to_commit+=("$f")
        done
    fi

    if [[ "${_MANIFEST_CLI_FLEET_SNAPSHOT_PLANNED:-0}" == 1 ]]; then
        _fleet_manager_list_has to_commit "$(_manifest_fleet_snapshot_file)" || to_commit+=("$(_manifest_fleet_snapshot_file)")
    fi

    case "$gitignore_decision" in
        # Every decision that WRITES belongs here — `stale` converges an
        # existing root's re-include set (§77(c)) and is a coordination change
        # exactly like the other two. `preserved-stale` is deliberately absent:
        # it announces and writes nothing, so listing it would promise a commit
        # the apply will not make. `preserved-block` writes Manifest's own block
        # into an edited file, so it is here.
        create|empty-overwrite|stale|preserved-block)
            # The allowlist write is itself a coordination change.
            _fleet_manager_list_has to_commit ".gitignore" || to_commit+=(".gitignore")
            ;;
    esac

    # Stamp the fleet version alongside a commit when the fleet has a scheme, or
    # on explicit request (a bump word given). Never speculatively.
    #
    # A stamp on disk that HEAD does not carry is one an earlier run wrote and
    # could not commit (§83). That version is LANDED as-is: this used to read
    # the dirty file as "current" and stamp again, so the recovery the failure
    # message recommends burned a number the fleet never had at HEAD.
    local current="${MANIFEST_CLI_FLEET_VERSION:-}" next="" pending=""
    current="${current//[[:space:]]/}"
    if [[ "$is_repo" == "true" ]]; then
        pending="$(_fleet_root_pending_version "$root" "$version_name" "$current")"
    fi
    # A commit of documents alone does not stamp: a fleet version records a
    # release of the member set, and a corrected typo is not one (§134 D4).
    local coordination_changes=0
    for f in ${to_commit[@]+"${to_commit[@]}"}; do
        [[ -n "${document_paths[$f]+set}" ]] && continue
        # The .gitignore changing only inside the documentation block is part
        # of the documents' bookkeeping, not a coordination change.
        if [[ "$f" == ".gitignore" && "$is_repo" == "true" ]] \
           && _fleet_gitignore_change_is_block_only "$root" "$gitignore_decision"; then
            continue
        fi
        coordination_changes=$((coordination_changes + 1))
    done
    if [[ -z "$pending" && "$scheme" != "none" ]] && { [[ "$coordination_changes" -gt 0 ]] || [[ "$bump_requested" == "true" ]]; }; then
        next="$(_fleet_next_version "$scheme" "$current" "$increment_type")"
        [[ -n "$next" && "$next" != "$current" ]] || next=""
    fi
    local stamp="${next:-$pending}"
    if [[ -n "$stamp" ]]; then
        _fleet_manager_list_has to_commit "$version_name" || to_commit+=("$version_name")
    fi

    # Push: something to push, somewhere to push it, and permission to.
    local has_origin=false branch="" push_note=""
    if [[ "$is_repo" == "true" ]]; then
        git -C "$root" remote get-url origin >/dev/null 2>&1 && has_origin=true
        branch="$(git -C "$root" symbolic-ref --short -q HEAD 2>/dev/null || true)"
    else
        branch="main"
    fi
    local will_commit=false will_push=false
    [[ ${#to_commit[@]} -gt 0 ]] && will_commit=true
    if [[ "$local_only" == "true" ]]; then
        push_note="--local: nothing pushed"
    elif [[ "$has_origin" != "true" ]]; then
        push_note="no origin remote on the coordination root; nothing to push"
    elif [[ "$will_commit" == "true" ]] || _fleet_root_has_unpushed_commits "$root"; then
        will_push=true
    elif git -C "$root" rev-parse -q --verify HEAD >/dev/null 2>&1 \
         && ! git -C "$root" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
        # Commits exist and origin exists but no upstream was ever set: unpushed
        # by definition, and _fleet_root_has_unpushed_commits cannot see it.
        will_push=true
    fi

    # Commit message: say what the commit is, in the order a reader cares about.
    local -a changed_files=()
    for f in "${to_commit[@]}"; do
        [[ "$f" == "$version_name" && -n "$stamp" ]] && continue
        changed_files+=("$f")
    done
    local message="chore(fleet): update coordination files"
    if [[ -n "$stamp" && ${#changed_files[@]} -gt 0 ]]; then
        message="chore(fleet): bump fleet version to $stamp (updates: $(_fleet_join_capped "${changed_files[@]}"))"
    elif [[ -n "$stamp" ]]; then
        message="chore(fleet): bump fleet version to $stamp"
    elif [[ ${#changed_files[@]} -gt 0 ]]; then
        message="chore(fleet): update $(_fleet_join_capped "${changed_files[@]}")"
    fi

    _fleet_manager_scope_block "$root"

    # The two refusals, decided ONCE so the preview and the apply cannot read
    # the same root differently: the preview names them and withholds the
    # replay hint; the apply stops before any write.
    local -a refusals=()
    if [[ ${#staged_bad[@]} -gt 0 ]]; then
        refusals+=("non-coordination files are staged at the root: ${staged_bad[*]} — unstage them first: git -C \"$root\" reset -- <path>")
    fi
    if [[ "$is_repo" == "true" && -z "$branch" ]]; then
        refusals+=("the coordination root is on a detached HEAD — check out a branch first")
    fi
    if [[ "$is_repo" == "true" && ${#to_commit[@]} -gt 0 ]]; then
        local key_hits
        key_hits="$(_fleet_root_key_material_hits "$root" worktree "${to_commit[@]}")"
        if [[ -n "$key_hits" ]]; then
            refusals+=("private key material (a PEM, OpenPGP or PuTTY header) in: $key_hits — remove the key from the file, or keep the file out of what this root carries")
        fi
    fi
    if [[ -n "$pending" && "$bump_requested" == "true" ]]; then
        refusals+=("a fleet version stamp $pending is on disk and not committed — run without a bump word to land it, or discard it: git -C \"$root\" checkout -- $version_name")
    fi

    # ---- preview ------------------------------------------------------------
    if [[ "$execution_mode" == "preview" ]]; then
        echo ""
        echo "Fleet manager plan"
        # Nothing to do — unless `-y` would REFUSE. That case falls through to
        # the full plan, which prints the refusal: this return used to sit above
        # it, so a root whose only pending change was a hand-staged stray file
        # previewed as "nothing to commit or push" and then refused on apply
        # (TRACKER §134(b1)).
        if [[ "$will_commit" != "true" && "$will_push" != "true" && ${#refusals[@]} -eq 0 ]]; then
            echo "  - fleet root: nothing to commit or push"
            _MANIFEST_CLI_FLEET_ROOT_OUTCOME="nothing to commit or push"
            [[ -n "$push_note" ]] && echo "    ($push_note)"
            _fleet_root_report_uncarried "$root" "$gitignore_decision"
            echo ""
            echo "No changes written."
            return "$(manifest_preview_exit_code)"
        fi
        [[ "$is_repo" == "true" ]] || echo "  - fleet root: would git init the coordination root (branch main)"
        case "$gitignore_decision" in
            create)          echo "  - fleet root: would write the allowlist .gitignore" ;;
            empty-overwrite) echo "  - fleet root: would replace the empty .gitignore with the allowlist" ;;
        esac
        if [[ -n "$pending" ]]; then
            echo "  - fleet root: would land the pending fleet version $pending ($version_name is stamped on disk, not committed)"
        elif [[ -n "$next" ]]; then
            echo "  - fleet root: would stamp fleet version ${current:-(unset)} → $next ($version_name)"
        fi
        if [[ "$will_commit" == "true" ]]; then
            # Every file, by name: the preview is where a widened set is
            # disclosed. Past four, one per line rather than one long one.
            if [[ ${#to_commit[@]} -le 4 ]]; then
                echo "  - fleet root: would commit $(IFS=', '; echo "${to_commit[*]}")"
            else
                echo "  - fleet root: would commit ${#to_commit[@]} files:"
                for f in "${to_commit[@]}"; do
                    echo "      $f"
                done
            fi
            echo "      \"$message\""
        fi
        if [[ "$will_push" == "true" ]]; then
            echo "  - fleet root: would push ${branch:-HEAD} to origin"
        elif [[ -n "$push_note" ]]; then
            echo "  - fleet root: $push_note"
        fi
        _fleet_root_report_uncarried "$root" "$gitignore_decision"
        if [[ ${#refusals[@]} -gt 0 ]]; then
            local r
            for r in "${refusals[@]}"; do
                log_warning "'-y' would REFUSE before any commit: $r"
            done
            echo ""
            echo "No changes written."
            return "$(manifest_preview_exit_code)"
        fi
        if [[ "$lock_mode" != "held" ]]; then
            local replay_command="manifest ship fleet manager"
            [[ "$bump_requested" == "true" ]] && replay_command="$replay_command $increment_type"
            [[ "$local_only" == "true" ]] && replay_command="$replay_command --local"
            manifest_execution_footer "$replay_command -y"
        fi
        _MANIFEST_CLI_FLEET_ROOT_OUTCOME="manager plan shown above"
        return "$(manifest_preview_exit_code)"
    fi

    # ---- apply --------------------------------------------------------------
    if [[ ${#refusals[@]} -gt 0 ]]; then
        _MANIFEST_CLI_FLEET_ROOT_OUTCOME="FAILED: manager refused before writing"
        local r
        for r in "${refusals[@]}"; do
            log_error "Fleet manager REFUSED: $r"
        done
        log_error "Nothing was written."
        return 1
    fi
    if [[ "$will_commit" != "true" && "$will_push" != "true" ]]; then
        echo ""
        echo "Fleet root: nothing to commit or push."
        _MANIFEST_CLI_FLEET_ROOT_OUTCOME="nothing to commit or push"
        [[ -n "$push_note" ]] && echo "  ($push_note)"
        _fleet_root_report_uncarried "$root" "$gitignore_decision"
        return 0
    fi

    # Single-flight with `ship fleet`, whose tail step writes the same root.
    if [[ "$lock_mode" != "held" ]]; then
        local fleet_lock
        fleet_lock="$(_fleet_lock_dir_path)"
        if ! _fleet_lock_acquire "$fleet_lock"; then
            return 1
        fi
        trap '_fleet_lock_release "${fleet_lock:-}"' RETURN
        trap '_fleet_lock_release "${fleet_lock:-}"; trap - INT; kill -INT $$' INT
        trap '_fleet_lock_release "${fleet_lock:-}"; trap - TERM; kill -TERM $$' TERM
        trap '_fleet_lock_release "${fleet_lock:-}"; trap - HUP; kill -HUP $$' HUP
    fi

    _MANIFEST_CLI_FLEET_ROOT_OUTCOME="FAILED: manager did not complete"

    echo ""
    echo "Fleet manager"
    _fleet_root_ensure_repo "$root" || return 1
    case "$gitignore_decision" in
        create)          echo "  - fleet root: wrote the allowlist .gitignore" ;;
        empty-overwrite) echo "  - fleet root: replaced the empty .gitignore with the allowlist" ;;
    esac
    if [[ -n "$pending" ]]; then
        # Already on disk; nothing to write — it is committed as it stands.
        echo "  - fleet root: landing the pending fleet version $pending (stamped on disk, not committed)"
    elif [[ -n "$next" ]]; then
        _fleet_root_write_version_file "$root" "$version_name" "$next" || return 1
        echo "  - fleet root: stamped fleet version ${current:-(unset)} → $next ($version_name)"
    fi
    if [[ "$will_commit" == "true" ]]; then
        local commit_rc=0
        _fleet_root_commit_coordination "$root" "$message" || commit_rc=$?
        case "$commit_rc" in
            0) echo "  - fleet root: committed $(_fleet_join_capped "${to_commit[@]}")" ;;
            3) echo "  - fleet root: nothing to commit after staging (already current)" ;;
            *) return 1 ;;
        esac
    fi
    if [[ "$will_push" == "true" ]]; then
        if ! _fleet_root_push "$root" "$local_only"; then
            log_error "Fleet manager: push failed; the commit is local. Re-run 'manifest ship fleet manager -y' to retry the push."
            return 1
        fi
    elif [[ -n "$push_note" ]]; then
        echo "  - fleet root: $push_note"
    fi
    # Decided afresh: the .gitignore this run wrote is the one on disk now.
    _fleet_root_report_uncarried "$root"
    echo "✅ Fleet manager complete."
    _MANIFEST_CLI_FLEET_ROOT_OUTCOME="manager complete ($push_note)"
    [[ "$will_push" == "true" ]] && _MANIFEST_CLI_FLEET_ROOT_OUTCOME="manager complete (pushed $branch)"
    return 0
}

fleet_ship() {
    local execution_mode="preview"
    local local_only=false
    local remaining_args=()
    if ! manifest_execution_parse execution_mode local_only remaining_args "$@"; then
        return 1
    fi
    set -- "${remaining_args[@]}"

    local increment_type="patch"
    local run_prep=true
    local force_bump=false
    local any_failures=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            patch|minor|major|revision)
                increment_type="$1"
                shift
                ;;
            --require-clean)
                run_prep=false
                shift
                ;;
            --force-bump)
                force_bump=true
                shift
                ;;
            --safe|--force|--no-delete-branch|--draft)
                log_error "$1 belongs under 'manifest pr fleet ...', not 'manifest ship fleet'."
                return 1
                ;;
            --method)
                log_error "--method belongs under 'manifest pr fleet queue', not 'manifest ship fleet'."
                return 1
                ;;
            --help)
                cat << 'EOF'
Usage: manifest ship fleet [patch|minor|major|revision] [-y|--yes] [--dry-run] [--local] [options]

Options:
  --dry-run                 Explicit preview; no writes, commits, tags, pushes, or PRs
  -y, --yes                 Apply the fleet release plan
  --local                   With -y, apply local release prep only
  --require-clean           Require every member tree to be clean before apply
  --force-bump              Ship every release-eligible member even with no changes
                            since its tag (forward-only; honors pr-gated/disabled)

Flow:
  default: preview release plan + workspace policy gate verdict
  -y:      ship releaseable services, then commit and push the fleet manager
           (refuses if the policy gate fails)
  PR work: manifest pr fleet ...

Fleet membership and release-eligibility are determined by manifest.fleet.config.yaml.
EOF
                return 0
                ;;
            *)
                log_error "Unknown option for 'manifest ship fleet': $1"
                return 1
                ;;
        esac
    done

    if ! _fleet_require_initialized "ship"; then
        return 1
    fi

    if [[ "$execution_mode" == "preview" ]]; then
        _fleet_scope_block
        _fleet_ship_plan "$increment_type" "$local_only" "$force_bump"
        if ! _fleet_ship_nothing_to_do; then
            echo "Would record member commits in manifest.fleet.snapshot.json for fleet revert."
            if [[ "${MANIFEST_CLI_FLEET_PLAN_RELEASEABLE_COUNT:-0}" -gt 0 ]] ||
               _manifest_fleet_snapshot_needed "${MANIFEST_CLI_FLEET_ROOT:-$PWD}"; then
                _MANIFEST_CLI_FLEET_SNAPSHOT_PLANNED=1 _fleet_root_release "$increment_type" "preview" "$local_only" "${MANIFEST_CLI_FLEET_PLAN_RELEASEABLE_COUNT:-0}"
            else
                _fleet_root_release "$increment_type" "preview" "$local_only" "${MANIFEST_CLI_FLEET_PLAN_RELEASEABLE_COUNT:-0}"
            fi
        else
            _fleet_root_release "$increment_type" "preview" "$local_only" "${MANIFEST_CLI_FLEET_PLAN_RELEASEABLE_COUNT:-0}"
        fi
        # The apply path refuses on the workspace policy gate, so an honest
        # preview must not recommend -y without consulting it.
        _fleet_preview_workspace_policy
        # Apply also binds each member's ship to origin CI's verdict (§9.27(a)).
        # Announce only — preview makes zero gh calls; the query runs per member
        # during apply.
        _fleet_preview_ci_verdict
        # Stash the fingerprint the user is reading so a later apply can warn if
        # the fleet plan drifted between this preview and that apply.
        manifest_plan_fingerprint_persist "ship-fleet" "${MANIFEST_CLI_FLEET_PLAN_FINGERPRINT:-}" "${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
        local replay_command="manifest ship fleet $increment_type"
        [[ "$local_only" == "true" ]] && replay_command="$replay_command --local"
        if [[ "${_MANIFEST_CLI_FLEET_PREVIEW_GATE_VERDICT:-absent}" == "failed" ]]; then
            echo ""
            echo "No changes written. The workspace policy gate failed, so '$replay_command -y' would refuse before any mutation."
            echo "Fix the gate findings, then re-run:"
            echo "  $replay_command -y"
        else
            manifest_execution_footer "$replay_command -y"
        fi
        # Preview-without-consent exit code: 0 by default, or the distinct code
        # when preview.exit_code=distinct (CLI tracker §2.2).
        return "$(manifest_preview_exit_code)"
    fi

    echo "Starting fleet ship workflow ($increment_type)"
    _fleet_scope_block
    _fleet_ship_plan "$increment_type" "$local_only" "$force_bump"
    # Warn (never block) if the fleet plan drifted since the preview.
    manifest_plan_fingerprint_warn_on_drift "ship-fleet" "${MANIFEST_CLI_FLEET_PLAN_FINGERPRINT:-}" "${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    echo ""

    # Nothing can happen — no member will release and the root cannot release
    # either — so say so and stop (§83). This used to run the workspace policy
    # gate (minutes, with image pulls) and every pre-flight for a run that then
    # did nothing, and closed with the same line as a full release.
    # PR-gated members are refused before anything else is decided (§1.1), and
    # BEFORE the nothing-to-do stop below: a pr-gated member WITH changes is
    # neither releaseable nor skipped in the plan's count, so the stop would
    # otherwise call it "no changes" and exit 0 — a false headline over a
    # refusal that exits 1 with its replay line (found by the pre-commit
    # steward review). Read-only, so running it first costs nothing.
    if ! _fleet_preflight_no_pr_gated; then
        return 1
    fi

    if _fleet_ship_nothing_to_do; then
        if [[ "${MANIFEST_CLI_FLEET_VERSIONING:-none}" == "none" ]]; then
            echo "Nothing to release: no member has changes since its tag, and fleet.versioning is none, so the root never stamps."
        else
            echo "Nothing to release: no member has changes since its tag, and the fleet root is level with its upstream."
        fi
        echo "(--force-bump includes at-tag members.)"
        # The one place a fleet ship stopped before any root surface could say
        # what the root is leaving behind.
        _fleet_root_report_uncarried "${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
        # The per-member skip lines the apply loop would have printed, so the
        # apply's contract ("<member>: skipped (<reason>)") holds whether or not
        # the loop runs. Counted here, not taken from the plan: the plan keeps
        # pr-gated members out of its skipped figure.
        local skip_service skip_path skip_reason skipped_here=0
        for skip_service in $MANIFEST_CLI_FLEET_SERVICES; do
            skip_path=$(get_fleet_service_property "$skip_service" "path")
            if ! skip_reason=$(_fleet_service_release_reason "$skip_service" "$skip_path" "$force_bump"); then
                echo "  - $skip_service: skipped ($skip_reason)"
                skipped_here=$((skipped_here + 1))
            fi
        done
        _fleet_ship_closing_block 0 "$skipped_here" "" "nothing to do (no member released; nothing for the root to release)" ok
        return 0
    fi

    _manifest_fleet_snapshot_destination "${MANIFEST_CLI_FLEET_ROOT:-$PWD}" || return 1

    # One run log for the fleet process (§83). Each member's ship opens its own
    # inside its subshell; this one holds what happens BETWEEN members — the
    # workspace policy gate above all, whose output has nowhere else to go.
    local fleet_log_cmd="manifest ship fleet $increment_type"
    [[ "$local_only" == "true" ]] && fleet_log_cmd="$fleet_log_cmd --local"
    # Called directly, not inside $( ): the opener EXPORTS the log path, and a
    # command substitution would keep that export in its own subshell.
    manifest_ship_log_begin "$fleet_log_cmd" >/dev/null 2>&1 || true
    if [[ -n "${MANIFEST_CLI_SHIP_LOG_FILE:-}" ]]; then
        echo "   run log: $MANIFEST_CLI_SHIP_LOG_FILE"
    fi

    if ! _fleet_preflight_workspace_policy; then
        return 1
    fi

    if ! _fleet_preflight_git_writability "$force_bump"; then
        return 1
    fi

    if ! _fleet_preflight_on_default_branch "$force_bump"; then
        return 1
    fi

    # An unfinished member release that cannot be finished would stop the fleet
    # at that member, with earlier members already released. Refuse here, before
    # the first member is touched: --local cannot finish anything (finishing is
    # a push), and a member's own preconditions (clean tree, on a branch, tag in
    # its history) are read with the same probe its finish uses.
    # --force-bump leaves unfinished releases and bumps, so it skips this.
    if [[ "$force_bump" != "true" ]]; then
        local uf_service uf_path uf_info uf_reason uf_blocked=0
        for uf_service in $MANIFEST_CLI_FLEET_SERVICES; do
            uf_path=$(get_fleet_service_property "$uf_service" "path")
            _fleet_service_static_release_reason "$uf_service" "$uf_path" >/dev/null || continue
            uf_info="$(_fleet_service_unfinished "$uf_path")" || continue
            if [[ "$local_only" == "true" ]]; then
                log_error "  - $uf_service: v${uf_info%%|*} is an unfinished release; --local cannot finish it."
                uf_blocked=1
            elif ! uf_reason="$(_fleet_service_finish_block_reason "$uf_path" "$uf_info")"; then
                log_error "  - $uf_service: v${uf_info%%|*} is an unfinished release and cannot be finished from its current state ($uf_reason)."
                uf_blocked=1
            fi
        done
        if [[ "$uf_blocked" -eq 1 ]]; then
            if [[ "$local_only" == "true" ]]; then
                log_error "No member was touched. Finish them first (manifest ship fleet $increment_type -y), or add --force-bump to leave them."
            else
                log_error "No member was touched. Fix each member named above (commit or stash its changes, or check out its release branch), or add --force-bump to leave them."
            fi
            return 1
        fi
    fi

    # Single-flight: only one fleet ship may apply in this workspace at a time.
    # Acquired only on the apply path (preview returned above) and only after
    # the read-only pre-flights pass.
    local fleet_lock status_dir=""
    local -a fleet_member_locks=()
    local -A fleet_member_keys=()
    fleet_lock="$(_fleet_lock_dir_path)"
    if ! _fleet_lock_acquire "$fleet_lock"; then
        return 1
    fi
    # Release the lock and clean scratch on ANY exit from this function. RETURN
    # is function-scoped (functrace is off) so it never clobbers the CLI's
    # top-level traps. INT/TERM additionally re-raise so Ctrl-C still terminates
    # with the correct status. This also fixes a pre-existing status_dir leak on
    # signal.
    trap '_fleet_ship_release_locks "$fleet_lock" "$status_dir" "${fleet_member_locks[@]}"' RETURN
    trap '_fleet_ship_release_locks "$fleet_lock" "$status_dir" "${fleet_member_locks[@]}"; trap - INT; kill -INT $$' INT
    trap '_fleet_ship_release_locks "$fleet_lock" "$status_dir" "${fleet_member_locks[@]}"; trap - TERM; kill -TERM $$' TERM
    # SIGHUP = the controlling terminal/tab was closed (the common IDE "interrupt").
    # Without this the lock would leak until the next ship's stale-reclaim; release
    # it promptly here too. See CLI tracker §8.x (interrupted-ship robustness).
    trap '_fleet_ship_release_locks "$fleet_lock" "$status_dir" "${fleet_member_locks[@]}"; trap - HUP; kill -HUP $$' HUP

    _fleet_ship_lock_members fleet_member_locks fleet_member_keys || return 1

    # Repair a missing origin only after every possible release target is locked.
    if [[ "$local_only" != "true" ]] && ! _fleet_preflight_no_empty_remote "$force_bump"; then
        return 1
    fi

    if [ "$run_prep" != "true" ]; then
        echo "⏭️  Requiring clean member trees (--require-clean)."
        for service in $MANIFEST_CLI_FLEET_SERVICES; do
            local path
            path=$(get_fleet_service_property "$service" "path")
            if [ ! -d "$path/.git" ]; then
                continue
            fi
            if [ -n "$(git -C "$path" status --porcelain 2>/dev/null)" ]; then
                echo "  - $service: ❌ has uncommitted changes; cannot use --require-clean"
                any_failures=1
            fi
        done
        if [ "$any_failures" -eq 1 ]; then
            log_error "Cannot continue fleet ship --require-clean with dirty repositories."
            return 1
        fi
    fi

    echo "Step 1/1: Shipping releaseable services directly..."

    local -a member_list=()
    # shellcheck disable=SC2206
    member_list=( $MANIFEST_CLI_FLEET_SERVICES )

    status_dir=$(mktemp -d "${TMPDIR:-/tmp}/manifest-fleet-status.XXXXXX") || {
        log_error "Could not create fleet status scratch directory."
        return 1
    }

    local -a completed=() not_started=() skipped=()
    local failed_service="" failed_path="" failed_status_file=""
    local service path reason status_file idx=0 rc=0 rem rem_path rem_reason rem_idx

    for service in "${member_list[@]}"; do
        idx=$((idx + 1))
        rc=0
        path=$(get_fleet_service_property "$service" "path")
        if ! reason=$(_fleet_service_release_reason "$service" "$path" "$force_bump"); then
            echo "  - $service: skipped ($reason)"
            skipped+=("$service|$path|$reason")
            continue
        fi
        local member_unfinished=""
        if [[ "$force_bump" == "true" ]]; then
            echo "  - $service: force-bumping $increment_type"
        elif member_unfinished="$(_fleet_service_unfinished "$path")"; then
            echo "  - $service: finishing v${member_unfinished%%|*} (no bump)"
        else
            echo "  - $service: shipping $increment_type"
        fi
        status_file="$status_dir/${service}.status"

        # Fleet's -y is the apply consent; suppress the per-member confirmation
        # prompt that manifest_ship_repo would otherwise trigger. The status
        # file lets the fleet aggregator classify per-member outcomes without
        # parsing the child's stdout.
        (
            cd "$path" || exit 1
            export MANIFEST_CLI_PROJECT_ROOT="$PWD"
            export MANIFEST_CLI_SHIP_STATUS_FILE="$status_file"
            # Tag this member's apply-event audit record (§5.8) as fleet-sourced
            # so per-member applies are distinguishable from a direct ship repo.
            export MANIFEST_CLI_AUDIT_SOURCE="cli-fleet"

            # The fleet command loaded configuration at the coordination root.
            # Resolve the member's own layered config before delegating so its
            # release gate and other repo-scoped policy override that baseline.
            # This runs inside the per-member subshell, so one member's values
            # cannot leak into the next. Genuine process-start env overrides are
            # re-applied by load_configuration as the highest-precedence layer.
            if ! load_configuration "$MANIFEST_CLI_PROJECT_ROOT"; then
                log_error "Could not load configuration for fleet member: $service ($path)"
                if declare -F _emit_ship_status_file >/dev/null 2>&1; then
                    _emit_ship_status_file \
                        result failed \
                        failure_step config_load \
                        push_status not_attempted \
                        homebrew_status not_applicable \
                        version "$(tr -d '[:space:]' < VERSION 2>/dev/null || echo unknown)" \
                        tag none
                fi
                exit 1
            fi

            # Fleet -y is the consent authority for this delegated apply. Set it
            # after config resolution so member config cannot revoke that consent,
            # and fleet consent cannot authorize incidental config migration.
            export MANIFEST_CLI_AUTO_CONFIRM=1
            # The apply-target gate reads MANIFEST_CLI_AUTO_CONFIRM only through
            # manifest-config.sh's PROCESS-START snapshot (TRACKER §46), and the
            # line above is an in-process export made long after that snapshot --
            # so on its own it authorizes nothing, and every member on a detached
            # HEAD or without an origin was refused. This flag is the delegation
            # record the gate accepts instead: a name that is NOT a mapped config
            # key, so no repo's committed manifest.config.yaml can forge it. See
            # _manifest_repo_scope_auto_confirm_authorized (manifest-shared-utils.sh).
            # Deliberately narrower than the line above: the global-config safety
            # gate never consults it, which is what "fleet consent cannot authorize
            # incidental config migration" above actually requires.
            export _MANIFEST_CLI_DELEGATED_APPLY_CONSENT=1
            export MANIFEST_CLI_REPO_LOCK_HELD="${fleet_member_keys[$service]:-}"
            # Forced members must carry --force-bump into the per-member ship, or
            # the repo-level gate (Commit 1) would re-skip a clean, at-tag member.
            member_ship_args=("$increment_type" "-y")
            [[ "$local_only" == "true" ]] && member_ship_args+=("--local")
            [[ "$force_bump" == "true" ]] && member_ship_args+=("--force-bump")
            manifest_ship_repo "${member_ship_args[@]}"
        ) || rc=$?
        # `|| rc=$?`, not a bare `rc=$?` on the next line (§83): the CLI runs
        # under errexit, and a member subshell exiting non-zero is a failing
        # simple command — the process died HERE, before this line, so the
        # recovery report below never ran for a mid-loop failure and the fleet
        # exited with the member's status and no word about the rest. The tests
        # for that report pre-populated its arrays, so nothing noticed.
        if [[ $rc -ne 0 ]]; then
            failed_service="$service"
            failed_path="$path"
            failed_status_file="$status_file"
            for ((rem_idx=idx; rem_idx<${#member_list[@]}; rem_idx++)); do
                rem="${member_list[$rem_idx]}"
                rem_path=$(get_fleet_service_property "$rem" "path")
                if rem_reason=$(_fleet_service_release_reason "$rem" "$rem_path" "$force_bump"); then
                    not_started+=("$rem|$rem_path")
                else
                    skipped+=("$rem|$rem_path|$rem_reason")
                fi
            done
            break
        fi
        completed+=("$service|$path|$status_file")
    done

    if [[ -n "$failed_service" ]]; then
        _fleet_emit_recovery_report \
            "$failed_service" "$failed_path" "$failed_status_file" \
            "$increment_type" "$local_only"
        rm -rf "$status_dir" 2>/dev/null
        log_error "Fleet ship aborted at $failed_service. See classification above before retrying."
        _fleet_ship_closing_block "${#completed[@]}" "${#skipped[@]}" "$failed_service" "not attempted (the ship stopped at $failed_service)" failed
        manifest_ship_log_end "failed" "member:$failed_service"
        # Exit 2 = PARTIAL: releases already applied before the failure. Exit 1
        # keeps meaning "nothing was released" (§83, COMMAND_REFERENCE exit codes).
        if [[ ${#completed[@]} -gt 0 ]]; then
            return 2
        fi
        return 1
    fi

    rm -rf "$status_dir" 2>/dev/null

    # Fleet-level version bump + commit at the coordination root (members done).
    # A failure here does not undo anything — member releases have already
    # applied — but it is no longer a warning buried on stderr under a green
    # closing line: the closing block names it and the exit code is 2 (§83).
    local root_rc=0
    if _manifest_fleet_snapshot_write "${MANIFEST_CLI_FLEET_ROOT:-$PWD}"; then
        _fleet_root_release "$increment_type" "apply" "$local_only" "${#completed[@]}" || root_rc=$?
    else
        root_rc=1
        _MANIFEST_CLI_FLEET_ROOT_OUTCOME="FAILED: could not record fleet snapshot"
    fi
    if [[ "$root_rc" -ne 0 ]]; then
        log_warning "Fleet manager did not complete. See the root outcome below."
    fi

    # Topics grooming is post-release metadata; with nothing released there is
    # nothing to groom, and it used to make its GitHub calls anyway.
    if [[ ${#completed[@]} -gt 0 ]]; then
        _fleet_ship_topics_pass "$local_only"
    fi

    if [[ "$root_rc" -ne 0 ]]; then
        local root_status=failed_root root_exit=1
        if [[ ${#completed[@]} -gt 0 ]]; then
            root_status=partial
            root_exit=2
        fi
        _fleet_ship_closing_block "${#completed[@]}" "${#skipped[@]}" "" "${_MANIFEST_CLI_FLEET_ROOT_OUTCOME:-FAILED (see above)}" "$root_status"
        manifest_ship_log_end "failed" "fleet_root"
        return "$root_exit"
    fi
    _fleet_ship_closing_block "${#completed[@]}" "${#skipped[@]}" "" "${_MANIFEST_CLI_FLEET_ROOT_OUTCOME:-no release}" ok
    manifest_ship_log_end "completed"
    return 0
}

# Nothing can happen on this apply: no member is releaseable (the plan said so)
# and the manager has nothing to commit or push. Read-only; decides the early
# exit before running the workspace policy gate.
_fleet_ship_nothing_to_do() {
    [[ "${MANIFEST_CLI_FLEET_PLAN_RELEASEABLE_COUNT:-0}" -eq 0 ]] || return 1
    ! _fleet_manager_has_work
}

# Read-only counterpart of the manager plan, used only for the no-op shortcut.
# Include invalid staged content so the manager can refuse it instead of a
# successful "nothing to do" hiding it.
_fleet_manager_has_work() {
    local root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    _fleet_dir_is_own_git_repo "$root" || return 0
    _fleet_gitignore_decision_writes "$(_fleet_gitignore_decision "$root")" && return 0
    [[ -n "$(git -C "$root" diff --cached --name-only)" ]] && return 0
    # The plan's own predictor, so "nothing to do" here and "nothing to commit"
    # there are one answer. A write decision already returned above, so the
    # .gitignore on disk is the one the apply would stage against.
    [[ -n "$(_fleet_root_pending_paths "$root" current)" ]] && return 0
    _fleet_root_has_unpushed_commits "$root" && return 0
    if git -C "$root" remote get-url origin >/dev/null 2>&1 \
        && git -C "$root" rev-parse --verify HEAD >/dev/null 2>&1 \
        && ! git -C "$root" rev-parse --verify '@{u}' >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# The one closing block every fleet apply ends on (§83). It used to be the same
# green line whether the fleet released, nothing happened, or the root commit
# failed — and the failure was a warning on stderr, so stdout alone could not
# tell them apart.
#   $1 released  $2 skipped  $3 failed member ("" when none)  $4 root outcome
#   $5 status: ok | partial | failed | failed_root
_fleet_ship_closing_block() {
    # Not `skipped`/`failed`: those names are arrays in the apply function above,
    # and shellcheck (SC2178/SC2128) reads a same-named scalar as a mistake.
    local released="$1" skipped_count="$2" failed_member="$3" root_outcome="$4" status="$5"
    echo ""
    case "$status" in
        ok)      echo "✅ Fleet ship workflow complete." ;;
        partial) echo "⚠️  Fleet ship workflow finished with a failure at the fleet root (exit 2: member releases already applied)." ;;
        failed_root) echo "❌ Fleet ship workflow failed at the fleet root (exit 1: no member released)." ;;
        failed)  echo "❌ Fleet ship workflow stopped at $failed_member." ;;
    esac
    local members="   members: $released released · $skipped_count skipped"
    [[ -n "$failed_member" ]] && members="$members · 1 failed ($failed_member)"
    echo "$members"
    echo "   fleet root: $root_outcome"
}

# -----------------------------------------------------------------------------
# Function: _fleet_ship_topics_pass
# -----------------------------------------------------------------------------
# §9.1: with topics enabled (yaml key or env override), groom GitHub topics at
# the end of a completed fleet ship — quiet: one line when something changed
# or failed, nothing otherwise. Skipped for --local ships (no remote writes
# were consented to). Post-release metadata grooming never fails a completed
# ship; an invalid topics.from_name still logs loud via the mode probe.
#
# ARGUMENTS:
#   $1 - local_only flag from the ship ("true" = skip)
# -----------------------------------------------------------------------------
_fleet_ship_topics_pass() {
    local local_only="${1:-false}"
    [[ "$local_only" == "true" ]] && return 0

    local topics_root topics_config
    topics_root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    topics_config=$(_fleet_resolve_config "$topics_root" 2>/dev/null) || topics_config=""
    [[ -n "$topics_config" ]] || return 0

    manifest_fleet_topics_run "$topics_root" "$topics_config" "false" "true" || true
    return 0
}

# =============================================================================
# COMMAND: validate fleet
# =============================================================================

# -----------------------------------------------------------------------------
# Function: fleet_validate
# -----------------------------------------------------------------------------
# Validates fleet configuration and reports issues.
#
# EXAMPLE:
#   manifest validate fleet
# -----------------------------------------------------------------------------
fleet_validate() {
    if [[ "${1:-}" == "help" || "${1:-}" == "--help" ]]; then
        _render_help \
            "manifest validate fleet" \
            "Validate fleet configuration and service paths."
        return 0
    fi
    if [[ "${1:-}" == -* ]]; then
        _render_help_error "Unknown option: $1" "manifest validate fleet"
        return 1
    fi

    if ! _fleet_require_initialized "validate"; then
        return 1
    fi

    echo ""
    echo "Validating fleet: $MANIFEST_CLI_FLEET_NAME"
    echo ""

    local validate_rc=0
    validate_fleet_config || validate_rc=$?

    # What the coordination root holds and does not carry (TRACKER §134(a)).
    # A report, never a failure: a root with a deliberate stray file is valid.
    local root="${MANIFEST_CLI_FLEET_ROOT:-$PWD}"
    if _fleet_dir_is_own_git_repo "$root"; then
        local uncarried
        uncarried="$(_fleet_root_report_uncarried "$root")"
        if [[ -n "$uncarried" ]]; then
            echo ""
            echo "Coordination root"
            printf '%s\n' "$uncarried"
        fi
    fi
    return "$validate_rc"
}

# =============================================================================
# COMMAND: add fleet
# =============================================================================

# -----------------------------------------------------------------------------
# Function: fleet_add
# -----------------------------------------------------------------------------
# Adds a service to the fleet.
#
# ARGUMENTS:
#   $1 - Path or URL to add
#   --name NAME      Service name (auto-detected if not provided)
#
# EXAMPLE:
#   manifest add fleet ./new-service
#   manifest add fleet git@github.com:org/repo.git --name my-service
# -----------------------------------------------------------------------------
fleet_add() {
    local path_or_url=""
    local service_name=""
    local dry_run=true
    local execution_mode="preview"
    local _local_only=false
    local remaining_args=()

    if ! manifest_execution_parse execution_mode _local_only remaining_args "$@"; then
        return 1
    fi
    [[ "$execution_mode" == "apply" ]] && dry_run=false
    set -- "${remaining_args[@]}"

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --name)
                if [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
                    log_error "--name requires a value"
                    return 1
                fi
                service_name="$2"; shift 2 ;;
            --help|help)
                _render_help \
                    "manifest add fleet <path-or-url> [-y|--yes] [--dry-run] [--name NAME]" \
                    "Add a local path or remote URL to fleet membership."
                return 0
                ;;
            *)
                if [[ -z "$path_or_url" ]]; then
                    path_or_url="$1"
                fi
                shift
                ;;
        esac
    done

    if [[ -z "$path_or_url" ]]; then
        log_error "Usage: manifest add fleet <path-or-url> [--name NAME]"
        return 1
    fi

    local existing_config
    existing_config=$(_fleet_resolve_config "$(pwd)")
    if [[ "$MANIFEST_CLI_FLEET_ACTIVE" != "true" && -f "$existing_config" ]]; then
        load_fleet_config "$(pwd)" || return 1
    fi
    MANIFEST_CLI_FLEET_ROOT="${MANIFEST_CLI_FLEET_ROOT:-$(pwd)}"
    MANIFEST_CLI_FLEET_NAME="${MANIFEST_CLI_FLEET_NAME:-$(basename "$MANIFEST_CLI_FLEET_ROOT")}"

    # Determine if it's a path or URL
    local is_url=false
    if [[ "$path_or_url" == git@* ]] || [[ "$path_or_url" == https://* ]] || [[ "$path_or_url" == http://* ]]; then
        is_url=true
        # §45: this argument lands in manifest.fleet.config.yaml, which is on the
        # fleet allowlist and staged by name on a root release — so a credential
        # in it is committed and pushed. Strip it once, HERE, before the value is
        # printed or stored: the stripped URL is still clone-able and git's
        # credential helper supplies the secret. Announced rather than silent,
        # because the user typed the credential and needs to know it was not kept.
        if manifest_url_has_credentials "$path_or_url"; then
            path_or_url="$(manifest_url_strip_credentials "$path_or_url")"
            log_warning "Removed the embedded credential from the URL before recording it."
            echo "        manifest.fleet.config.yaml is committed and pushed, and a credential"
            echo "        pushed to a remote cannot be recovered. The URL is stored as:"
            echo "          $path_or_url"
            echo "        Git will resolve authentication through your credential helper."
            echo ""
        fi
    fi

    echo ""
    echo "Adding service to fleet: $MANIFEST_CLI_FLEET_NAME"
    echo ""

    if [[ "$is_url" == "true" ]]; then
        echo "Type: Remote URL"
        echo "URL:  $path_or_url"

        # Auto-detect name from URL
        if [[ -z "$service_name" ]]; then
            service_name=$(basename "$path_or_url" .git | tr '[:upper:]' '[:lower:]' | tr '_' '-')
        fi
    else
        echo "Type: Local path"
        echo "Path: $path_or_url"

        local add_root add_path="$path_or_url" add_probe add_rest=""
        add_root="$(cd "$MANIFEST_CLI_FLEET_ROOT" && pwd -P)" || return 1
        [[ "$add_path" == /* ]] || add_path="$add_root/${add_path#./}"
        # The fleet root is physical (pwd -P). Resolve the folders above the
        # member the same way, through the closest one that exists, so a path
        # typed through a symlink still yields a path relative to the root
        # below. The member's own name is kept as typed.
        add_probe="${add_path%/}"
        add_rest="/${add_probe##*/}"
        add_probe="${add_probe%/*}"
        add_probe="${add_probe:-/}"
        # A last component of . or .. names a folder, not a member: resolve it.
        case "$add_rest" in /.|/..) add_probe="${add_path%/}"; add_rest="" ;; esac
        while [[ ! -d "$add_probe" && "$add_probe" == */* ]]; do
            add_rest="/${add_probe##*/}$add_rest"
            add_probe="${add_probe%/*}"
            add_probe="${add_probe:-/}"
        done
        if [[ -d "$add_probe" ]]; then
            add_path="$(cd "$add_probe" && pwd -P)" || return 1
            add_path="${add_path%/}$add_rest"
        fi
        if [[ "$add_path" != "$add_root"/* ]]; then
            log_error "'$path_or_url' is not inside the fleet root '$add_root'. A member's path must be inside it."
            return 1
        fi
        _fleet_assert_direct_member "$add_root" "$add_path" || return 1

        # Auto-detect name
        if [[ -z "$service_name" ]]; then
            service_name=$(_extract_service_name "$add_path" "$add_root")
        fi
    fi

    echo ""
    echo "Service name: $service_name"
    echo ""

    # Sanitize service name for safe YAML key (alphanumeric + hyphens only)
    local safe_name
    safe_name=$(echo "$service_name" | tr '[:upper:]' '[:lower:]' | tr '_ ' '--' | \
                sed 's/[^a-z0-9-]//g; s/--*/-/g; s/^-//; s/-$//')
    if [[ -z "$safe_name" ]]; then
        log_error "Service name '$service_name' contains no valid characters"
        return 1
    fi

    # Build YAML snippet (escape embedded quotes in values)
    local yaml_content=""
    yaml_content+="  $safe_name:"$'\n'
    if [[ "$is_url" == "true" ]]; then
        # Defence in depth behind the strip above: a future edit that reaches
        # this builder by another route refuses rather than writes (§45).
        manifest_assert_no_embedded_credential "$path_or_url" "manifest.fleet.config.yaml" || return 1
        yaml_content+="    url: \"${path_or_url//\"/\\\"}\""$'\n'
        yaml_content+="    path: \"./$safe_name\""$'\n'
    else
        local rel_path="${add_path#"$add_root"/}"
        yaml_content+="    path: \"./${rel_path//\"/\\\"}\""$'\n'
    fi

    local config_file
    config_file=$(_fleet_resolve_config)

    if [[ "$dry_run" == "true" ]]; then
        echo "Dry run - manifest add fleet"
        if [[ -f "$config_file" ]]; then
            echo "Would update: $config_file"
        else
            echo "No manifest.fleet.config.yaml found."
            echo "Would print manual YAML only."
        fi
        echo ""
        echo "Would add under services:"
        echo ""
        echo "$yaml_content"
        echo ""
        manifest_execution_footer "manifest add fleet $path_or_url -y"
        return 0
    fi

    manifest_execution_apply_header
    if [[ -f "$config_file" ]]; then
        if append_services_to_manifest "$config_file" "$yaml_content"; then
            echo "✓ Added '$service_name' to $config_file"
        else
            log_error "Failed to update $config_file"
            echo ""
            echo "Add the following to manifest.fleet.config.yaml under 'services:' manually:"
            echo ""
            echo "$yaml_content"
            return 1
        fi
    else
        echo "No manifest.fleet.config.yaml found. Add the following under 'services:':"
        echo ""
        echo "$yaml_content"
    fi
    echo ""
}
