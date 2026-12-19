#!/bin/bash

# Manifest Git Module
# Handles Git operations, versioning, and workflow automation

# Git module - uses MANIFEST_CLI_PROJECT_ROOT from core module
MANIFEST_CLI_GIT_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The one commit executor (§82): every `git commit` this module makes goes through it.
source "$MANIFEST_CLI_GIT_SCRIPT_DIR/manifest-git-commit.sh"
source "$MANIFEST_CLI_GIT_SCRIPT_DIR/manifest-doc-review.sh"

# Git Configuration

# Enhanced input validation functions
validate_version_selection() {
    local selection="$1"
    local max_options="$2"
    
    # Check if it's a valid number
    if ! [[ "$selection" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    
    # Check if it's within valid range
    if [ "$selection" -lt 1 ] || [ "$selection" -gt "$max_options" ]; then
        return 1
    fi
    
    return 0
}

# Accepts whatever the version arithmetic can address: a conventional name
# (major/minor/patch/revision) or a segment number. Enumerating the names here
# capped the CLI at four segments independently of the arithmetic, so the two
# could — and did — disagree about what a valid increment is.
validate_increment_type() {
    local increment_type="$1"

    # Convert to lowercase and validate
    increment_type="$(echo "$increment_type" | tr '[:upper:]' '[:lower:]')"
    manifest_version_level "$increment_type" >/dev/null 2>&1
}

manifest_git_timeout_command() {
    if [[ "$(uname -s 2>/dev/null || echo "")" == "Darwin" ]]; then
        if command -v gtimeout >/dev/null 2>&1; then
            echo "gtimeout"
            return 0
        fi
    elif command -v timeout >/dev/null 2>&1; then
        echo "timeout"
        return 0
    fi

    if command -v timeout >/dev/null 2>&1; then
        echo "timeout"
        return 0
    fi
    if command -v gtimeout >/dev/null 2>&1; then
        echo "gtimeout"
        return 0
    fi

    return 1
}

# Refuse a ref name that git would read as an option, or that is not a legal
# ref at all (TRACKER §43).
#
# Both checks are load-bearing and neither subsumes the other:
#
#   --upload-pack=<script> / --exec=<script>  git parses these as OPTIONS even
#       when they arrive in argument position, and both name a program git then
#       runs. The leading-dash test must come FIRST: `git check-ref-format`
#       would consume the leading dash as a flag to ITSELF.
#       Measured caveat, so the next reader is not misled: check-ref-format does
#       currently reject these anyway, by erroring on the unknown flag -- which
#       means a mutation test that disables only this branch still passes. That
#       rejection is incidental to git's argument parsing, not a documented
#       contract, so this explicit test stays as the principled guard. Treat the
#       two as deliberately redundant, not as one being dead code.
#
#   "main --delete"  a legal-looking value carrying a second word. Passing argv
#       already reduces this to one literal refspec that simply fails to match,
#       but check-ref-format rejects it outright and says why, which is a better
#       error than "does not match any".
#
# Not a general-purpose validator: it guards the boundary where a config-derived
# string becomes a git argument. The load-time value-validation table (§8) is
# still owed and would catch this earlier, at `config set` rather than at use.
manifest_git_assert_safe_ref_name() {
    local ref="$1"
    local label="${2:-branch}"

    if [[ -z "$ref" ]]; then
        echo "   ❌ Refusing to run git: $label is empty."
        return 1
    fi

    # MUST precede check-ref-format -- see the comment above.
    if [[ "$ref" == -* ]]; then
        echo "   ❌ Refusing to run git: $label '$ref' starts with '-', which git"
        echo "      would read as an option rather than a ref name."
        echo "      Set git.default_branch to a plain branch name (e.g. main)."
        return 1
    fi

    if ! git check-ref-format --branch "$ref" >/dev/null 2>&1; then
        echo "   ❌ Refusing to run git: $label '$ref' is not a valid ref name."
        echo "      Set git.default_branch to a plain branch name (e.g. main)."
        return 1
    fi

    return 0
}

# Shared retry function for git operations.
#
# Takes the command as ARGV, not as a string: git_retry "desc" git push a b
#
# It used to take one string and re-split it on spaces, which meant any value
# interpolated into that string could introduce additional arguments. The
# comments here said "prevent injection" and were true for SHELL injection and
# false for ARGUMENT injection -- see TRACKER §43. Callers must pass each
# argument separately and quote every expansion; the array is executed as-is.
git_retry() {
    local description="$1"
    shift
    local cmd_array=("$@")
    local timeout="${MANIFEST_CLI_GIT_TIMEOUT:-300}"  # 5 minutes default timeout
    local max_retries="${MANIFEST_CLI_GIT_RETRIES:-3}"  # 3 retries default
    local success=false
    local timeout_cmd=""

    if [[ ${#cmd_array[@]} -eq 0 ]]; then
        echo "   ❌ Error: No command provided"
        return 1
    fi

    # Validate that it's a git command
    if [[ "${cmd_array[0]}" != "git" ]]; then
        echo "   ❌ Error: Only git commands are allowed"
        return 1
    fi

    # Configure git to use SSH connection multiplexing to reduce connection overhead
    local git_ssh_command="ssh -o ControlMaster=auto -o ControlPersist=60s -o ControlPath=~/.ssh/control-%r@%h:%p"

    if ! timeout_cmd="$(manifest_git_timeout_command)"; then
        echo "   ❌ Missing timeout command. Install coreutils (gtimeout on macOS, timeout elsewhere)."
        return 1
    fi
    
    for attempt in $(seq 1 $max_retries); do
        echo "   $description (attempt $attempt/$max_retries)..."
        
        # Use GIT_SSH_COMMAND to enable connection multiplexing with safe array execution
        if "$timeout_cmd" "$timeout" env GIT_SSH_COMMAND="$git_ssh_command" "${cmd_array[@]}" 2>/dev/null; then
            echo "   ✅ $description successful"
            success=true
            break
        else
            local exit_code=$?
            if [ $exit_code -eq 124 ]; then
                echo "   ⏰ $description timed out after ${timeout}s (attempt $attempt/$max_retries)"
            else
                echo "   ❌ $description failed (attempt $attempt/$max_retries)"
            fi
            
            if [ $attempt -lt $max_retries ]; then
                echo "   🔄 Retrying in 5 seconds..."
                sleep 5
            fi
        fi
    done
    
    if [ "$success" = "false" ]; then
        echo "   ⚠️  All attempts failed for $description"
        return 1
    fi
    
    return 0
}

# Bump the repo release version.
#
# Current writer contract: VERSION is the canonical release file. Additional
# package/version files are updated only when explicitly listed in version.sync.
bump_version() {
    local increment_type="$1"
    
    # Validate input
    if [[ -z "$increment_type" ]]; then
        show_required_arg_error "increment_type" "bump_version <patch|minor|major>"
        return 1
    fi
    
    # Enhanced input validation
    if manifest_version_components_report_unusable; then
        return 1
    fi
    # Ahead of the VERSION write below: the sync runs after it (TRACKER §2(c)).
    if manifest_version_sync_report_unusable; then
        return 1
    fi
    if ! validate_increment_type "$increment_type"; then
        show_validation_error "Invalid increment type: $increment_type (must be patch, minor, major, or revision)"
        return 1
    fi
    
    # Sanitize increment type
    increment_type="$(echo "$increment_type" | tr '[:upper:]' '[:lower:]')"
    local current_version=""
    local new_version=""
    
    # Change to project root directory
    cd "$MANIFEST_CLI_PROJECT_ROOT" || {
        echo "❌ Failed to change to project root: $MANIFEST_CLI_PROJECT_ROOT"
        return 1
    }
    
    # Read current version
    if [ -f "VERSION" ]; then
        current_version=$(tr -d '\r' < VERSION)
    else
        echo "❌ No VERSION file found"
        return 1
    fi
    
    echo "📦 Bumping version..."
    echo "   Current version: $current_version"
    
    echo "   Incrementing $increment_type version"

    # The arithmetic lives in get_next_version() and ONLY there. This function
    # used to compute the new version itself, which is how the ship plan came to
    # preview one version while the VERSION file received another (see the note
    # on get_next_version). It is sourced ahead of this module by
    # manifest-core.sh; a missing definition is a load-order regression, not a
    # condition to paper over with a local fallback copy.
    if ! declare -F get_next_version >/dev/null 2>&1; then
        echo "   ❌ get_next_version is unavailable — module load order is broken"
        return 1
    fi

    # get_next_version reads ./VERSION; we are already cd'd to the project root
    # and have confirmed the file is present and non-empty above.
    new_version="$(get_next_version "$increment_type")" || return 1
    if [ -z "$new_version" ]; then
        echo "   ❌ Could not compute the next version from '$current_version'"
        return 1
    fi

    echo "   New version: $new_version"
    
    # Update VERSION file
    if [ -f "VERSION" ]; then
        echo "$new_version" > VERSION
        echo "   ✅ VERSION file updated: $new_version"
    fi

    # Mirror the new version into any opt-in version.sync targets (e.g.
    # package.json). No-op when unset. Targets resolve relative to the repo
    # root, which is the cwd here — the same as the VERSION write above.
    if declare -F manifest_version_sync_apply >/dev/null 2>&1; then
        manifest_version_sync_apply "$new_version"
    fi

    echo "✅ Version bumped to $new_version"
    return 0
}

# Emit one version.sync target per line. Mirrors the security private-files
# splitter (_manifest_security_private_env_files): accepts either a bash array
# or a comma-separated string; unset/empty means no sync (opt-in, fail-closed).
# Whitespace around each item is trimmed.
_manifest_version_sync_targets() {
    local decl
    decl="$(declare -p MANIFEST_CLI_VERSION_SYNC 2>/dev/null || true)"
    case "$decl" in
        declare\ -a*|declare\ -ax*)
            printf '%s\n' "${MANIFEST_CLI_VERSION_SYNC[@]}"
            return 0
            ;;
    esac
    local raw="${MANIFEST_CLI_VERSION_SYNC:-}"
    [ -n "$raw" ] || return 0
    # A list that cannot be read is refused, never narrowed (TRACKER §2(c)).
    # A value exported into the process never passes the YAML loader; written
    # as a YAML sequence, a bare comma split took its first line as the one
    # target (`- package.json`), which matches no file, and the sync was
    # skipped behind one "not found" warning line while the release went on.
    # Emit nothing and say why; the ship asks
    # manifest_version_sync_report_unusable before it writes anything.
    local reason=""
    if declare -F manifest_comma_list_malformed_reason >/dev/null 2>&1 \
        && reason="$(manifest_comma_list_malformed_reason "$raw")"; then
        echo "❌ version.sync cannot be read: ${reason}." >&2
        echo "   Write it as one comma-separated line, e.g. version.sync: \"package.json, app/package.json\"." >&2
        return 1
    fi
    local item
    local -a _mvs_items
    IFS=',' read -r -a _mvs_items <<< "$raw"
    for item in "${_mvs_items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [ -n "$item" ] && printf '%s\n' "$item"
    done
}

# Say why version.sync cannot be used, when the reason is the list itself.
# Returns 0, with the splitter's own diagnostic on stderr, when a configured
# version.sync cannot be read; returns 1, silently, when the list is fine or
# was never set. The twin of manifest_version_components_report_unusable.
#
# manifest_version_sync_apply runs after VERSION is written and its status is
# not checked, so a refusal there would come one write too late. The ship
# calls this as a pre-flight, before the gate, the auto-commit and the bump,
# and bump_version calls it ahead of its own VERSION write (TRACKER §2(c)).
manifest_version_sync_report_unusable() {
    [ -n "${MANIFEST_CLI_VERSION_SYNC:-}" ] || return 1
    if _manifest_version_sync_targets >/dev/null; then
        return 1
    fi
    return 0
}

# Print the 1-based line number of the top-level (object depth 1) "version" key
# in a JSON file, or nothing if there is none. The scan is string-aware — braces,
# brackets and colons inside string values don't skew the nesting depth — so the
# version.sync rewrite targets the REAL top-level version even when a nested
# "version" appears textually FIRST (the §7.7 corruption case the old
# 1,/"version":/ range got wrong). Assumes pretty-printed JSON (the top-level
# key:value on its own line), matching the surgical single-line sed below.
_manifest_json_toplevel_version_line() {
    awk '
        BEGIN { depth = 0; in_str = 0; esc = 0 }
        {
            line = $0
            m = length(line)
            p = 1
            while (p <= m) {
                c = substr(line, p, 1)
                if (in_str) {
                    if (esc) { esc = 0; p++; continue }
                    if (c == "\\") { esc = 1; p++; continue }
                    if (c == "\"") { in_str = 0; p++; continue }
                    p++; continue
                }
                if (c == "\"") {
                    q = p + 1
                    tok = ""
                    while (q <= m) {
                        cq = substr(line, q, 1)
                        if (cq == "\\") { q += 2; continue }
                        if (cq == "\"") break
                        tok = tok cq
                        q++
                    }
                    if (q > m) { in_str = 1; p = m + 1; continue }
                    if (depth == 1 && tok == "version") {
                        r = q + 1
                        while (r <= m && (substr(line, r, 1) == " " || substr(line, r, 1) == "\t")) r++
                        if (substr(line, r, 1) == ":") { print NR; exit }
                    }
                    p = q + 1
                    continue
                }
                if (c == "{" || c == "[") { depth++; p++; continue }
                if (c == "}" || c == "]") { depth--; p++; continue }
                p++
            }
        }
    ' "$1"
}

_manifest_toml_toplevel_version_line() {
    awk '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        /^[[:space:]]*\[/ { exit }
        /^[[:space:]]*version[[:space:]]*=/ { print NR; exit }
    ' "$1"
}

_manifest_yaml_toplevel_version_line() {
    awk '
        /^version:[[:space:]]*[^[:space:]#]/ { print NR; exit }
    ' "$1"
}

# Land a rewritten sync target on its file (TRACKER §3).
#   _manifest_version_sync_land <target> <staged-file>
# The staged file is the caller's own `mktemp "${target}.XXXXXX"`, and this
# removes it either way. The rewrites used to stage in a temp with a FIXED name
# (`<target>.manifest-sync.tmp`) and rename it over the target, which lost the
# target's permission bits - a rename carries the temp's - and clobbered any
# file that already had that name. manifest_replace_file_atomically keeps the
# mode, checks the rename and leaves the target untouched on any failure.
_manifest_version_sync_land() {
    local target="$1" staged="$2" rc=0
    manifest_replace_file_atomically "$target" "$staged" || rc=1
    rm -f "$staged" 2>/dev/null
    return "$rc"
}

_manifest_replace_line() {
    local target="$1"
    local line_number="$2"
    local replacement="$3"
    local staged
    staged="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || return 1

    if awk -v n="$line_number" -v repl="$replacement" 'NR == n { print repl; next } { print }' "$target" > "$staged" 2>/dev/null; then
        _manifest_version_sync_land "$target" "$staged"
        return $?
    fi

    rm -f "$staged" 2>/dev/null
    return 1
}

_manifest_toml_version_replacement_line() {
    local line_text="$1"
    local new_version="$2"
    local double_re='^([[:space:]]*version[[:space:]]*=[[:space:]]*")([^"]*)(".*)$'
    local single_re="^([[:space:]]*version[[:space:]]*=[[:space:]]*')([^']*)('.*)$"

    if [[ "$line_text" =~ $double_re ]]; then
        printf '%s%s%s\n' "${BASH_REMATCH[1]}" "$new_version" "${BASH_REMATCH[3]}"
        return 0
    fi
    if [[ "$line_text" =~ $single_re ]]; then
        printf '%s%s%s\n' "${BASH_REMATCH[1]}" "$new_version" "${BASH_REMATCH[3]}"
        return 0
    fi

    return 1
}

_manifest_yaml_version_replacement_line() {
    local line_text="$1"
    local new_version="$2"
    local double_re='^(version:[[:space:]]*")([^"]*)(".*)$'
    local single_re="^(version:[[:space:]]*')([^']*)('.*)$"
    local bare_comment_re='^(version:[[:space:]]*)([0-9A-Za-z]([^#]*[^[:space:]])?)([[:space:]]+#.*)$'
    local bare_re='^(version:[[:space:]]*)([0-9A-Za-z]([^#]*[^[:space:]])?)([[:space:]]*)$'

    if [[ "$line_text" =~ $double_re ]]; then
        printf '%s%s%s\n' "${BASH_REMATCH[1]}" "$new_version" "${BASH_REMATCH[3]}"
        return 0
    fi
    if [[ "$line_text" =~ $single_re ]]; then
        printf '%s%s%s\n' "${BASH_REMATCH[1]}" "$new_version" "${BASH_REMATCH[3]}"
        return 0
    fi
    if [[ "$line_text" =~ $bare_comment_re ]]; then
        printf '%s%s%s\n' "${BASH_REMATCH[1]}" "$new_version" "${BASH_REMATCH[4]}"
        return 0
    fi
    if [[ "$line_text" =~ $bare_re ]]; then
        printf '%s%s%s\n' "${BASH_REMATCH[1]}" "$new_version" "${BASH_REMATCH[4]}"
        return 0
    fi

    return 1
}

_manifest_version_sync_rewrite_line() {
    local target="$1"
    local line_number="$2"
    local new_version="$3"
    local format="$4"
    local line_text=""
    local replacement=""

    line_text="$(sed -n "${line_number}p" "$target")"
    case "$format" in
        toml)
            replacement="$(_manifest_toml_version_replacement_line "$line_text" "$new_version")" || return 1
            ;;
        yaml)
            replacement="$(_manifest_yaml_version_replacement_line "$line_text" "$new_version")" || return 1
            ;;
        *)
            return 1
            ;;
    esac

    _manifest_replace_line "$target" "$line_number" "$replacement"
}

# Mirror the canonical version into the opt-in version.sync targets. JSON,
# TOML, and YAML package/version files are rewritten via surgical single-line
# edits of a top-level version field, so diffs stay small and existing
# formatting is preserved where practical.
# Fail-closed: a missing file or a missing top-level "version" field is skipped,
# never created. Targets resolve relative to the cwd (the repo root during a bump).
manifest_version_sync_apply() {
    local new_version="$1"
    # Validate a safe semver shape before the value ever reaches a sed
    # replacement string: the helper trusts its caller, and a "/", "&" or "\"
    # in the value would corrupt the substitution. Callers pass clean
    # integer-arithmetic semver today; this fail-closes loudly if that changes.
    # The segment count comes from _MANIFEST_CLI_VERSION_ERE so a `revision` bump
    # (X.Y.Z.R) syncs like any other: hardcoding three segments here refused
    # every revision ship and left the sync targets a full version behind.
    if ! [[ "$new_version" =~ ^${_MANIFEST_CLI_VERSION_ERE}([-+][0-9A-Za-z.+-]+)?$ ]]; then
        echo "   ⚠️  version.sync: refusing unsafe version string '${new_version}' — skipped"
        return 1
    fi
    local target
    while IFS= read -r target; do
        [ -n "$target" ] || continue
        if [ ! -f "$target" ]; then
            echo "   ⚠️  version.sync: $target not found — skipped"
            continue
        fi
        case "$target" in
            *.json)
                local _line
                _line="$(_manifest_json_toplevel_version_line "$target")"
                if [ -z "$_line" ]; then
                    echo "   ⚠️  version.sync: no top-level \"version\" field in $target — skipped"
                    continue
                fi
                # Rewrite ONLY the located top-level "version" line. Depth-aware
                # targeting (above) replaces the old 1,/"version":/ range, which
                # silently rewrote a nested "version" that sorted first. Portable
                # across BSD/GNU sed (numeric line address + -E, no GNU-only
                # 0,/re/ and no in-place -i flag — this helper can run before the
                # §5.11 GNU-userland PATH prepend), so we edit via a temp file
                # staged beside the target and landed by _manifest_version_sync_land.
                local _tmp
                if _tmp="$(mktemp "${target}.XXXXXX" 2>/dev/null)" \
                    && sed -E "${_line}s/(\"version\"[[:space:]]*:[[:space:]]*\")[^\"]*\"/\\1${new_version}\"/" "$target" > "$_tmp" 2>/dev/null \
                    && _manifest_version_sync_land "$target" "$_tmp"; then
                    echo "   ✅ version.sync: $target -> $new_version"
                else
                    [ -n "${_tmp:-}" ] && rm -f "$_tmp" 2>/dev/null
                    echo "   ⚠️  version.sync: failed to update $target"
                fi
                ;;
            *.toml)
                local _line
                _line="$(_manifest_toml_toplevel_version_line "$target")"
                if [ -z "$_line" ]; then
                    echo "   ⚠️  version.sync: no top-level \"version\" field in $target — skipped"
                    continue
                fi
                if _manifest_version_sync_rewrite_line "$target" "$_line" "$new_version" "toml"; then
                    echo "   ✅ version.sync: $target -> $new_version"
                else
                    echo "   ⚠️  version.sync: failed to update $target"
                fi
                ;;
            *.yaml|*.yml)
                local _line
                _line="$(_manifest_yaml_toplevel_version_line "$target")"
                if [ -z "$_line" ]; then
                    echo "   ⚠️  version.sync: no top-level \"version\" field in $target — skipped"
                    continue
                fi
                if _manifest_version_sync_rewrite_line "$target" "$_line" "$new_version" "yaml"; then
                    echo "   ✅ version.sync: $target -> $new_version"
                else
                    echo "   ⚠️  version.sync: failed to update $target"
                fi
                ;;
            *)
                echo "   ⚠️  version.sync: $target type not supported (JSON/TOML/YAML only) — skipped"
                ;;
        esac
    done < <(_manifest_version_sync_targets)
}

# Notice (not a prompt): list brand-new untracked files that a following
# `git add .` is about to sweep into the commit. Modifications to tracked
# files are the expected payload and stay silent; a never-committed file
# showing up in a release/refresh commit is the anomaly worth surfacing (see
# the v3.0.2 audit-doc leak). Notice only, never blocks — consistent with the
# notice-not-prompt consent model. A blanket "you have unstaged changes" prompt
# would defeat the point of auto-commit, so we only call out the new files.
#
# ARGUMENTS:
#   $1 - repo path (default ".") so callers using `git -C <path>` match.
#   $2 - line prefix (default "   ") for alignment / per-repo labeling.
manifest_notice_new_untracked_files() {
    local repo="${1:-.}"
    local prefix="${2:-   }"
    local _new_files=() _nf
    while IFS= read -r _nf; do
        [[ -n "$_nf" ]] && _new_files+=("$_nf")
    done < <(_manifest_git_status_paths "$repo" untracked)
    [[ ${#_new_files[@]} -gt 0 ]] || return 0
    local _nf_noun="files"
    [[ ${#_new_files[@]} -eq 1 ]] && _nf_noun="file"
    local _nf_joined
    printf -v _nf_joined '%s, ' "${_new_files[@]}"
    _nf_joined="${_nf_joined%, }"
    echo "${prefix}Also committing ${#_new_files[@]} new $_nf_noun: $_nf_joined"
}
export -f manifest_notice_new_untracked_files

# Guard (runs right after a bulk `git add .`): unstage any NEWLY captured bare
# gitlink. A nested directory carrying its own `.git` but no .gitmodules entry
# gets recorded by a bulk add as a mode-160000 pointer to a foreign repo's
# commit — almost always an accident (separate repos nested under a tracked
# parent path), and from then on the parent reports phantom "modified" status
# every time the inner repo advances. Disposition per staged gitlink:
#   - declared submodule (.gitmodules lists the path)  → untouched, silent
#   - already tracked in HEAD                          → left staged (pointer
#     bumps keep today's behavior), notice recommends untrack + ignore
#   - new capture                                      → unstaged + notice
# Opt out with git.allow_new_gitlinks=true (MANIFEST_CLI_GIT_ALLOW_NEW_GITLINKS)
# to record bare gitlinks intentionally. Never blocks; skip-and-notice,
# consistent with the notice-not-prompt consent model. Sets
# MANIFEST_CLI_GITLINKS_SKIPPED_COUNT so callers can tell "index emptied by the
# guard" apart from "caller staged nothing".
#
# ARGUMENTS:
#   $1 - repo path (default ".") so callers using `git -C <path>` match.
#   $2 - line prefix (default "   ") for alignment / per-repo labeling.
manifest_unstage_accidental_gitlinks() {
    local repo="${1:-.}"
    local prefix="${2:-   }"
    export MANIFEST_CLI_GITLINKS_SKIPPED_COUNT=0
    if is_truthy "${MANIFEST_CLI_GIT_ALLOW_NEW_GITLINKS:-false}"; then
        return 0
    fi

    # Staged gitlinks: `ls-files --stage` lines are "mode sha stage<TAB>path".
    local _gl_entries=() _line _path _mode _sha _stage
    while IFS= read -r _line; do
        [[ "$_line" == 160000\ * ]] || continue
        _path="${_line#*$'\t'}"
        read -r _mode _sha _stage <<< "${_line%%$'\t'*}"
        [[ -n "$_path" && -n "$_sha" ]] && _gl_entries+=("${_sha}"$'\t'"${_path}")
    done < <(git -C "$repo" ls-files --stage 2>/dev/null)
    [[ ${#_gl_entries[@]} -gt 0 ]] || return 0

    # Declared submodule paths are legitimate gitlinks; never touch them.
    local _submodule_paths=$'\n' _key _val
    if [[ -f "$repo/.gitmodules" ]]; then
        while read -r _key _val; do
            [[ -n "$_val" ]] && _submodule_paths+="${_val}"$'\n'
        done < <(git -C "$repo" config --file .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null)
    fi

    local _has_head=false
    git -C "$repo" rev-parse -q --verify HEAD >/dev/null 2>&1 && _has_head=true

    local _entry _head_entry _head_mode _head_type _head_sha
    for _entry in "${_gl_entries[@]}"; do
        _sha="${_entry%%$'\t'*}"
        _path="${_entry#*$'\t'}"
        [[ "$_submodule_paths" == *$'\n'"$_path"$'\n'* ]] && continue
        if [[ "$_has_head" == "true" ]]; then
            _head_entry="$(git -C "$repo" ls-tree HEAD -- "$_path" 2>/dev/null)"
            if [[ "$_head_entry" == 160000\ * ]]; then
                # Tracked bare gitlink: pointer bumps keep today's behavior but
                # get a notice; an unchanged pointer commits nothing — silent.
                read -r _head_mode _head_type _head_sha <<< "${_head_entry%%$'\t'*}"
                if [[ "$_head_sha" != "$_sha" ]]; then
                    echo "${prefix}⚠️  Bare gitlink already tracked: $_path — this commit moves its pinned commit; to stop tracking it: git rm --cached $_path + a .gitignore rule"
                fi
                continue
            fi
            git -C "$repo" reset -q HEAD -- "$_path" 2>/dev/null
        else
            # Unborn HEAD: rm --cached needs -f (no HEAD to verify against);
            # it only drops the index entry, the working dir is untouched.
            git -C "$repo" rm --cached -q -f -- "$_path" 2>/dev/null
        fi
        MANIFEST_CLI_GITLINKS_SKIPPED_COUNT=$((MANIFEST_CLI_GITLINKS_SKIPPED_COUNT + 1))
        echo "${prefix}⚠️  Skipped nested git repo: $_path (own .git, no .gitmodules entry — a bulk add would commit it as a bare gitlink)"
        echo "${prefix}   Keep it a separate repo (.gitignore rule: /$_path/), declare a real submodule, or set git.allow_new_gitlinks=true to record the pointer."
    done
    return 0
}
export -f manifest_unstage_accidental_gitlinks

# Record the working-tree pending set so a later bulk `git add .` can tell what
# the operator was actually shipping apart from what merely landed while the
# release gate ran. The gate is the long pole — a full-tier run is minutes — and
# consent is given when the ship is invoked, not when the tree is finally
# snapshotted. Anything that appears in between was never agreed to: a
# concurrent session, an editor autosave, a background generator.
#
# Renames are recorded under their destination path, matching what `git add .`
# would stage. Silent no-op outside a repo so callers need no guard.
#
# --untracked-files=all is load-bearing, not a preference. Plain `--porcelain`
# collapses a wholly-untracked directory into a single `?? dir/` entry, while the
# staged set this is compared against (`git diff --cached --name-only`) always
# names individual files. That granularity mismatch made every file under a new
# directory look like post-request drift: adding `.claude/agents/` pre-ship
# recorded `.claude/` but staged `.claude/agents/<each>.md`, so the guard below
# "left out" files the operator had in fact staged before invoking the ship.
#
# Every path is read from git's NUL-terminated listings and printed as it is on
# disk. Porcelain v1 quotes a name with a space, a quote, a backslash or a
# non-ASCII byte (`?? "a b.txt"`), while `git diff --cached --name-only`
# prints the same name bare, so the comparison below mismatched on exactly
# those names: a pending `a b.txt` was held out of the auto-commit as "changed
# after this ship was requested", the count line said one more file would
# land than did, and the release commit swept it anyway (TRACKER §4 lead,
# measured). The one shape a newline-separated list cannot carry is a path
# with a newline in it; such a path is compared by its first line.
#
# ARGUMENTS:
#   $1 - repo path (default ".")
manifest_record_pending_snapshot() {
    local repo="${1:-.}"
    MANIFEST_CLI_GIT_PENDING_SNAPSHOT="$(_manifest_git_status_paths "$repo" | LC_ALL=C sort -u)"
    export MANIFEST_CLI_GIT_PENDING_SNAPSHOT
}
export -f manifest_record_pending_snapshot

# The paths `git status` reports, one per line, bare: `--porcelain -z` records,
# a rename or copy carried under its destination (in -z output the destination
# record comes first and the source follows as its own record, which is
# dropped). `-uall` for the reason manifest_record_pending_snapshot gives.
#
# ARGUMENTS:
#   $1 - repo path (default ".")
#   $2 - "untracked" to print only `??` entries (new files), else everything
_manifest_git_status_paths() {
    local repo="${1:-.}" only="${2:-}"
    local rec xy path skip_next=false
    while IFS= read -r -d '' rec; do
        if [[ "$skip_next" == "true" ]]; then
            skip_next=false
            continue
        fi
        xy="${rec:0:2}"
        path="${rec:3}"
        [[ "$xy" == *R* || "$xy" == *C* ]] && skip_next=true
        if [[ "$only" == "untracked" ]]; then
            [[ "$xy" == "??" ]] || continue
        fi
        [[ -n "$path" ]] && printf '%s\n' "$path"
    done < <(git -C "$repo" status --porcelain -z --untracked-files=all 2>/dev/null)
}
export -f _manifest_git_status_paths

# Guard (runs right after a bulk `git add .`): unstage paths that were NOT in
# the pending snapshot, i.e. that appeared after the operator asked to ship.
# Their owner keeps them in the working tree, unstaged and untouched — the
# release carries only what was consented to.
#
# Manifest's own bookkeeping under .manifest-cli/ is exempt: the release gate
# writes its pass ledger there mid-run by design, so it is expected drift, not
# foreign work.
#
# Opt out with git.allow_gate_drift=true (MANIFEST_CLI_GIT_ALLOW_GATE_DRIFT) to
# keep the old sweep-everything behavior. Never blocks; skip-and-notice,
# consistent with the notice-not-prompt consent model and with the gitlink
# guard above. Sets MANIFEST_CLI_GIT_DRIFT_SKIPPED_COUNT so callers can tell
# "index emptied by the guard" apart from "caller staged nothing".
#
# ARGUMENTS:
#   $1 - repo path (default ".")
#   $2 - line prefix (default "   ")
manifest_unstage_gate_drift() {
    local repo="${1:-.}"
    local prefix="${2:-   }"
    export MANIFEST_CLI_GIT_DRIFT_SKIPPED_COUNT=0

    [[ "${MANIFEST_CLI_GIT_ALLOW_GATE_DRIFT:-false}" == "true" ]] && return 0
    # No snapshot means no ship-invocation baseline to compare against; staging
    # everything stays correct for direct commit_changes callers.
    [[ -n "${MANIFEST_CLI_GIT_PENDING_SNAPSHOT+x}" ]] || return 0

    local _staged=() _drift=() _p
    while IFS= read -r -d '' _p; do
        [[ -n "$_p" ]] && _staged+=("$_p")
    done < <(git -C "$repo" diff --cached --name-only -z 2>/dev/null)
    [[ ${#_staged[@]} -gt 0 ]] || return 0

    for _p in "${_staged[@]}"; do
        [[ "$_p" == .manifest-cli/* ]] && continue
        if ! grep -qxF -- "$_p" <<<"$MANIFEST_CLI_GIT_PENDING_SNAPSHOT"; then
            _drift+=("$_p")
        fi
    done
    [[ ${#_drift[@]} -gt 0 ]] || return 0

    for _p in "${_drift[@]}"; do
        git -C "$repo" reset -q HEAD -- ":(literal)$_p" 2>/dev/null || true
    done
    MANIFEST_CLI_GIT_DRIFT_SKIPPED_COUNT=${#_drift[@]}

    local _noun="files"
    [[ ${#_drift[@]} -eq 1 ]] && _noun="file"
    local _joined
    printf -v _joined '%s, ' "${_drift[@]}"
    # The guard only holds paths out of the commit it runs for. The release
    # commit later in a ship stages only the release's own write areas
    # (TRACKER §4), so a held-out path outside those areas stays in the
    # working tree; one inside them — a docs file, say — is swept by that
    # commit, which is why the line below says where to look rather than
    # promising more than this function controls.
    echo "${prefix}Left out ${#_drift[@]} $_noun that changed after this ship was requested: ${_joined%, }"
    echo "${prefix}   Held out of THIS commit. The release commit stages only Manifest's own release"
    echo "${prefix}   files; anything it leaves out is named there, and 'git show --stat HEAD' is the record."
    return 0
}
export -f manifest_unstage_gate_drift

# Echo the pending paths a following auto-commit will ACTUALLY land, one per
# line. Callers describe the commit with this (subject hint, file count) instead
# of re-deriving the guard's disposition themselves — that duplication is what
# let the ship log drift out of agreement with the commit it was describing.
#
# Normalization matches manifest_record_pending_snapshot exactly: -uall so an
# untracked directory expands to files, and renames collapsed to their
# destination. Reading raw `git status` instead reported a rename as the literal
# string "old -> new", which matched no snapshot entry and dropped out of the
# count.
#
# ARGUMENTS:
#   $1 - repo path (default ".")
manifest_pending_commit_paths() {
    local repo="${1:-.}"
    local _all
    _all="$(_manifest_git_status_paths "$repo")"
    # No baseline (or drift explicitly allowed): a bulk `git add .` lands it all.
    if [[ -z "${MANIFEST_CLI_GIT_PENDING_SNAPSHOT+x}" ]] ||
       [[ "${MANIFEST_CLI_GIT_ALLOW_GATE_DRIFT:-false}" == "true" ]]; then
        printf '%s\n' "$_all"
        return 0
    fi
    # Mirror manifest_unstage_gate_drift: snapshot entries land, and so does
    # Manifest's exempt .manifest-cli/ bookkeeping.
    #
    # The snapshot is newline-separated, so it must NOT be handed to `awk -v`: a
    # literal newline in a -v value aborts awk with "awk: newline in string
    # <first entry>... at source line 1". That emptied this list and made ship
    # print "Auto-committing 0 pending file(s)" for every release with more than
    # one pending path, while the commit itself — a plain `git add .` — was
    # correct, so the log libeled the commit. Read the snapshot as awk's first
    # input file, where newlines are the record separator, not a syntax error.
    awk 'NR == FNR { keep[$0] = 1; next }
         /^\.manifest-cli\// || ($0 in keep)' \
        <(printf '%s\n' "$MANIFEST_CLI_GIT_PENDING_SNAPSHOT") \
        <(printf '%s\n' "$_all")
}
export -f manifest_pending_commit_paths

# The paths the release path writes, one per line, relative to the root, each
# derived from the configuration that steers the writer (TRACKER §4): the
# version file and its `version.sync` mirrors (bump_version), CHANGELOG.md
# and the README (manifest_docs_generate), the docs folder (index, cleaned
# markdown, the archive sweep's sources), the archive folder (its
# destinations and `.archive-log.md`), the docs-site source directory and
# its Pages workflow, and the documentation review's report directory when
# one is configured into the tree. A path is listed only when the worktree
# or the index knows it, so `git add -A -- <areas>` never fails on a pathspec
# that matches nothing. The handoff brief and the default review report are
# under `.git/` and are not worktree writes.
#
# This is the repo-ship twin of `_fleet_coordination_files`: the release
# commit stages these by name and nothing else, so a file written into the
# tree by anything other than the release — another session, an editor, a
# hook, a provider command — is never swept into a release commit.
#
# The docs and archive folders are resolved by the same functions the writers
# call (get_docs_folder, get_docs_archive_folder), not re-derived from the
# variables, so the area is wherever the index and the sweep actually went.
# When the docs folder resolves to the root itself — `docs.folder` empty, as
# a bare module load leaves it — the area IS the root and this scope is the
# whole tree; that is what the writers did, so it is reported as nothing
# held out rather than as a narrower claim than the truth.
#
# ARGUMENTS:
#   $1 - repo path (default ".")
manifest_release_write_areas() {
    local repo="${1:-.}"
    local -a candidates=() out=()
    local p
    # Literal README.md beside the configured name: update_readme_version
    # writes the literal file while validate_project follows `files.readme`.
    candidates+=("VERSION" "CHANGELOG.md" "README.md" "${MANIFEST_CLI_README_FILE:-README.md}")
    # The documentation review runs inside commit_changes and, when
    # `docs.review.report_dir` opts its report into the tree, writes there.
    [[ -n "${MANIFEST_CLI_DOC_REVIEW_REPORT_DIR:-}" ]] && candidates+=("$MANIFEST_CLI_DOC_REVIEW_REPORT_DIR")
    while IFS= read -r p; do
        [[ -n "$p" ]] && candidates+=("$p")
    done < <(declare -F _manifest_version_sync_targets >/dev/null 2>&1 && _manifest_version_sync_targets)
    # The fallbacks are the resolvers' own expressions, defaults included
    # (none: an unset folder resolves to the root, as it does for the writer).
    if declare -F get_docs_folder >/dev/null 2>&1; then
        candidates+=("$(MANIFEST_CLI_PROJECT_ROOT="$repo" get_docs_folder "$repo")")
    else
        candidates+=("$repo/${MANIFEST_CLI_DOCS_FOLDER:-}")
    fi
    if declare -F get_docs_archive_folder >/dev/null 2>&1; then
        candidates+=("$(MANIFEST_CLI_PROJECT_ROOT="$repo" get_docs_archive_folder "$repo")")
    else
        candidates+=("$repo/${MANIFEST_CLI_DOCS_ARCHIVE_FOLDER:-}")
    fi
    # Two writers do not follow `docs.folder`: the archive migration (§142)
    # moves entries out of the literal `docs/zArchive/`, and the docs-site
    # generator writes its Pages workflow under `.github/workflows/`. Both are
    # areas by what they do. (validate_project no longer writes: §3.)
    # `.manifest-cli/` is NOT an area: the gate writes its ledger there before
    # the auto-commit, nothing writes there between the two commits, and
    # naming a tracked-but-ignored directory makes `git add` print its
    # "paths are ignored" hint and exit 1 on every release (measured).
    candidates+=("docs" ".github/workflows/manifest-docs-pages.yml" \
        "${MANIFEST_CLI_DOCS_SITE_SOURCE_DIR:-docs-site}")
    local seen=$'\n' root_area=false
    for p in "${candidates[@]}"; do
        # The resolvers return "$repo/<folder>"; make every entry root-relative.
        # An absolute folder that is not under the root is outside the tree.
        [[ "$p" == /* && "$p" != "$repo" && "$p" != "$repo"/* ]] && continue
        p="${p#"$repo"/}"; p="${p#"$repo"}"
        p="${p#./}"; p="${p%/}"; p="${p#/}"
        [[ -z "$p" || "$p" == "." ]] && { root_area=true; continue; }
        # A configured folder that escapes the root is not an area: the sweep
        # already refuses it, and a pathspec outside the tree is an error.
        [[ "$p" == ".." || "$p" == ../* || "$p" == *"/../"* || "$p" == */.. ]] && continue
        [[ "$seen" == *$'\n'"$p"$'\n'* ]] && continue
        seen+="$p"$'\n'
        if [[ -n "$(git -C "$repo" ls-files -z -- "$p" 2>/dev/null | head -c1)" ]]; then
            out+=("$p")
        elif [[ -e "$repo/$p" ]] && ! git -C "$repo" check-ignore -q -- "$p" 2>/dev/null; then
            # Present and not ignored. An ignored, untracked area is left
            # out, because `git add` refuses an ignored pathspec with a hint
            # and exit 1.
            out+=("$p")
        fi
    done
    if [[ "$root_area" == "true" ]]; then
        printf '.\n'
        return 0
    fi
    [[ ${#out[@]} -gt 0 ]] && printf '%s\n' "${out[@]}"
    return 0
}
export -f manifest_release_write_areas

# After a release-scoped `git add`, name every dirty path the release did not
# stage and record the set for the completion check (TRACKER §4). Notice,
# never a prompt, never a block: the paths are someone's work in progress
# and the release is not it. Sets MANIFEST_CLI_GIT_RELEASE_HELD_OUT to the
# newline-separated list (empty when nothing was held out) so
# manifest_ship_assert_completion_clean can accept exactly this set and no
# other dirty path.
#
# ARGUMENTS:
#   $1 - repo path (default ".")
#   $2 - line prefix (default "   ")
manifest_notice_release_held_out() {
    local repo="${1:-.}"
    local prefix="${2:-   }"
    export MANIFEST_CLI_GIT_RELEASE_HELD_OUT=""
    local -a held=()
    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        # Staged is "in the commit"; a path staged AND dirty again is both.
        # `:(literal)` because a bare pathspec is a glob: `notes[1].md`
        # would otherwise read as staged whenever `notes1.md` is.
        if git -C "$repo" diff --cached --quiet -- ":(literal)$p" 2>/dev/null; then
            held+=("$p")
        fi
    done < <(_manifest_git_status_paths "$repo")
    [[ ${#held[@]} -gt 0 ]] || return 0
    # Sorted, so the notice reads the same whether a path is tracked or new.
    MANIFEST_CLI_GIT_RELEASE_HELD_OUT="$(printf '%s\n' "${held[@]}" | LC_ALL=C sort)"
    held=()
    while IFS= read -r p; do held+=("$p"); done <<< "$MANIFEST_CLI_GIT_RELEASE_HELD_OUT"
    local noun="files"
    [[ ${#held[@]} -eq 1 ]] && noun="file"
    local joined
    printf -v joined '%s, ' "${held[@]}"
    echo "${prefix}Left out ${#held[@]} $noun this release did not write: ${joined%, }"
    echo "${prefix}   They stay in your working tree, uncommitted. Commit them yourself if they belong."
    return 0
}
export -f manifest_notice_release_held_out

# commit_changes MESSAGE [TIMESTAMP] [SCOPE]
#
# SCOPE is `tree` (default) or `release`. `tree` stages the whole tree with
# `git add .`, scoped by the pending snapshot when one is recorded — the
# auto-commit of pre-existing work, where staging unreviewed work is the
# point, and the plumbing `manifest commit` verb. `release` stages only
# manifest_release_write_areas (TRACKER §4): the ship's version commit, which
# used to run the same bare `git add .` with the snapshot deliberately
# dropped, so everything written between the auto-commit and the release
# commit — by the sync's merge, by a provider command, by another session —
# landed in the release unreviewed. Under `release`, anything else dirty is
# named and left in the working tree, and the completion check accepts
# exactly that set. `git.allow_gate_drift: true` keeps the old sweep for both
# scopes; it is the one opt-out and it already means "sweep everything".
commit_changes() {
    local message="$1"
    local timestamp="$2"
    local scope="${3:-tree}"

    case "$scope" in
        tree|release) ;;
        *)
            echo "❌ commit_changes: unknown scope '$scope' (expected tree or release)"
            return 1
            ;;
    esac
    if [[ "$scope" == "release" && "${MANIFEST_CLI_GIT_ALLOW_GATE_DRIFT:-false}" == "true" ]]; then
        scope="tree"
    fi

    if [ -z "$message" ]; then
        message="Auto-commit changes"
    fi
    
    if [ -n "$timestamp" ]; then
        message="$message [TS: $timestamp]"
    fi
    
    echo "💾 Committing changes..."

    # Change to project root directory
    cd "$MANIFEST_CLI_PROJECT_ROOT" || {
        echo "❌ Failed to change to project root: $MANIFEST_CLI_PROJECT_ROOT"
        return 1
    }

    # Refuse to sweep private key material into a commit (§2(a)). Runs FIRST:
    # before the documentation review can prompt, and before `git add .` can
    # stage what the §3 precedent says a sweep must never have to unstage.
    # Content-based (PEM/PuTTY headers) over what `git add .` would newly
    # land, because the .gitignore KEY MATERIAL block is prevention only. A
    # key that is already in HEAD is named, not refused: it has been pushed
    # already, and refusing would break every repo that commits fixture keys
    # for its own tests — `manifest security` still reports it CRITICAL.
    # The scanner lives in the security module, which manifest-core always
    # loads; the guard is for suites that load this module alone.
    if declare -F check_key_material >/dev/null 2>&1; then
        if ! check_key_material "$MANIFEST_CLI_PROJECT_ROOT" pending; then
            echo "❌ Commit refused: private key material would be committed."
            echo "   Remove the key, or ignore it (and 'git rm --cached <path>' if it is staged), then retry."
            return 1
        fi
        local _km_tracked
        if ! _km_tracked="$(check_key_material "$MANIFEST_CLI_PROJECT_ROOT" tracked)"; then
            echo "⚠️  Private key material is already in this repository's history (named, not refused):"
            printf '%s\n' "$_km_tracked"
            echo "   If these are test fixtures, nothing to do. If one is a real key, rotate it —"
            echo "   deleting the file does not remove it from history. 'manifest security' reports them."
        fi
    fi

    if ! manifest_smart_documentation_review "$message" "$scope"; then
        echo "❌ Documentation review failed"
        return 1
    fi

    if [[ -n "${MANIFEST_CLI_DOC_REVIEW_COMMIT_SUBJECT:-}" ]]; then
        message="$MANIFEST_CLI_DOC_REVIEW_COMMIT_SUBJECT"
    fi

    echo "   Message: $message"

    export MANIFEST_CLI_GIT_RELEASE_HELD_OUT=""
    if [[ "$scope" == "release" ]]; then
        local -a _areas=()
        local _area
        while IFS= read -r _area; do
            [[ -n "$_area" ]] && _areas+=("$_area")
        done < <(manifest_release_write_areas "$MANIFEST_CLI_PROJECT_ROOT")
        # `-A` within the areas: modifications, new files, and the deletions
        # the archive sweep leaves behind when it moves a doc into zArchive/.
        if [[ ${#_areas[@]} -gt 0 ]]; then
            git add -A -- "${_areas[@]}"
        fi
    else
        # Surface any brand-new untracked files this commit is about to sweep in.
        manifest_notice_new_untracked_files

        git add .
    fi
    # Drop accidental bare-gitlink captures before they enter the commit.
    manifest_unstage_accidental_gitlinks
    # The held-out set is read after the gitlink guard, so a nested repo the
    # guard just unstaged is announced and accepted rather than refused later.
    if [[ "$scope" == "release" ]]; then
        manifest_notice_release_held_out "$MANIFEST_CLI_PROJECT_ROOT"
    fi
    if [[ "${MANIFEST_CLI_GITLINKS_SKIPPED_COUNT:-0}" -gt 0 ]] && git diff --cached --quiet 2>/dev/null; then
        echo "✅ Nothing to commit (only skipped nested git repos)"
        return 0
    fi
    # Drop work that landed after this ship was requested (e.g. during the gate).
    manifest_unstage_gate_drift
    if [[ "${MANIFEST_CLI_GIT_DRIFT_SKIPPED_COUNT:-0}" -gt 0 ]] && git diff --cached --quiet 2>/dev/null; then
        echo "✅ Nothing to commit (only skipped post-request changes)"
        return 0
    fi
    # One executor for every commit Manifest writes (§82): on refusal it replays
    # what git and its hooks printed and says why, instead of the bare
    # "Commit failed" that used to be the whole diagnosis.
    local commit_rc=0
    manifest_git_commit "$MANIFEST_CLI_PROJECT_ROOT" "$message" "${MANIFEST_CLI_DOC_REVIEW_COMMIT_BODY:-}" || commit_rc=$?
    case "$commit_rc" in
        0) echo "✅ Changes committed"; return 0 ;;
        3) echo "✅ Nothing to commit"; return 0 ;;
        *) echo "❌ Commit failed"; return 1 ;;
    esac
}

resolve_tag_target_sha() {
    local version_commit_sha="$1"
    local raw="${MANIFEST_CLI_RELEASE_TAG_TARGET:-version_commit}"
    local target
    target="$(normalize_enum_value "$raw")"
    case "$target" in
        version_commit)
            echo "$version_commit_sha"
            ;;
        release_head)
            echo ""
            ;;
        final_release_commit)
            # Deprecated alias for release_head. "Final" suggested downstream
            # publish work such as the tap formula belonged in the CLI release
            # tag; release_head is the precise in-repo boundary.
            log_warning "MANIFEST_CLI_RELEASE_TAG_TARGET='final_release_commit' is deprecated; use 'release_head' instead"
            echo ""
            ;;
        *)
            log_warning "Unknown MANIFEST_CLI_RELEASE_TAG_TARGET='${raw}' (expected version_commit or release_head); falling back to version_commit"
            echo "$version_commit_sha"
            ;;
    esac
}

manifest_release_tag_name() {
    local version="$1"
    local tag_prefix="${MANIFEST_CLI_GIT_TAG_PREFIX:-v}"
    local tag_suffix="${MANIFEST_CLI_GIT_TAG_SUFFIX:-}"
    # Idempotent prefixing: a VERSION file may already be prefix-prefixed
    # (e.g. v-prefixed CalVer like "v25.2.0"). Strip a single leading copy of
    # the configured prefix before prepending so "v25.2.0" with prefix "v"
    # yields "v25.2.0", never "vv25.2.0".
    if [[ -n "$tag_prefix" && "$version" == "$tag_prefix"* ]]; then
        version="${version#"$tag_prefix"}"
    fi
    echo "${tag_prefix}${version}${tag_suffix}"
}

# Echo the normalized tag-signing policy (release.tag_signing /
# MANIFEST_CLI_RELEASE_TAG_SIGNING). Rejects unknown values (return 2) so a typo
# can never silently weaken signing.
#   required  sign the tag; FAIL CLOSED if no signing key is configured
#   auto      sign when a key is configured, annotated-unsigned otherwise (default)
#   off       never sign (explicit escape hatch, like release_gate=none)
manifest_release_tag_signing_policy() {
    local norm
    norm="$(normalize_enum_value "${MANIFEST_CLI_RELEASE_TAG_SIGNING:-auto}")"
    case "$norm" in
        required|auto|off) printf '%s' "$norm" ;;
        *)
            log_error "Invalid release_tag_signing '${MANIFEST_CLI_RELEASE_TAG_SIGNING}'. Expected: required, auto, off."
            return 2
            ;;
    esac
}

# Resolve how a tag should be signed in the current repo, echoing one of:
#   ssh:<key>   sign with SSH; <key> is the resolved user.signingkey
#   gpg         sign with GPG (git's default format); a key is configured
#   none        no signing material is configured
#
# Honors gpg.format (ssh|openpgp). For SSH, user.signingkey must be present (it
# is the literal key or a path to one). For GPG, signing works off the configured
# user.signingkey OR the default secret key bound to user.email, so the presence
# check is necessarily best-effort: an explicit user.signingkey is treated as
# configured, otherwise we report none and let the policy decide.
manifest_git_tag_signing_method() {
    local repo="${1:-$MANIFEST_CLI_PROJECT_ROOT}"
    local fmt signingkey
    fmt="$(git -C "$repo" config --get gpg.format 2>/dev/null || echo "openpgp")"
    signingkey="$(git -C "$repo" config --get user.signingkey 2>/dev/null || echo "")"

    case "$fmt" in
        ssh)
            if [[ -n "$signingkey" ]]; then
                printf 'ssh:%s' "$signingkey"
            else
                printf 'none'
            fi
            ;;
        *)
            if [[ -n "$signingkey" ]]; then
                printf 'gpg'
            else
                printf 'none'
            fi
            ;;
    esac
}

create_tag() {
    local version="$1"
    local target_sha="${2:-}"
    local tag_name
    tag_name="$(manifest_release_tag_name "$version")"

    echo "🏷️  Creating git tag..."
    echo "   Tag: $tag_name"
    if [[ -n "$target_sha" ]]; then
        echo "   Target: $target_sha"
    fi

    # Change to project root directory
    cd "$MANIFEST_CLI_PROJECT_ROOT" || {
        echo "❌ Failed to change to project root: $MANIFEST_CLI_PROJECT_ROOT"
        return 1
    }

    local signing_policy
    signing_policy="$(manifest_release_tag_signing_policy)" || return 1

    # Decide signing arguments. A signed tag is annotated, so it always carries a
    # message; an unsigned tag stays lightweight to preserve prior behavior.
    local -a sign_args=()
    local annotate=false
    if [[ "$signing_policy" != "off" ]]; then
        local method
        method="$(manifest_git_tag_signing_method "$MANIFEST_CLI_PROJECT_ROOT")"
        case "$method" in
            ssh:*)
                sign_args=(-c gpg.format=ssh -c "user.signingkey=${method#ssh:}")
                annotate=true
                echo "   Signing: SSH"
                ;;
            gpg)
                annotate=true
                echo "   Signing: GPG"
                ;;
            none)
                if [[ "$signing_policy" == "required" ]]; then
                    log_error "Tag signing is required (release_tag_signing=required) but no signing key is configured."
                    log_error "Configure SSH signing (git config gpg.format ssh; git config user.signingkey <key>)"
                    log_error "or GPG signing (git config user.signingkey <key>), or set release_tag_signing=off to opt out."
                    return 1
                fi
                echo "   Signing: none (no signing key configured; creating an unsigned tag)"
                ;;
        esac
    fi

    local tag_status=0
    if [[ "$annotate" == "true" ]]; then
        local tag_message="${tag_name}"
        if [[ -n "$target_sha" ]]; then
            git "${sign_args[@]}" tag -s -m "$tag_message" "$tag_name" "$target_sha"
            tag_status=$?
        else
            git "${sign_args[@]}" tag -s -m "$tag_message" "$tag_name"
            tag_status=$?
        fi
    elif [[ -n "$target_sha" ]]; then
        git tag "$tag_name" "$target_sha"
        tag_status=$?
    else
        git tag "$tag_name"
        tag_status=$?
    fi

    if [[ $tag_status -eq 0 ]]; then
        echo "✅ Tag $tag_name created"
        return 0
    else
        if [[ "$annotate" == "true" ]]; then
            log_error "Signed tag creation failed; the signing key may be unavailable or rejected."
        fi
        echo "❌ Tag creation failed"
        return 1
    fi
}

# Refuse to start a publish if HEAD isn't on the branch the release will push.
#
# push_changes() below pushes the *literal* default-branch ref
# (${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}), but the version commit and tag are
# created on whatever HEAD is checked out. When HEAD differs, the commit+tag land
# on the wrong branch and `git push origin <default>` pushes a stale default
# branch — the v4.0.0 mishap (tag public, main never advanced). The workflow
# cannot run correctly off the default branch, so we stop and hand the user the
# git steps to fix it rather than wrapping/auto-fixing git. The comparison uses
# the same env var push_changes uses, so a configured non-main default (e.g.
# master) is honored without an override knob.
#
# ARGUMENTS:
#   $1 - repo path (default ".") so callers using `git -C <path>` match.
#   $2 - line prefix (default "   ") for alignment / per-repo labeling.
# RETURNS: 0 if on the default branch; 1 (with remediation output) otherwise.
manifest_assert_release_branch() {
    local repo="${1:-.}"
    local prefix="${2:-   }"
    local default_branch="${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}"
    # Guarded here too, though this function only compares: an unsafe value made
    # the refusal message hand the user `git checkout --force` as remediation.
    manifest_git_assert_safe_ref_name "$default_branch" "git.default_branch" || return 1
    local current
    current="$(git -C "$repo" branch --show-current 2>/dev/null)"

    [[ "$current" == "$default_branch" ]] && return 0

    local where="branch '$current'"
    [[ -z "$current" ]] && where="a detached HEAD"
    echo "${prefix}❌ Cannot release: HEAD is on $where, not '$default_branch'."
    echo "${prefix}   Ship pushes the '$default_branch' branch and the new tag, but the"
    echo "${prefix}   version commit and tag would land on $where — so '$default_branch'"
    echo "${prefix}   would be pushed unchanged and the tag would point off '$default_branch'."
    echo "${prefix}   Resolve with git, then re-run ship:"
    if [[ -n "$current" ]]; then
        echo "${prefix}     git checkout $default_branch && git merge $current   # bring the work onto '$default_branch'"
    fi
    echo "${prefix}     git checkout $default_branch                          # if the work is already on '$default_branch'"
    return 1
}
export -f manifest_assert_release_branch

# Give the default branch an upstream when it has none, after a successful push.
#
# push_changes() below pushes a literal refspec (`git push <remote> <branch>
# <tag>`), which updates refs/remotes/<remote>/<branch> but never writes
# branch.<name>.remote / branch.<name>.merge — git only writes those on a clone
# or an explicit `push -u`. So in a repo that Manifest ships but no human has
# ever pushed by hand, the branch ends up with no upstream: bare `git push` /
# `git pull` fail with "no upstream branch" and `git status` shows no
# ahead/behind. Manifest itself is unaffected (it always passes an explicit
# remote and refspec and never consults the tracking ref) — the cost is entirely
# to the human, who should not have to push once by hand to get a working repo.
#
# Done as a separate config write *after* the push rather than by adding -u to
# the push itself, so the release refspec stays literal and untouched: the
# guarantee that ship pushes exactly the branch it validated
# (manifest_assert_release_branch, the v4.0.0 mishap) is not in play here at all.
#
# Deliberately conservative:
#   - only when the branch has no upstream; an existing one is the user's choice
#   - only for 'origin', or a lone remote when there is no 'origin'. An upstream
#     is single-valued; picking among several named remotes is not ours to guess.
#   - announced in one line, never silent — this writes to the user's git config
#   - never fatal. The push already succeeded and the release is public; failing
#     here would turn a shipped release into a reported failure.
#
# ARGUMENTS:
#   $1 - repo path (default ".")
#   $2 - branch (default ${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main})
# RETURNS: always 0.
manifest_set_upstream_if_absent() {
    local repo="${1:-.}"
    local branch="${2:-${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}}"

    # An upstream already configured is the user's decision — leave it alone.
    if git -C "$repo" config --get "branch.$branch.remote" >/dev/null 2>&1; then
        return 0
    fi

    local remotes remote=""
    remotes="$(git -C "$repo" remote 2>/dev/null)"
    if grep -qx 'origin' <<<"$remotes"; then
        remote="origin"
    elif [ "$(printf '%s\n' "$remotes" | grep -c .)" -eq 1 ]; then
        remote="$(printf '%s\n' "$remotes" | grep .)"
    fi
    [ -n "$remote" ] || return 0

    # Requires the remote-tracking ref the push just updated.
    git -C "$repo" rev-parse --verify -q "refs/remotes/$remote/$branch" >/dev/null 2>&1 || return 0

    if git -C "$repo" branch --set-upstream-to="$remote/$branch" "$branch" >/dev/null 2>&1; then
        echo "   🔗 Set upstream '$branch' → $remote/$branch (it had none; bare git push/pull/status now work)"
    else
        echo "   ⚠️  Could not set upstream for '$branch' (non-fatal — the release is already pushed)"
    fi
    return 0
}
export -f manifest_set_upstream_if_absent

# Per-remote push ledger (§8.1a), read by the ship failure report after a
# failed push_changes. A branch/tag already public on remote #1 must never be
# offered `git reset --hard` just because remote #2 refused.
#   _MANIFEST_CLI_GIT_PUSH_STATUS          success | failed | partial
#                                      ("partial" = at least one remote pushed
#                                      AND at least one did not)
#   _MANIFEST_CLI_GIT_PUSH_REMOTE_RESULTS  one "<remote>|<state>" entry per remote,
#                                      state ∈ success / failed / not_attempted
_MANIFEST_CLI_GIT_PUSH_STATUS=""
_MANIFEST_CLI_GIT_PUSH_REMOTE_RESULTS=()

push_changes() {
    local version="$1"
    local tag_name
    tag_name="$(manifest_release_tag_name "$version")"
    local default_branch="${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}"
    # Config-derived, and it becomes a git argument below (TRACKER §43).
    manifest_git_assert_safe_ref_name "$default_branch" "git.default_branch" || return 1

    # Reset the ledger before anything can fail, so a caller never reads a
    # previous invocation's verdict.
    _MANIFEST_CLI_GIT_PUSH_STATUS="failed"
    _MANIFEST_CLI_GIT_PUSH_REMOTE_RESULTS=()

    echo "🚀 Pushing to all remotes..."

    # Change to project root directory
    cd "$MANIFEST_CLI_PROJECT_ROOT" || {
        echo "❌ Failed to change to project root: $MANIFEST_CLI_PROJECT_ROOT"
        return 1
    }

    # Get list of remotes
    local remotes=$(git remote)
    local pushed_any="false" failed_remote=""

    for remote in $remotes; do
        if [ -n "$failed_remote" ]; then
            # A remote already failed. Record the rest as not_attempted instead
            # of pushing MORE public state after a detected failure — the ledger
            # still names every remote, so the failure report can print a
            # per-remote retry for each one that lacks the release.
            _MANIFEST_CLI_GIT_PUSH_REMOTE_RESULTS+=("${remote}|not_attempted")
            continue
        fi
        echo "   Pushing to $remote..."

        # Push branch and the exact release tag together in one operation.
        if git_retry "📤 Pushing $default_branch branch and $tag_name to $remote" \
                git push --progress "$remote" "$default_branch" "$tag_name"; then
            _MANIFEST_CLI_GIT_PUSH_REMOTE_RESULTS+=("${remote}|success")
            pushed_any="true"
        else
            echo "   ❌ Failed to push to $remote"
            _MANIFEST_CLI_GIT_PUSH_REMOTE_RESULTS+=("${remote}|failed")
            failed_remote="$remote"
        fi
    done

    if [ -n "$failed_remote" ]; then
        if [ "$pushed_any" = "true" ]; then
            _MANIFEST_CLI_GIT_PUSH_STATUS="partial"
        else
            _MANIFEST_CLI_GIT_PUSH_STATUS="failed"
        fi
        return 1
    fi
    _MANIFEST_CLI_GIT_PUSH_STATUS="success"

    # Every remote pushed. The literal refspecs above create no tracking config,
    # so a repo only ever pushed by Manifest would be left with no upstream.
    manifest_set_upstream_if_absent "$MANIFEST_CLI_PROJECT_ROOT" "$default_branch"

    echo "✅ All remotes updated successfully"
    return 0
}

sync_repository() {
    echo "🔄 Syncing with remote..."
    local default_branch="${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}"
    # Config-derived, and it becomes a git argument below (TRACKER §43).
    manifest_git_assert_safe_ref_name "$default_branch" "git.default_branch" || return 1

    # Change to project root directory
    cd "$MANIFEST_CLI_PROJECT_ROOT" || {
        echo "❌ Failed to change to project root: $MANIFEST_CLI_PROJECT_ROOT"
        return 1
    }
    
    # Get list of remotes
    local remotes=$(git remote)
    
    for remote in $remotes; do
        echo "   Syncing with $remote..."
        
        # Use git pull directly (which does fetch + merge in one operation)
        # This reduces SSH connections from 2 to 1 per remote
        if ! git_retry "📥 Syncing with $remote/$default_branch" \
                git pull "$remote" "$default_branch"; then
            echo "   ⚠️  All sync attempts failed for $remote, continuing with local state"
        else
            echo "   ✅ Successfully synced with $remote"
        fi
    done
    
    echo "✅ Repository synced successfully"
    return 0
}

# Explicit checkout scopes; fleet targets a manager commit and its member map.
manifest_revert_dispatch() {
    local scope="${1:-}"
    shift || true
    case "$scope" in
        repo) manifest_revert_repo "$@" ;;
        fleet) manifest_revert_fleet "$@" ;;
        help|--help)
            _render_help "manifest revert <repo|fleet> [target] [-y|--yes] [--dry-run]" \
                "Preview or apply local checkouts at a recorded version." \
                "Scopes" "  repo [<tag>]         Check out a local tag
  fleet [<snapshot>]   Restore a manager commit and its recorded members" \
                "Options" "  --dry-run   Explicit preview; no writes
  -y, --yes   Apply checkouts" ;;
        "")
            _render_help_error "revert requires a scope" "manifest revert <repo|fleet> [target] [-y|--yes] [--dry-run]"
            return 1 ;;
        *)
            _render_help_error "Unknown revert scope: $scope" "manifest revert <repo|fleet> [target] [-y|--yes] [--dry-run]"
            return 1 ;;
    esac
}

manifest_revert_repo() {
    local execution_mode="preview" local_only=false
    local args=() tag=""
    manifest_execution_parse execution_mode local_only args "$@" || return 1
    if [[ "$local_only" == true ]]; then
        log_error "Unknown revert option: --local (tag checkout is already local)"
        return 1
    fi
    set -- "${args[@]}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|help)
                _render_help \
                    "manifest revert repo [<tag>] [-y|--yes] [--dry-run]" \
                    "Preview or check out a local tag in detached HEAD. With no tag, a terminal
lets you select from the ten highest version tags; scripts must name a tag to apply.
This moves the checkout only; published releases and branch history stay intact." \
                    "Options" "  --dry-run   Explicit preview; no checkout or writes
  -y, --yes   Apply the tag checkout" \
                    "Examples" "  manifest revert repo
  manifest revert repo v1.2.3
  manifest revert repo v1.2.3 -y
  git switch -                       # Return to the previous checkout"
                return 0 ;;
            -*) _render_help_error "Unknown revert option: $1" "manifest revert repo [<tag>] [-y|--yes] [--dry-run]"; return 1 ;;
            *)
                if [[ -n "$tag" ]]; then
                    log_error "Expected one tag; unexpected argument: $1"
                    return 1
                fi
                tag="$1"; shift ;;
        esac
    done

    local root
    manifest_repo_scope_require_git "manifest revert repo" || return 1
    root="$(git rev-parse --show-toplevel)" || return 1
    if [[ -z "$tag" ]]; then
        local tags=() candidate selection i
        while IFS= read -r candidate; do
            [[ -z "$candidate" || ${#tags[@]} -ge 10 ]] || tags+=("$candidate")
        done < <(git -C "$root" tag --sort=-version:refname)
        if [[ ${#tags[@]} -eq 0 ]]; then
            log_error "No version tags found"
            return 1
        fi
        echo "Available versions:"
        for i in "${!tags[@]}"; do printf '  %s. %s\n' "$((i+1))" "${tags[$i]}"; done
        if [[ -t 0 ]]; then
            read -r -p "Select version (1-${#tags[@]}) or 'q' to quit: " selection || return 1
            [[ "$selection" != q ]] || { echo "Revert cancelled"; return 0; }
            if [[ ! "$selection" =~ ^([1-9]|10)$ ]] || ! validate_version_selection "$selection" "${#tags[@]}"; then
                log_error "Invalid selection"
                return 1
            fi
            tag="${tags[$((10#$selection-1))]}"
        elif [[ "$execution_mode" == apply ]]; then
            log_error "Name a tag to apply non-interactively: manifest revert repo <tag> -y"
            return 1
        else
            manifest_execution_footer "manifest revert repo <tag> -y"
            return 0
        fi
    fi

    local commit current
    if ! git check-ref-format "refs/tags/$tag" >/dev/null 2>&1 ||
       ! commit="$(git -C "$root" rev-parse --verify "refs/tags/$tag^{commit}" 2>/dev/null)"; then
        log_error "Unknown local commit tag: $tag"
        return 1
    fi
    current="$(git -C "$root" rev-parse --verify HEAD 2>/dev/null)" || return 1
    echo "Repository: $root"
    echo "Current commit: $current"
    echo "Target tag: $tag ($commit)"
    echo "Checkout leaves detached HEAD; local changes that would be overwritten are refused."
    echo "Submodule working trees are left as they are."
    local quoted_tag replay
    printf -v quoted_tag '%q' "$tag"
    replay="manifest revert repo $quoted_tag -y"
    if [[ "$execution_mode" != apply ]]; then
        manifest_execution_preview_header "manifest revert repo $tag"
        manifest_execution_footer "$replay"
        return 0
    fi

    # This local inspection explicitly names the destination commit and creates
    # detached HEAD. Neither an origin nor a current branch identifies its target.
    manifest_execution_require_apply "$execution_mode" "$root" "$replay" "" false false || return 1
    manifest_execution_apply_header
    # Pin the resolved commit: an identically named branch or a moved tag cannot
    # change the destination. Preserve ignored-file and submodule working trees too.
    if ! git -C "$root" checkout --detach --no-overwrite-ignore --no-recurse-submodules "$commit"; then
        log_error "Tag checkout failed; resolve the Git refusal before retrying."
        return 1
    fi
    echo "Checked out $tag ($commit) in detached HEAD. Return with: git switch -"
}

# ---------------------------------------------------------------------------
# Worktree hygiene — prune records, never remove directories
#
# `git worktree prune` deletes only ADMINISTRATIVE records under .git/worktrees
# for worktrees whose directories are already gone. It removes no directory and
# touches no file, so it is safe to run unconditionally and saves the user a
# second cleanup pass.
#
# `git worktree remove` is the opposite and is deliberately NOT called here, at
# any flag, ever. Measured on the canonical repo: prune had zero stale records
# to collect, while 23 MB sat in six LIVE worktrees whose directories all
# existed — every one of them dirty, 18 uncommitted files in total. Reclaiming
# that space therefore requires --force, which destroys those 18 files.
# Deleting a directory another tool is actively using, on someone else's
# machine, to reclaim disk nobody asked about, is precisely the class of action
# TRACKER §3 exists to prevent. So: prune the records, REPORT the directories,
# and let the operator run the removal themselves if they want it.
#
# tests/cleanup_command_scope.bats asserts this file contains no `worktree
# remove` and no `--force`, because this is the one behaviour that must not be
# added later by accident.
# ---------------------------------------------------------------------------

# Count of stale worktree records that a prune would collect. Echoes an integer.
#
# `git worktree prune --verbose` reports on STDERR, not stdout, so `2>/dev/null`
# here silently discarded the entire answer and this always returned 0. Verified
# both ways: with `2>/dev/null` the command substitution is empty even when a
# stale record exists; with `2>&1` it yields the "Removing worktrees/<name>"
# line. Redirect stderr INTO the pipe, never away from it.
manifest_worktree_stale_count() {
    local root="$1"
    local n
    n="$(git -C "$root" worktree prune --dry-run --verbose 2>&1 | grep -c 'Removing' || true)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s' "$n"
}

# Prune stale worktree records. Best-effort: a failure here must never abort a
# cleanup whose other scopes succeeded.
manifest_worktree_prune() {
    local root="$1"
    git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    git -C "$root" worktree prune 2>/dev/null || true
    return 0
}

# Report LIVE worktrees (excluding the main one) into the shared summary as
# `skip` rows — they are found, sized, and explicitly left alone.
#
# Each dirty worktree carries the exact `git worktree remove` command as its
# note, so the operator can act on it deliberately. We never run it.
manifest_worktree_report() {
    local root="$1"
    local group="Git worktrees"
    local main_root line wt_path dirty bytes n_live=0 n_dirty_total=0

    git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    main_root="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)" || return 0

    while IFS= read -r line; do
        case "$line" in
            worktree\ *) wt_path="${line#worktree }" ;;
            *) continue ;;
        esac
        [[ -n "$wt_path" ]] || continue
        [[ "$wt_path" == "$main_root" ]] && continue
        [[ -d "$wt_path" ]] || continue
        n_live=$((n_live + 1))

        dirty="$(git -C "$wt_path" status --porcelain 2>/dev/null | wc -l | tr -d '[:space:]')"
        [[ "$dirty" =~ ^[0-9]+$ ]] || dirty=0
        # du -sk is portable across BSD and GNU; -sb is GNU-only.
        bytes="$(du -sk "$wt_path" 2>/dev/null | awk '{print $1 * 1024}')"
        [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=""

        n_dirty_total=$((n_dirty_total + dirty))
        if [[ "$dirty" -gt 0 ]]; then
            manifest_execution_summary_add skip "$group" \
                "${wt_path#"$main_root"/} ($dirty uncommitted)" "$bytes"
        else
            manifest_execution_summary_add skip "$group" \
                "${wt_path#"$main_root"/}" "$bytes"
        fi
    done < <(git -C "$root" worktree list --porcelain 2>/dev/null)

    local stale
    stale="$(manifest_worktree_stale_count "$root")"
    manifest_execution_summary_note "$group" "$stale stale record(s) to prune"
    if [[ "$n_live" -gt 0 ]]; then
        # One guidance line, not one per worktree: the operator needs to know
        # cleanup will not do this and which command does, not to read the same
        # sentence six times. The command is named in prose rather than emitted
        # per-row so nothing here resembles a call site.
        manifest_execution_summary_note "$group" \
            "$n_live live worktree(s) above are never deleted by cleanup — $n_dirty_total uncommitted file(s) in them"
        manifest_execution_summary_note "$group" \
            "to reclaim that space yourself, see: git worktree list, then git help worktree"
    fi
    return 0
}

export -f manifest_worktree_stale_count manifest_worktree_prune manifest_worktree_report

# PR workflows live in modules/pr/manifest-pr-native.sh
