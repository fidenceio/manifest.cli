#!/bin/bash

# Manifest Git Changes Module
# Handles git change analysis and categorization

# Git changes module - uses MANIFEST_CLI_PROJECT_ROOT from core module
MANIFEST_CLI_GIT_CHANGES_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$MANIFEST_CLI_GIT_CHANGES_SCRIPT_DIR/manifest-doc-review.sh"

# Commits Manifest CLI writes during its own pipeline. Filter pure bookkeeping
# from generated changelogs so Manifest's release mechanics never pollute user
# docs. Auto-commit subjects are handled separately because those commits often
# contain the user's real work under a generic Manifest-generated subject.
MANIFEST_CLI_COMMIT_NOISE_SUBJECT_REGEX='^(Bump version to |Update Homebrew formula to |Update formula to |Update main CHANGELOG\.md to |Update CHANGELOG\.md to |Refresh docs and metadata for )'

_manifest_git_changes_file_list_for_commit() {
    local commit="$1"
    git show --format= --name-only "$commit" 2>/dev/null | sed '/^[[:space:]]*$/d'
}

_manifest_git_changes_files_match() {
    local files="$1"
    local pattern="$2"
    # A herestring, not `printf … | grep -q`: under the CLI's pipefail, grep -q
    # exiting at its first match kills the still-writing printf with SIGPIPE
    # and the pipeline reports 141 — a match read as no match (TRACKER §133).
    grep -Eq "$pattern" <<<"$files"
}

_manifest_git_changes_emit_once() {
    local bullet="$1"
    local seen_var="$2"
    local seen="${!seen_var:-}"

    case "
$seen
" in
        *"
$bullet
"*) return 0 ;;
    esac

    printf -- '- %s\n' "$bullet"
    printf -v "$seen_var" '%s%s\n' "$seen" "$bullet"
}

# Compact dirty-tree summary for the fleet ship plan column. Echoes an
# empty string when the work tree is clean (or only formula/manifest.rb is
# dirty — that file is touched intentionally by ship and is filtered the
# same way auto-commit detection does in manifest-orchestrator.sh). When
# dirty, echoes "Nm+Nu" where N counts modified/staged vs untracked
# entries. Always returns 0; missing or non-git paths produce empty output.
manifest_git_changes_dirty_summary() {
    local path="$1"
    [ -n "$path" ] || return 0
    [ -d "$path/.git" ] || [ -f "$path/.git" ] || return 0

    local porcelain modified untracked
    porcelain=$(git -C "$path" status --porcelain 2>/dev/null \
        | awk '$2 != "formula/manifest.rb" && NF > 0 { print }')
    [ -n "$porcelain" ] || return 0

    # grep -c exits 1 on zero matches, which would propagate through $().
    # Pipe through `|| true` so the substitution always gets a clean count.
    modified=$({ printf '%s\n' "$porcelain" | grep -cv '^??'; } 2>/dev/null || true)
    untracked=$({ printf '%s\n' "$porcelain" | grep -c '^??'; } 2>/dev/null || true)
    : "${modified:=0}" "${untracked:=0}"
    printf '%dm+%du' "$modified" "$untracked"
}

# Describe a set of changed files as changelog bullets.
#
# WHAT THIS MAY AND MAY NOT SAY (§78, neutralized 2026-09-10).
#
# A bullet here is derived from PATHS ALONE. That supports saying which area of
# a repository was touched; it cannot support saying what was accomplished. The
# table used to do the second: touching three module files emitted "Add GitHub
# Release publishing support", touching one emitted "Add smart ship preview
# summaries", and so on — frozen product claims asserted on the evidence of a
# filename. They were wrong whenever the change was something else, which is
# most of the time, and they were the single largest source of stale changelog
# text in the tool. They also reached the ship PREVIEW through
# manifest_ship_preview_summary, so a dry-run described a release that was not
# happening. All five are deleted.
#
# What remains describes only what a path can actually evidence — that
# documentation, completions, tests or the changelog were touched — and must
# stay repo-neutral: these fire on ANY repo the CLI ships, not just this one
# (RED-008). The count fallback below is the honest general case, and a release
# whose bullets are only these is telling the reader to go and write better
# ones. `docs.handoff` (§78) is the supported way to do that.
manifest_git_changes_bullets_for_files() {
    local files="$1"
    local emitted=""
    [[ -n "$files" ]] || return 0

    if _manifest_git_changes_files_match "$files" '(^|/)docs/|(^|/)README\.md$|(^|/)examples/'; then
        _manifest_git_changes_emit_once "Update documentation and examples" emitted
    fi
    if _manifest_git_changes_files_match "$files" '(^|/)completions/'; then
        _manifest_git_changes_emit_once "Update shell completions for new command options" emitted
    fi
    if _manifest_git_changes_files_match "$files" '(^|/)tests/'; then
        _manifest_git_changes_emit_once "Add regression coverage for the changed CLI workflow" emitted
    fi
    if _manifest_git_changes_files_match "$files" '^CHANGELOG\.md$'; then
        _manifest_git_changes_emit_once "Backfill and clarify release history in the root changelog" emitted
    fi
    if [[ -z "$emitted" ]]; then
        local count noun
        count="$(printf '%s\n' "$files" | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' ')"
        if [[ "$count" == "1" ]]; then
            noun="file"
        else
            noun="files"
        fi
        _manifest_git_changes_emit_once "Update ${count:-multiple} $noun before release" emitted
    fi
}

# A draft of what one file's change did, read from the commit's diff (§143(b)).
# Code: the functions or sections its hunks touched, from git's hunk headers.
# Markdown: the headings it added. Prints a comma-separated list, or nothing.
_manifest_git_changes_draft_detail() {
    local commit="$1" path="$2" names=""
    case "$path" in
        *.md|*.markdown)
            names="$(git show --format= -U0 "$commit" -- "$path" 2>/dev/null \
                | awk '/^\+#+[[:space:]]/ { sub(/^\+#+[[:space:]]+/, ""); if (length($0) > 60) $0 = substr($0, 1, 57) "..."; print }' | head -2)"
            ;;
        *)
            names="$(git show --format= -U0 "$commit" -- "$path" 2>/dev/null \
                | awk '/^@@/ { sub(/^@@[^@]*@@[[:space:]]*/, ""); if ($0 != "") print }' \
                | sed -E 's/^(function[[:space:]]+|def[[:space:]]+|func[[:space:]]+|(pub[[:space:]]+)?fn[[:space:]]+|class[[:space:]]+)?([A-Za-z_][A-Za-z0-9_.:]*).*/\3/' \
                | awk 'NF && !seen[$0]++ && $0 !~ /^[A-Z0-9_]+$/ && $0 !~ /:$/ && $0 !~ /^(load|setup|teardown|complete|while|for|case|source|export|local|if|then|else|fi|do|done|echo|return|usage|main)$/' | head -3)"
            ;;
    esac
    [[ -n "$names" ]] && printf '%s' "$names" | paste -sd ',' - | sed 's/,/, /g'
    return 0
}

# Draft changelog bullets for a commit Manifest made by sweeping up work
# (§143(b)): one bullet per file, saying whether it was added, changed,
# removed or renamed, and what in it, read from the diff. A draft: the
# documentation handoff pauses the ship so the person or agent running it can
# confirm or rewrite it. Past 12 files the rest are counted, not listed.
_manifest_git_changes_auto_commit_bullets() {
    local commit="$1"
    local status path rest verb detail n=0 more=0
    while IFS=$'\t' read -r status path rest; do
        [[ -n "$status" && -n "$path" ]] || continue
        n=$((n + 1))
        if [[ "$n" -gt 12 ]]; then more=$((more + 1)); continue; fi
        case "$status" in
            A*) verb="Add" ;;
            D*) verb="Remove" ;;
            R*) verb="Rename"; path="$path → $rest" ;;
            *)  verb="Change" ;;
        esac
        detail=""
        case "$status" in
            D*|R*) ;;
            *) detail="$(_manifest_git_changes_draft_detail "$commit" "$path")" ;;
        esac
        if [[ -n "$detail" ]]; then
            printf -- '- %s `%s` (%s)\n' "$verb" "$path" "$detail"
        else
            printf -- '- %s `%s`\n' "$verb" "$path"
        fi
    done < <(git show --format= --name-status -M "$commit" 2>/dev/null)
    if [[ "$more" -gt 0 ]]; then
        printf -- '- …and %s more file(s)\n' "$more"
    fi
    if [[ "$n" -eq 0 ]]; then
        manifest_git_changes_bullets_for_files "$(_manifest_git_changes_file_list_for_commit "$commit")"
    fi
}

# Get git changes since last tag
get_git_changes() {
    local version="$1"
    local last_tag=""
    local range=""

    # The previous release's tag. Read from HEAD, NOT HEAD~1.
    #
    # This runs BEFORE the release is tagged, so HEAD never carries the tag
    # being built and `describe HEAD` always answers "the release before this
    # one" — which is exactly the range we want.
    #
    # `HEAD~1` was wrong in one case and silently so: on a --force-bump release
    # with no commits since the last one, HEAD *is* the previous release commit
    # and *is* tagged, so HEAD~1 steps over that tag to the one before it. The
    # range then reopens the whole previous release and this release republishes
    # its bullets as its own — a false changelog, exit 0. Measured: a v2.1.0 cut
    # immediately after v2.0.0 claimed every one of v2.0.0's changes.
    last_tag=$(git describe --tags --abbrev=0 HEAD 2>/dev/null || echo "")

    if [[ -n "$last_tag" ]]; then
        log_info "Getting changes since $last_tag" >&2
        range="$last_tag..HEAD"
    else
        log_info "No previous tags found, getting all changes" >&2
    fi

    local commit subject
    while IFS= read -r commit; do
        [[ -n "$commit" ]] || continue
        subject="$(git log -1 --pretty=%s "$commit" 2>/dev/null || true)"
        [[ -n "$subject" ]] || continue

        case "$subject" in
            Auto-commit\ before\ Manifest\ process*|Auto-commit\ changes*)
                _manifest_git_changes_auto_commit_bullets "$commit"
                ;;
            *)
                if [[ "$subject" =~ $MANIFEST_CLI_COMMIT_NOISE_SUBJECT_REGEX ]]; then
                    continue
                fi
                printf -- '- %s\n' "$subject"
                ;;
        esac
    done < <(git log --reverse --format='%H' ${range:+"$range"} 2>/dev/null || true)
    manifest_doc_review_release_notes_since "$range" || true
    echo  # Add final newline
}

# Analyze raw git changes into a single-section narrative body. The output
# overwrites changes_file with `## Highlights for v<version>` followed by a
# `### Changes` section listing one bullet per surviving commit subject. When
# no bullets survive, only the highlights header is emitted; the empty-body
# fallback in _manifest_build_changelog_entry takes over from there.
analyze_changes() {
    local version="$1"
    local changes_file="$2"

    log_info "Analyzing code changes for version $version..."

    local bullets=()
    local conventional='^[a-z][a-z0-9-]*(\(.*\))?!?:[[:space:]]'

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ "$line" == "#"* ]] && continue
        [[ "$line" == "## "* ]] && continue
        local change="${line#- }"
        change="${change#"${change%%[![:space:]]*}"}"
        change="${change%"${change##*[![:space:]]}"}"
        [[ -n "$change" ]] || continue

        # Strip a single trailing period so bullets read like the
        # hand-curated gold-standard entries (no period on simple imperatives).
        change="${change%.}"

        # Capitalize a lowercase ASCII first letter so subjects coming from
        # `git log` in lowercase still render consistently. A conventional
        # subject (`fix(ship): …`, `docs: …`, `feat!: …`) keeps its type as
        # written (TRACKER §82).
        local first="${change:0:1}"
        if [[ "$first" == [a-z] && ! "$change" =~ $conventional ]]; then
            change="$(printf '%s' "$first" | tr '[:lower:]' '[:upper:]')${change:1}"
        fi

        bullets+=("- $change")
    done < "$changes_file"

    {
        printf '## Highlights for v%s\n' "$version"
        if [[ "${#bullets[@]}" -gt 0 ]]; then
            printf '\n### Changes\n\n'
            printf '%s\n' "${bullets[@]}"
        fi
    } > "$changes_file"

    log_success "Change analysis completed"
    log_info "Bullets: ${#bullets[@]}"
}

# Main function for command-line usage
main() {
    case "${1:-help}" in
        "get")
            local version="${2:-}"
            if [[ -z "$version" ]]; then
                show_required_arg_error "Version" "get <version>"
            fi
            get_git_changes "$version"
            ;;
        "analyze")
            local version="${2:-}"
            local changes_file="${3:-}"
            if [[ -z "$version" || -z "$changes_file" ]]; then
                show_required_arg_error "Version and changes file" "analyze <version> <changes_file>"
            fi
            analyze_changes "$version" "$changes_file"
            ;;
        "help"|"--help")
            echo "Manifest Git Changes Module"
            echo "=========================="
            echo ""
            echo "Usage: $0 [command] [options]"
            echo ""
            echo "Commands:"
            echo "  get <version>                    - Get git changes since last tag"
            echo "  analyze <version> <file>         - Analyze and categorize changes"
            echo "  help                             - Show this help"
            echo ""
            echo "Examples:"
            echo "  $0 get 15.28.0"
            echo "  $0 analyze 15.28.0 /tmp/changes.md"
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
