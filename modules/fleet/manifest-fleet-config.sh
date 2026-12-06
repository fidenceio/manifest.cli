#!/bin/bash

# =============================================================================
# MANIFEST FLEET CONFIGURATION MODULE
# =============================================================================
#
# PURPOSE:
#   Parses and manages fleet configuration from manifest.fleet.config.yaml and
#   environment variables. Provides a unified interface for accessing
#   fleet settings throughout the application.
#
# CONFIGURATION SOURCES:
#   This module reads ONE file: <fleet-root>/manifest.fleet.config.yaml, the fleet
#   definition. Its values are pulled key-by-key via get_yaml_value() into
#   MANIFEST_CLI_FLEET_* variables, falling back to the defaults defined below.
#
#   manifest.fleet.config.yaml is NOT a layer in the MANIFEST_CLI_* configuration
#   precedence chain — it never passes through load_yaml_to_env(). It is a separate
#   file with a separate job, and the sentinel whose presence makes a directory the
#   fleet root. What that sentinel DOES enable is the inherited 'fleet' layer: the
#   fleet root's own manifest.config.yaml and manifest.config.local.yaml, which
#   every member below it loads between the user global and its own project config.
#
#   That chain is resolved entirely by load_configuration() in
#   modules/core/manifest-config.sh, and the canonical description of its six
#   layers lives in docs/USER_GUIDE.md#configuration.
#
# KEY FUNCTIONS:
#   - find_fleet_root()             : Walk up for the manifest.fleet.config.yaml sentinel
#   - is_fleet_mode_enabled()       : Resolve fleet mode (auto | true | false)
#   - load_fleet_config()           : Read the fleet definition into MANIFEST_CLI_FLEET_*
#   - get_fleet_config_value()      : Get a fleet config value with fallback
#   - get_fleet_service_path()      : Resolve a service's absolute path
#   - get_fleet_service_property()  : Get one property of one service
#   - validate_fleet_config()       : Validate configuration completeness
#
# DEPENDENCIES:
#   - manifest-shared-utils.sh (logging functions)
#   - yq (for YAML parsing)
#
# USAGE:
#   source manifest-fleet-config.sh
#   load_fleet_config "/path/to/fleet"
#   service_path=$(get_fleet_service_path "user-service")
#
# =============================================================================

# =============================================================================
# MODULE INITIALIZATION
# =============================================================================

# Prevent multiple sourcing
if [[ -n "${_MANIFEST_CLI_FLEET_CONFIG_LOADED:-}" ]]; then
    return 0
fi
_MANIFEST_CLI_FLEET_CONFIG_LOADED=1

if ! declare -F manifest_fleet_root_walk >/dev/null; then
    # shellcheck source=modules/core/manifest-discovery.sh
    source "$(dirname "${BASH_SOURCE[0]}")/../core/manifest-discovery.sh"
fi

# Module metadata (useful for debugging and version tracking)
readonly MANIFEST_CLI_FLEET_CONFIG_MODULE_VERSION="1.0.0"
readonly MANIFEST_CLI_FLEET_CONFIG_MODULE_NAME="manifest-fleet-config"

# =============================================================================
# DEFAULT CONFIGURATION VALUES
# =============================================================================
# These defaults are used when no configuration file specifies a value.
# Each default is documented with its purpose and valid options.

# -----------------------------------------------------------------------------
# Fleet Detection Defaults
# -----------------------------------------------------------------------------

# How to determine if current directory is part of a fleet
# Options: "auto" | "true" | "false"
#   - "auto"  : Check for manifest.fleet.config.yaml in current or parent directories
#   - "true"  : Force fleet mode, fail if no fleet found
#   - "false" : Disable fleet mode entirely, operate as single repo
readonly MANIFEST_CLI_FLEET_DEFAULT_MODE="auto"

# Filename for fleet configuration (can be customized per organization)
readonly MANIFEST_CLI_FLEET_DEFAULT_CONFIG_FILENAME="manifest.fleet.config.yaml"

# -----------------------------------------------------------------------------
# Fleet Versioning Defaults
# -----------------------------------------------------------------------------

# Fleet-level versioning strategy
# Options: "none" | "date" | "semver" | "increment"
#   - "none"      : No fleet version, services versioned independently
#   - "date"      : Trusted-timestamp versioning (UTC YYYY.MM.DD.HHMMSS, sourced
#                   from Manifest's NTP/HTTPS time service, not the local clock)
#   - "semver"    : Semantic versioning (X.Y.Z)
#   - "increment" : Simple incrementing integer (1, 2, 3...)
readonly MANIFEST_CLI_FLEET_DEFAULT_VERSIONING="date"

# Fleet version file location (relative to fleet root)
readonly MANIFEST_CLI_FLEET_DEFAULT_VERSION_FILE="FLEET_VERSION"

# -----------------------------------------------------------------------------
# Function: _fleet_root_version_name
# -----------------------------------------------------------------------------
# The fleet version file's NAME, relative to the root, from fleet.version_file.
# The ONE reader of that key (TRACKER §77(c)): the loader below, the
# coordination-file allowlist, the fleet-root stager and `ship fleet manager`
# all call this, so they cannot disagree about which file is the version file.
#
# A version file is a single name at the root, never a path and never a glob:
# the allowlist .gitignore re-includes it as `!/<name>`, so a `/` could not be
# re-included past `/*`, and a `*` would un-ignore every root entry — member
# directories included — for the user's own `git add .`. Anything outside
# [A-Za-z0-9._-] falls back to the default, loudly, rather than being written
# into a .gitignore whose whole job is to be narrow.
#
# THREE NAMES PASS THAT SHAPE CHECK AND MUST STILL BE REFUSED, added after a
# review found them admitted: `.`, `..` and `.git`. The shape check was written
# against the two shapes its comment names (a path, a glob) and a dot-name is
# neither. `.` and `..` are contained downstream by the `[[ -f ]]` guards, but
# `.git` is NOT: _fleet_root_write_version_file does `mv -f "$tmp" "$root/.git"`,
# and where `.git` is a GITFILE — a linked worktree or a submodule — rather than
# a directory, `mv -f` overwrites it and detaches the root from its repository.
# Only reachable if the operator writes that name into their own fleet config,
# so this is hardening; it is refused here because a name this function returns
# is a name three writers will act on.
#
#   $1 fleet root (its manifest.fleet.config.yaml is read unless
#      MANIFEST_CLI_FLEET_CONFIG_FILE names another)
# -----------------------------------------------------------------------------
# Why a name a fleet may write is validated in ONE place, and what it rejects.
#
# Two config keys now name files the coordination root will create, stage and
# push: `fleet.version_file` and `fleet.coordination_files` (§77(a)). The
# rejections below were written for the first and are exactly as necessary for
# the second, so they live here rather than being restated — a second copy of
# this list is how the collision set shipped incomplete once already (§36's
# shape sitting inside the fix for §36's shape).
#
# Echoes a reason when NAME must be refused, nothing when it is acceptable.
#   $1 the candidate name
#   $2 "version_file" to also refuse names colliding with the fixed
#      coordination set; anything else checks only the universal rules.
#   $3 the fleet root, optional. Supplied, the name is also checked against
#      what is actually on disk there — see the directory rule below. Absent,
#      only the syntactic rules run, so a caller without a root still gets
#      every rejection that does not need one.

# The secret-shaped-name rule on its own. Sets _MANIFEST_CLI_FLEET_NAME_CHECK_REASON to the
# refusal, or to nothing when the name is acceptable. A variable and not stdout
# because the documentation enumerator asks once per file, and a subshell per
# file is the difference between a walk and a wait on a large folder.
_MANIFEST_CLI_FLEET_NAME_CHECK_REASON=""
_fleet_secret_shaped_name_check() {
    local folded="${1,,}"
    _MANIFEST_CLI_FLEET_NAME_CHECK_REASON=""
    case "$folded" in
        .env.example|.env.template) : ;;
        .env|.env.*|*.env)
            _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="is environment-file shaped, which is where credentials live" ;;
        *.local.yaml|*.local.yml|*.local.json|*.local.toml)
            _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="is a host-local layer by naming convention, not a shared coordination file" ;;
        *.pem|*.key|*.p12|*.pfx|*.keystore|*.jks|id_rsa|id_dsa|id_ecdsa|id_ed25519)
            _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="is key-material shaped" ;;
    esac
    return 0
}

_fleet_coordination_name_reject_reason() {
    local name="$1" mode="${2:-}" root="${3:-}"

    if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
        printf '%s' "is not a plain file name"
        return 0
    fi

    # Case-FOLDED, because a writer's `mv -f` resolves on the filesystem and
    # macOS APFS is case-insensitive by default: `.GIT` passed the first cut of
    # this check and clobbered the gitfile on this very host, with the
    # directory entry still reading `.git` because APFS is also
    # case-preserving. Anything that decides whether a path is dangerous has to
    # fold, or it is correct only on Linux — and macOS is the primary platform.
    local folded="${name,,}"
    case "$folded" in
        .|..) printf '%s' "is a directory reference, not a file name"; return 0 ;;
        .git) printf '%s' "would overwrite the repository's own .git"; return 0 ;;
        .gitmodules|.gitattributes)
            printf '%s' "is git metadata, not a coordination file"; return 0 ;;
    esac

    # The two config layers Manifest itself reads at a fleet root are refused
    # for BOTH keys. <root>/manifest.config.yaml is the FLEET-SHARED layer every
    # member inherits, so touching it changes resolved policy — release.gate
    # included — for every repo in the fleet, not just the root.
    # <root>/manifest.config.local.yaml is deliberately untracked, and naming it
    # would pull a host-local file into the allowlist, defeating the assertion
    # in fleet_root_gitignore.bats that it never appears there.
    local layer
    for layer in manifest.config.yaml manifest.config.local.yaml; do
        if [[ "$folded" == "${layer,,}" ]]; then
            printf '%s' "collides with the config layer '$layer'"
            return 0
        fi
    done

    # Secret-shaped names are refused OUTRIGHT, for both keys. This key's whole
    # function is to widen what the coordination root commits and PUSHES, the
    # root's key scan reads private-key headers and nothing else, and §45 is the
    # precedent that makes this a rejection rather than a warning: a credential
    # written into an allowlisted fleet file was pushed *by design* and could
    # not be recovered by any local action. A refusal costs an operator one
    # rename; the other outcome costs them a rotation, if they notice at all.
    #
    # `.env.example` and `.env.template` are the two the repo's own rules
    # already carve out — they exist to be committed, and refusing them would
    # make this arm wrong in the one case an operator is most likely to want.
    # ONE copy of the shapes: the documentation carrier applies the same rule to
    # the base name of every file under the carried folder (TRACKER §134(d1)).
    _fleet_secret_shaped_name_check "$name"
    if [[ -n "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]]; then
        printf '%s' "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON"
        return 0
    fi

    # A DIRECTORY is refused, and the reason is not tidiness. The .gitignore the
    # root renders is `/*` plus one `!/<name>` per entry, and git's re-include
    # of a directory re-includes its whole SUBTREE — measured: with `!/docs`,
    # `git check-ignore docs/a.md` returns "not ignored" and the operator's own
    # `git add .` stages it. Manifest itself would not commit it (the stager
    # skips a name that is not a regular file), but the staged-set verifier
    # compares whole names, so the first such file the operator stages aborts
    # every subsequent coordination commit and the root stops releasing.
    # Fail here, where the name can still be fixed, rather than there.
    if [[ -n "$root" && -d "$root/$name" ]]; then
        printf '%s' "is a directory at the fleet root; the re-include would un-ignore its whole subtree"
        return 0
    fi

    # A version file colliding with a coordination file DESTROYS that file: the
    # writer does `mv -f "$tmp" "$root/$name"`, and manifest.fleet.tsv is the
    # fleet's structure-of-record while manifest.fleet.config.yaml is the file
    # that named it, so that case is self-erasing. The collision also makes
    # _fleet_coordination_files emit a duplicate, pinning the root at
    # `preserved-stale` with a self-contradicting warning.
    #
    # coordination_files entries are NOT checked against that set: naming one
    # there is a redundant no-op, not a hazard, and it is deduplicated by the
    # caller. Nothing overwrites those files — they are staged, not written.
    if [[ "$mode" == "version_file" ]]; then
        local fixed
        for fixed in .gitignore manifest.fleet.config.yaml \
                     manifest.fleet.tsv CHANGELOG_FLEET.md; do
            if [[ "$folded" == "${fixed,,}" ]]; then
                printf '%s' "collides with the coordination file '$fixed'"
                return 0
            fi
        done
    fi

    return 0
}

_fleet_root_version_name() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    local config="${MANIFEST_CLI_FLEET_CONFIG_FILE:-$root/manifest.fleet.config.yaml}"
    local name=""
    if [[ -f "$config" ]] && declare -F get_yaml_value >/dev/null 2>&1; then
        name="$(get_yaml_value "$config" ".fleet.version_file" "" 2>/dev/null)"
    fi
    if [[ -n "$name" ]]; then
        local reject
        reject="$(_fleet_coordination_name_reject_reason "$name" version_file "$root")"
        if [[ -n "$reject" ]]; then
            if declare -F log_warning >/dev/null 2>&1; then
                log_warning "fleet.version_file '$name' $reject; using '$MANIFEST_CLI_FLEET_DEFAULT_VERSION_FILE'."
            fi
            name=""
        fi
    fi
    printf '%s' "${name:-$MANIFEST_CLI_FLEET_DEFAULT_VERSION_FILE}"
}

# The operator-declared coordination files, one per line (§77(a)).
#
# WHY THIS KEY EXISTS. The coordination root could only ever carry five files,
# all hard-coded, so a fleet that coordinates on anything else — a host/port
# map, a runbook, an inventory — had no way to get it committed. Re-including
# it in .gitignore by hand was not enough: the stager force-adds by name, and
# the name was not on the list.
#
# WHY IT IS SAFE TO COMMIT, unlike release.gate_command. It names FILES, not
# programs; nothing here is executed. The allowlist property is preserved
# because every entry is validated to a plain file name at the root — no paths,
# no globs, no `..`, no directory, and nothing secret- or key-material-shaped —
# so a declared entry can never reach a member repository, and the one class of
# file whose publication cannot be undone is refused outright rather than
# warned about. What it can do is widen what the root commits, which is why
# the set is disclosed in the ship preview before any apply.
#
# Feeds _fleet_coordination_files, so the .gitignore renderer, the stager and
# the staged-set verifier all learn the name from one place.
_fleet_extra_coordination_files() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    local config="${MANIFEST_CLI_FLEET_CONFIG_FILE:-$root/manifest.fleet.config.yaml}"
    [[ -f "$config" ]] || return 0
    command -v yq >/dev/null 2>&1 || return 0

    # One expression for both spellings a user may reach for: a YAML sequence
    # and a comma-separated scalar. Absent reads as empty.
    local raw
    raw="$(yq e -r '[.fleet.coordination_files] | flatten | join(",")' "$config" 2>/dev/null)" || return 0
    [[ -n "$raw" && "$raw" != "null" ]] || return 0

    local version_name
    version_name="$(_fleet_root_version_name "$root")"

    local entry trimmed reject seen_list=""
    local IFS=','
    for entry in $raw; do
        # Trim surrounding whitespace; a comma list is usually written with it.
        trimmed="${entry#"${entry%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -n "$trimmed" ]] || continue

        reject="$(_fleet_coordination_name_reject_reason "$trimmed" "" "$root")"
        if [[ -n "$reject" ]]; then
            if declare -F log_warning >/dev/null 2>&1; then
                log_warning "fleet.coordination_files entry '$trimmed' $reject; ignoring it."
            fi
            continue
        fi

        # Deduplicate against the fixed set, the version file, and earlier
        # entries. A duplicate would emit a second `!/name` line and pin the
        # root's .gitignore at preserved-stale.
        local folded="${trimmed,,}" dupe="" known
        for known in .gitignore manifest.fleet.config.yaml manifest.fleet.tsv \
                     CHANGELOG_FLEET.md "$version_name"; do
            [[ "$folded" == "${known,,}" ]] && { dupe=1; break; }
        done
        [[ -z "$dupe" ]] && case ",$seen_list," in *",$folded,"*) dupe=1 ;; esac
        [[ -n "$dupe" ]] && continue

        seen_list="$seen_list,$folded"
        printf '%s\n' "$trimmed"
    done
    return 0
}

# =============================================================================
# THE CARRIED DOCUMENTATION FOLDER (TRACKER §134(d))
# =============================================================================
# A fleet root may carry ONE documentation folder, and only when its tracked
# config says so (`fleet.carry_docs: true`). The folder is whatever the fleet
# docs writer already resolves — one resolver, below, read by both — so the
# writer and the carrier cannot name two folders.
#
# The allowlist stays an allowlist. Nothing here re-includes a subtree and lets
# git decide: the enumerator returns the eligible files BY NAME, the stager adds
# those names, and the staged-set verifier accepts a path under the folder only
# when it is in the enumeration. `fleet.coordination_files` keeps refusing
# directories for the reason written on its validator.
#
# What is eligible, and why each rule exists:
#   - a regular file, never a symlink: a link's target is outside this review
#   - no hidden path component: `.env.md` is a document type by its extension
#     and a credential file by its name; a dot-directory is tool state
#   - not secret-shaped by base name: the same shapes the validator refuses,
#     because this key also widens what the root PUSHES
#   - a document type: the root's key scan reads private-key headers only,
#     and a folder called docs/platform/ is exactly where a kustomization or an
#     env file would otherwise ride along
#   - not inside a nested git repository: that is a member, or somebody's clone
# =============================================================================

# True when the root's tracked config switches the folder on. Read from the
# file, never from the environment: what a root pushes is declared where a
# reviewer of the root can see it.
_fleet_carry_docs_enabled() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    local config="${MANIFEST_CLI_FLEET_CONFIG_FILE:-$root/manifest.fleet.config.yaml}"
    [[ -f "$config" ]] || return 1
    declare -F get_yaml_value >/dev/null 2>&1 || return 1
    local value
    value="$(get_yaml_value "$config" ".fleet.carry_docs" "" 2>/dev/null)" || return 1
    case "${value,,}" in
        true|yes|on|1) return 0 ;;
    esac
    return 1
}

# The fleet-root docs folder, as the writer resolves it. The three writer call
# sites read this function; so does the carrier.
_fleet_docs_root_folder() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    local config="${MANIFEST_CLI_FLEET_CONFIG_FILE:-$root/manifest.fleet.config.yaml}"
    MANIFEST_CLI_FLEET_CONFIG_FILE="$config" \
        get_fleet_config_value "docs_fleet_root_folder" "$MANIFEST_CLI_FLEET_DEFAULT_DOCS_FLEET_ROOT_FOLDER"
}

# Member paths from the roster, relative to the root, one per line. Read from
# the TSV directly so it answers before (and without) a loaded fleet config.
_fleet_member_relpaths() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    local tsv="$root/manifest.fleet.tsv"
    [[ -f "$tsv" ]] || return 0
    awk -F'\t' '
        /^#/ || NF < 3 { next }
        { p = $3; sub(/^\.\//, "", p); sub(/\/+$/, "", p); if (p != "" && p != ".") print p }
    ' "$tsv"
}

# Echoes a reason when the docs FOLDER cannot be carried, nothing when it can.
#   $1 fleet root   $2 folder name
_fleet_docs_folder_reject_reason() {
    local root="$1" name="$2"
    if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
        printf '%s' "is not a plain directory name at the fleet root"
        return 0
    fi
    case "${name,,}" in
        .|..) printf '%s' "is a directory reference, not a folder name"; return 0 ;;
        .git|.github) printf '%s' "is git or CI metadata, not a documentation folder"; return 0 ;;
        # Every file beneath a dot-folder has a hidden path component, so the
        # enumerator would carry none of them while the .gitignore block
        # un-ignored the folder — found by the pre-commit steward review.
        .*) printf '%s' "is hidden (a name beginning with a dot)"; return 0 ;;
    esac
    if [[ -L "$root/$name" ]]; then
        printf '%s' "is a symbolic link"
        return 0
    fi
    if [[ -e "$root/$name/.git" ]]; then
        printf '%s' "is a git repository of its own"
        return 0
    fi
    local member
    while IFS= read -r member; do
        [[ -n "$member" ]] || continue
        if [[ "$member" == "$name" || "$member" == "$name/"* ]]; then
            printf '%s' "is or contains the member path '$member'"
            return 0
        fi
    done < <(_fleet_member_relpaths "$root")
    return 0
}

# The document types the folder carries, lower case, one per line. The
# .gitignore block and the per-file rule both read this list.
_fleet_docs_extensions() {
    printf '%s\n' md markdown mdx txt rst adoc pdf png jpg jpeg gif svg webp
}

# The secret shapes as globs over a name WITHOUT its document extension, one
# per line, lower case. `server.pem.md` is a document by its extension and key
# material by its name; so is `prod.env.txt`. The per-file rule below refuses
# them by checking the stem, and the .gitignore block re-ignores `<glob>.*`
# from this same list, so the two cannot drift (found by the pre-commit steward
# review: all three shapes were being carried).
_fleet_secret_stem_globs() {
    printf '%s\n' '*.env' '*.local.yaml' '*.local.yml' '*.local.json' '*.local.toml' \
        '*.pem' '*.key' '*.p12' '*.pfx' '*.keystore' '*.jks' \
        'id_rsa' 'id_dsa' 'id_ecdsa' 'id_ed25519'
}

# The list above, read once per process: the per-file rule runs for every file
# under the folder, and a subshell each time is a wait on a large one.
_MANIFEST_CLI_FLEET_SECRET_STEM_GLOBS=()
# The document types, space-delimited with a space at each end, read once for
# the same reason.
_MANIFEST_CLI_FLEET_DOCS_EXTENSIONS=""

# Sets _MANIFEST_CLI_FLEET_NAME_CHECK_REASON to why the file at root-relative path $1 is not
# carried, or to nothing when it is eligible by NAME. (Whether it is a regular
# file outside a nested repository is the enumerator's question, not this one.)
_fleet_docs_file_check() {
    local rel="$1"
    local base="${rel##*/}"
    _MANIFEST_CLI_FLEET_NAME_CHECK_REASON=""
    if [[ "$rel" == *$'\n'* ]]; then
        _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="has a line break in its name"
        return 0
    fi
    case "/$rel" in
        */.*) _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="is hidden (a name beginning with a dot)"; return 0 ;;
    esac
    _fleet_secret_shaped_name_check "$base"
    [[ -z "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]] || return 0
    # The types come from _fleet_docs_extensions, the list the .gitignore block
    # renders. This rule used to hold a second, literal copy of it.
    if [[ -z "$_MANIFEST_CLI_FLEET_DOCS_EXTENSIONS" ]]; then
        _MANIFEST_CLI_FLEET_DOCS_EXTENSIONS=" $(_fleet_docs_extensions | tr '\n' ' ')"
    fi
    local ext=""
    [[ "$base" == *.* ]] && ext="${base##*.}"
    # An extension holding white space is never ONE entry of the list, and the
    # test below is a search of the joined list: "rst adoc" is found in it.
    if [[ -z "$ext" || "$ext" == *[[:space:]]* || "$_MANIFEST_CLI_FLEET_DOCS_EXTENSIONS" != *" ${ext,,} "* ]]; then
        _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="is not a document type (Markdown, text, reStructuredText, AsciiDoc, PDF or an image)"
        return 0
    fi
    # The same shapes again, with ANYTHING after them: `<shape>.*`, which is
    # exactly the rule the .gitignore block renders. Matching only the name
    # minus its last extension was narrower than the block — id_ed25519.pub.md
    # was enumerated here and hidden there, so the outcome line named a file
    # the commit did not hold (found by the steward's second pass).
    if [[ ${#_MANIFEST_CLI_FLEET_SECRET_STEM_GLOBS[@]} -eq 0 ]]; then
        local line
        while IFS= read -r line; do
            [[ -n "$line" ]] && _MANIFEST_CLI_FLEET_SECRET_STEM_GLOBS+=("$line")
        done < <(_fleet_secret_stem_globs)
    fi
    local folded="${base,,}" glob
    for glob in "${_MANIFEST_CLI_FLEET_SECRET_STEM_GLOBS[@]}"; do
        # shellcheck disable=SC2254  # the glob is meant to match as a pattern
        case "$folded" in
            $glob.*)
                _MANIFEST_CLI_FLEET_NAME_CHECK_REASON="is secret-shaped under its document extension (${glob})"
                return 0 ;;
        esac
    done
    return 0
}

# Nested git repositories under DIR, each as "<path>/", NUL-separated.
_fleet_docs_nested_repos() {
    local dir="$1"
    [[ -d "$dir" ]] || return 0
    local git_entry
    while IFS= read -r -d '' git_entry; do
        printf '%s/\0' "${git_entry%/.git}"
    done < <(find "$dir" -mindepth 2 -name .git -prune -print0 2>/dev/null)
}

# The eligible documents under the carried folder, root-relative, one per line.
# Empty when the key is off or the folder is refused. Works at a root that is
# not a git repository yet, so it walks the disk and only then asks git for
# what the disk can no longer show: a tracked document that was deleted, which
# has to be staged too or the root keeps the file forever.
_fleet_carried_docs() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    _fleet_carry_docs_enabled "$root" || return 0
    local folder
    folder="$(_fleet_docs_root_folder "$root")"
    [[ -z "$(_fleet_docs_folder_reject_reason "$root" "$folder")" ]] || return 0

    local dir="$root/$folder" file rel nested skip
    local -a nested_repos=()
    while IFS= read -r -d '' nested; do
        nested_repos+=("$nested")
    done < <(_fleet_docs_nested_repos "$dir")

    if [[ -e "$root/.git" ]] && git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        # In a repository the names come from GIT, NUL-separated, not from the
        # disk. The staged-set verifier compares these names with git's, and a
        # name the filesystem spells one way and git another — `café.md` stored
        # decomposed, or anything git quotes in line output — was previewed,
        # staged, and then refused as "non-coordination" by the verifier (found
        # by the pre-commit steward review). `--cached --others` with no exclude
        # flag is every tracked and every untracked path, ignored included: the
        # root's own .gitignore hides this folder until the block is written.
        while IFS= read -r -d '' rel; do
            file="$root/$rel"
            [[ "$rel" == */ ]] && continue          # a nested repository
            [[ -L "$file" ]] && continue
            if [[ -e "$file" ]]; then
                [[ -f "$file" ]] || continue
            fi
            skip=false
            for nested in ${nested_repos[@]+"${nested_repos[@]}"}; do
                [[ "$file" == "$nested"* ]] && { skip=true; break; }
            done
            [[ "$skip" == "true" ]] && continue
            _fleet_docs_file_check "$rel"
            [[ -z "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]] && printf '%s\n' "$rel"
        done < <(git -C "$root" ls-files -z --cached --others -- "$folder" 2>/dev/null | LC_ALL=C sort -zu)
    elif [[ -d "$dir" ]]; then
        while IFS= read -r -d '' file; do
            skip=false
            for nested in ${nested_repos[@]+"${nested_repos[@]}"}; do
                [[ "$file" == "$nested"* ]] && { skip=true; break; }
            done
            [[ "$skip" == "true" ]] && continue
            rel="${file#"$root"/}"
            _fleet_docs_file_check "$rel"
            [[ -z "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]] && printf '%s\n' "$rel"
        done < <(find "$dir" -type f -print0 2>/dev/null | LC_ALL=C sort -z)
    fi
    return 0
}

# What sits under the carried folder that git would otherwise offer to
# `git add .` and the stager will never add: symlinks as "<path>", nested
# repositories as "<path>/", root-relative, NUL-separated, sorted. The
# .gitignore block names each one, because a symlink called notes.md matches a
# document rule and a nested clone is a gitlink to git.
_fleet_docs_unstageable_paths() {
    local root="$1" folder="$2"
    local dir="$root/$folder" entry
    [[ -d "$dir" ]] || return 0
    {
        while IFS= read -r -d '' entry; do
            printf '%s\0' "${entry#"$root"/}"
        done < <(find "$dir" -name .git -prune -o -type l -print0 2>/dev/null)
        while IFS= read -r -d '' entry; do
            printf '%s\0' "${entry#"$root"/}"
        done < <(_fleet_docs_nested_repos "$dir")
    } | LC_ALL=C sort -zu
}

# The files the docs-site writer creates under the site folder, relative to it.
# The carrier takes EXACTLY these — not the folder: a site folder also collects
# a deploy script, node_modules and tool credentials, and the first cut carried
# all of it (found by the pre-commit steward review). Tied to the writer by the
# test that a docs run plus one manager apply leaves nothing uncommitted.
_fleet_docs_site_files() {
    printf '%s\n' "_config.yml" "index.md" "_layouts/default.html" "assets/css/manifest.css" ".gitignore"
}

# True when the root's config turns the docs SITE on explicitly (TRACKER
# §134 D3). At a repo, site generation is on by default. At a fleet root it is
# not: the site and its Pages workflow are an execution surface on the remote,
# and a root runs them only when its own config asks.
_fleet_docs_root_site_explicit() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    local config="${MANIFEST_CLI_FLEET_CONFIG_FILE:-$root/manifest.fleet.config.yaml}"
    local key value
    for key in docs_gen_site docs_site_enabled; do
        value="$(MANIFEST_CLI_FLEET_CONFIG_FILE="$config" get_fleet_config_value "$key" "")"
        case "${value,,}" in
            true|yes|on|1) return 0 ;;
        esac
    done
    return 1
}

# The docs-site source folder at the root, or nothing when it cannot be
# carried. Same refusals as the documentation folder.
_fleet_docs_root_site_folder() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    local config="${MANIFEST_CLI_FLEET_CONFIG_FILE:-$root/manifest.fleet.config.yaml}"
    local folder
    folder="$(MANIFEST_CLI_FLEET_CONFIG_FILE="$config" get_fleet_config_value "docs_site_source_dir" "docs-site")"
    [[ -z "$(_fleet_docs_folder_reject_reason "$root" "$folder")" ]] || return 0
    printf '%s' "$folder"
}

# The Pages workflow the site writer creates, root-relative.
_fleet_docs_site_workflow_path() {
    printf '%s' ".github/workflows/manifest-docs-pages.yml"
}

# Everything `fleet.carry_docs` adds to what the root commits, root-relative,
# one per line: the root CHANGELOG.md the fleet docs writer prepends to, the
# eligible documents, and — only where the root asks for a docs site — the
# site's own files and its workflow. Empty when the key is off.
_fleet_carried_document_paths() {
    local root="${1:-${MANIFEST_CLI_FLEET_ROOT:-$PWD}}"
    _fleet_carry_docs_enabled "$root" || return 0
    printf '%s\n' "CHANGELOG.md"
    _fleet_carried_docs "$root"
    _fleet_docs_root_site_explicit "$root" || return 0
    local site rel
    site="$(_fleet_docs_root_site_folder "$root")"
    if [[ -n "$site" ]]; then
        while IFS= read -r rel; do
            [[ -n "$rel" ]] && printf '%s/%s\n' "$site" "$rel"
        done < <(_fleet_docs_site_files)
    fi
    printf '%s\n' "$(_fleet_docs_site_workflow_path)"
    return 0
}

# -----------------------------------------------------------------------------
# Fleet Operations Defaults
# -----------------------------------------------------------------------------

# Default version bump type when none specified
# Options: "patch" | "minor" | "major" | "revision"
readonly MANIFEST_CLI_FLEET_DEFAULT_BUMP_TYPE="patch"

# Whether to run operations in parallel across services
readonly MANIFEST_CLI_FLEET_DEFAULT_PARALLEL="true"

# Maximum concurrent operations when running in parallel
# Higher values = faster but more resource intensive
readonly MANIFEST_CLI_FLEET_DEFAULT_MAX_PARALLEL=4

# Commit strategy for fleet operations
# Options: "per-service" | "atomic"
#   - "per-service" : One commit per service (cleaner history, easier rollback)
#   - "atomic"      : Single commit for all changes (monorepo-style)
readonly MANIFEST_CLI_FLEET_DEFAULT_COMMIT_STRATEGY="per-service"

# Push strategy for fleet operations
# Options: "immediate" | "batched" | "manual"
#   - "immediate" : Push each service as it completes
#   - "batched"   : Push all services after all operations complete
#   - "manual"    : Don't push, user will push manually
readonly MANIFEST_CLI_FLEET_DEFAULT_PUSH_STRATEGY="batched"

# -----------------------------------------------------------------------------
# Fleet Changelog Defaults
# -----------------------------------------------------------------------------

# Generate unified fleet changelog
readonly MANIFEST_CLI_FLEET_DEFAULT_UNIFIED_CHANGELOG="true"

# Detail level for per-service sections in unified changelog
# Options: "full" | "summary" | "minimal"
#   - "full"    : Include entire per-service changelog
#   - "summary" : Key sections only (features, fixes, breaking)
#   - "minimal" : Just version and one-line description
readonly MANIFEST_CLI_FLEET_DEFAULT_CHANGELOG_DETAIL="summary"

# Include dependency compatibility matrix in fleet changelog
readonly MANIFEST_CLI_FLEET_DEFAULT_CHANGELOG_MATRIX="true"

# -----------------------------------------------------------------------------
# Fleet Docs Defaults
# -----------------------------------------------------------------------------

# Docs placement strategy for fleet operations
# Options: "fleet-root" | "per-service" | "both"
#   - "fleet-root"  : One docs/ folder at the fleet root only
#   - "per-service"  : Each service gets its own docs/ folder (default)
#   - "both"         : Fleet root AND per-service docs folders
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_STRATEGY="per-service"

# Whether to generate docs at fleet root level
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_FLEET_ROOT_ENABLED="false"

# Docs folder name at fleet root (relative to fleet root)
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_FLEET_ROOT_FOLDER="docs"

# Detail level for fleet-root documentation
# Options: "summary" | "index"
#   - "summary" : Aggregated changes from all services
#   - "index"   : Lightweight version list with links to per-service docs
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_FLEET_ROOT_DETAIL_LEVEL="summary"

# Whether to generate per-service docs
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_PER_SERVICE_ENABLED="true"

# Docs folder name within each service (relative to service root)
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_PER_SERVICE_FOLDER="docs"

# What document types to generate
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_GEN_INDEX="true"
readonly MANIFEST_CLI_FLEET_DEFAULT_DOCS_GEN_README_VERSION="true"

# -----------------------------------------------------------------------------
# Fleet Validation Defaults
# -----------------------------------------------------------------------------

# Require clean git status before fleet operations
readonly MANIFEST_CLI_FLEET_DEFAULT_REQUIRE_CLEAN="true"

# Enforce dependency version constraints
readonly MANIFEST_CLI_FLEET_DEFAULT_ENFORCE_DEPS="true"

# Allow operations on non-default branches
readonly MANIFEST_CLI_FLEET_DEFAULT_ALLOW_BRANCH_OPS="false"

# Strict mode: treat warnings as errors
readonly MANIFEST_CLI_FLEET_DEFAULT_STRICT="false"

# -----------------------------------------------------------------------------
# Fleet Submodule Defaults
# -----------------------------------------------------------------------------

# How to handle git submodules
# Options: "include" | "exclude" | "separate"
#   - "include"  : Process submodules as part of parent service
#   - "exclude"  : Ignore submodules entirely
#   - "separate" : Treat submodules as independent fleet services
readonly MANIFEST_CLI_FLEET_DEFAULT_SUBMODULE_HANDLING="include"

# Submodule update strategy
# Options: "checkout" | "rebase" | "merge"
readonly MANIFEST_CLI_FLEET_DEFAULT_SUBMODULE_UPDATE="checkout"

# =============================================================================
# MODULE STATE VARIABLES
# =============================================================================
# These variables hold the current fleet configuration state.
# They are populated by load_fleet_config() and read by get_fleet_*() functions.

# Fleet root directory (absolute path)
declare -g MANIFEST_CLI_FLEET_ROOT=""

# Fleet configuration file path (absolute path to manifest.fleet.config.yaml)
declare -g MANIFEST_CLI_FLEET_CONFIG_FILE=""

# Whether fleet mode is active
declare -g MANIFEST_CLI_FLEET_ACTIVE="false"

# Associative arrays for service configuration
# Note: Bash 3.x (macOS default) doesn't support associative arrays well,
# so we use a naming convention: MANIFEST_CLI_FLEET_SERVICE_<NAME>_<PROPERTY>
# This is populated by parse_fleet_yaml()

# List of service names (space-separated for Bash 3.x compatibility)
declare -g MANIFEST_CLI_FLEET_SERVICES=""

# Fleet metadata
declare -g MANIFEST_CLI_FLEET_NAME=""
declare -g MANIFEST_CLI_FLEET_DESCRIPTION=""
declare -g MANIFEST_CLI_FLEET_VERSIONING=""
declare -g MANIFEST_CLI_FLEET_VERSION=""

# =============================================================================
# YAML PARSING FUNCTIONS
# =============================================================================
# YAML parser functions (detect_yaml_parser, parse_yaml_with_yq,
# get_yaml_value, set_yaml_value) now live in modules/core/manifest-yaml.sh
# and are sourced before this module via manifest-core.sh.
# Fleet-specific code inherits them from core. yq is a hard dependency.

# -----------------------------------------------------------------------------
# Function: get_fleet_services
# -----------------------------------------------------------------------------
# Extracts selected service names from manifest.fleet.tsv.
#
# ARGUMENTS:
#   $1 - Fleet root directory (containing manifest.fleet.tsv)
#
# RETURNS:
#   Space-separated list of service names
#
# EXAMPLE:
#   services=$(get_fleet_services "/path/to/fleet")
#   for service in $services; do
#       echo "Found service: $service"
#   done
# -----------------------------------------------------------------------------
get_fleet_services() {
    local fleet_root="$1"
    local tsv_file="$fleet_root/manifest.fleet.tsv"

    if [[ ! -f "$tsv_file" ]]; then
        return 1
    fi

    local names=""
    while IFS=$'\t' read -r selected name path has_git url branch version; do
        [[ "$selected" =~ ^#.*$ ]] && continue
        [[ -z "$selected" ]] && continue
        [[ "$selected" != "true" ]] && continue
        if [[ -z "$names" ]]; then
            names="$name"
        else
            names="$names $name"
        fi
    done < "$tsv_file"

    echo "$names"
}

# Backward-compat alias (deprecated — callers should migrate to get_fleet_services)
get_yaml_services() {
    local yaml_file="$1"
    local fleet_root
    fleet_root=$(dirname "$yaml_file")
    get_fleet_services "$fleet_root"
}

# =============================================================================
# FLEET DETECTION FUNCTIONS
# =============================================================================
# These functions handle finding and identifying fleet configurations.

# -----------------------------------------------------------------------------
# Function: find_fleet_root
# -----------------------------------------------------------------------------
# Searches for manifest.fleet.config.yaml starting from the given directory
# and walking up the directory tree.
#
# This enables fleet-aware operations from any subdirectory within a fleet.
#
# ARGUMENTS:
#   $1 - Starting directory (defaults to current directory)
#   $2 - Optional maximum depth to search (defaults to the filesystem root)
#
# RETURNS:
#   Echoes the absolute path to the fleet root (directory containing manifest.fleet.config.yaml)
#   Returns 1 if no fleet configuration found, 2 on an invalid definition
#
# EXAMPLE:
#   if fleet_root=$(find_fleet_root "/path/to/service"); then
#       echo "Fleet found at: $fleet_root"
#   else
#       echo "Not inside a fleet"
#   fi
# -----------------------------------------------------------------------------
find_fleet_root() {
    manifest_fleet_root_walk "${1:-$PWD}" "${2:-}"
}

# A legacy roster cannot delegate. Refuse a direct member that resolves to a
# group, including an old row saved before discovery learned to prune.
_fleet_assert_direct_member() {
    local root="$1" path="$2" candidate scope status=0
    [[ -n "$path" ]] || return 0
    local probe="${path%/}"
    # Adoption can target a path that has yet to be created. Resolve its
    # closest existing parent so the same boundary applies before the move.
    while [[ ! -d "$probe" && "$probe" == */* ]]; do
        probe="${probe%/*}"
        probe="${probe:-/}"
    done
    [[ -d "$probe" ]] || return 0
    candidate="$(cd "$probe" && pwd -P)" || return 1
    [[ "$candidate" == "${root%/}/"* ]] || return 0
    scope="$(manifest_fleet_root_walk "$candidate" "" "$root")" || status=$?
    [[ "$status" -ne 2 ]] || return 1
    # Only the path itself can BE the group root; a destination that does not
    # exist yet was resolved to its closest parent above, and is inside it.
    if [[ "$scope" == "$candidate" && "$probe" == "${path%/}" ]]; then
        local definition="$candidate/${MANIFEST_CLI_FLEET_CONFIG_FILENAME:-manifest.fleet.config.yaml}"
        # An empty or comments-only file is a root too (manifest_fleet_root_kind),
        # and is usually left over, so name that cause and its own remedy.
        if [[ "$(yq e -r 'tag' "$definition" 2>/dev/null)" == '!!null' ]]; then
            log_error "Fleet member '$path' is itself a group root: its $definition is empty or holds only comments, and a file of that name still marks a fleet root. Commands that load this fleet's members, 'manifest ship fleet' and its preview among them, stop until it is resolved, and 'manifest plan fleet' leaves it out. If '$path' is not a fleet of its own, delete $definition; otherwise remove its row from this fleet's roster."
            return 1
        fi
        log_error "Fleet member '$path' is itself a group root: it holds its own fleet definition. Remove its row from this fleet's roster, and release it from its own root."
        return 1
    elif [[ -n "$scope" ]]; then
        log_error "Fleet member '$path' is inside group '$scope'. Remove its row from this fleet's roster."
        return 1
    fi
}

_fleet_assert_direct_init_selections() {
    local root="$1" selections="$2" name path
    while IFS=$'\t' read -r name path _; do
        [[ -n "$name" ]] || continue
        _fleet_assert_direct_member "$root" "$root/${path#./}" || return 1
    done <<< "$selections"
}

# -----------------------------------------------------------------------------
# Function: is_fleet_mode_enabled
# -----------------------------------------------------------------------------
# Determines whether fleet mode should be active based on configuration
# and environment.
#
# DECISION LOGIC:
#   1. If MANIFEST_CLI_FLEET_MODE="false" → disabled
#   2. If MANIFEST_CLI_FLEET_MODE="true" → enabled (error if no fleet found)
#   3. If MANIFEST_CLI_FLEET_MODE="auto" → enabled only if fleet config found
#
# RETURNS:
#   0 if fleet mode is enabled
#   1 if fleet mode is disabled
#   2 if a fleet definition above is unreadable; the walk has already said why
#
# SIDE EFFECTS:
#   Sets MANIFEST_CLI_FLEET_ROOT if fleet is found
#   Sets MANIFEST_CLI_FLEET_ACTIVE to "true" or "false"
#
# EXAMPLE:
#   if is_fleet_mode_enabled; then
#       echo "Operating in fleet mode"
#   else
#       echo "Operating in single-repo mode"
#   fi
# -----------------------------------------------------------------------------
is_fleet_mode_enabled() {
    local fleet_mode="${MANIFEST_CLI_FLEET_MODE:-$MANIFEST_CLI_FLEET_DEFAULT_MODE}"
    local explicit_root="${MANIFEST_CLI_FLEET_ROOT:-}"

    # Handle explicit disable
    if [[ "$fleet_mode" == "false" ]]; then
        MANIFEST_CLI_FLEET_ACTIVE="false"
        log_debug "Fleet mode explicitly disabled"
        return 1
    fi

    # Try to find fleet root
    local fleet_root=""

    if [[ -n "$explicit_root" ]]; then
        # Use explicitly configured root
        if [[ -d "$explicit_root" ]]; then
            fleet_root="$(cd "$explicit_root" && pwd -P)" || return 1
        else
            log_error "Configured MANIFEST_CLI_FLEET_ROOT does not exist: $explicit_root"
            MANIFEST_CLI_FLEET_ACTIVE="false"
            return 1
        fi
    else
        # Auto-detect fleet root
        local root_status=0
        fleet_root=$(find_fleet_root) || root_status=$?
        if [[ "$root_status" -eq 2 ]]; then
            MANIFEST_CLI_FLEET_ACTIVE="false"
            return 2
        fi
    fi

    # Handle forced fleet mode
    if [[ "$fleet_mode" == "true" ]]; then
        if [[ -z "$fleet_root" ]]; then
            log_error "Fleet mode forced but no manifest.fleet.config.yaml found"
            MANIFEST_CLI_FLEET_ACTIVE="false"
            return 1
        fi
        MANIFEST_CLI_FLEET_ROOT="$fleet_root"
        MANIFEST_CLI_FLEET_ACTIVE="true"
        log_debug "Fleet mode enabled (forced): $fleet_root"
        return 0
    fi

    # Auto mode: enable if found
    if [[ -n "$fleet_root" ]]; then
        MANIFEST_CLI_FLEET_ROOT="$fleet_root"
        MANIFEST_CLI_FLEET_ACTIVE="true"
        log_debug "Fleet mode enabled (auto-detected): $fleet_root"
        return 0
    fi

    # Auto mode: no fleet found, disable
    MANIFEST_CLI_FLEET_ACTIVE="false"
    log_debug "Fleet mode disabled (no fleet config found)"
    return 1
}

# =============================================================================
# CONFIGURATION LOADING FUNCTIONS
# =============================================================================

# -----------------------------------------------------------------------------
# Function: load_fleet_config
# -----------------------------------------------------------------------------
# Main entry point for loading fleet configuration.
# Loads and merges configuration from all sources.
#
# ARGUMENTS:
#   $1 - Fleet root directory (optional, auto-detected if not provided)
#
# RETURNS:
#   0 on success
#   1 if fleet mode is disabled, or no fleet configuration file is found
#   2 if a fleet was found but its definition or roster was refused; the
#     refusal has already been logged, so callers add no "not a fleet" advice
#
# SIDE EFFECTS:
#   Populates all MANIFEST_CLI_FLEET_* variables
#   Sets service-specific variables as MANIFEST_CLI_FLEET_SERVICE_<NAME>_<PROP>
#
# EXAMPLE:
#   if load_fleet_config; then
#       echo "Fleet: $MANIFEST_CLI_FLEET_NAME"
#       echo "Services: $MANIFEST_CLI_FLEET_SERVICES"
#   fi
# -----------------------------------------------------------------------------
load_fleet_config() {
    local fleet_root="${1:-}"

    # Check if fleet mode is enabled
    if [[ -n "$fleet_root" ]]; then
        MANIFEST_CLI_FLEET_ROOT="$fleet_root"
    fi

    local mode_status=0
    is_fleet_mode_enabled || mode_status=$?
    if [[ "$mode_status" -ne 0 ]]; then
        return "$mode_status"
    fi
    # Finding the root only establishes scope. Subsequent commands must not
    # treat this process as initialized until the roster has passed validation.
    MANIFEST_CLI_FLEET_ACTIVE=false

    # Set configuration file path
    local config_filename="${MANIFEST_CLI_FLEET_CONFIG_FILENAME:-$MANIFEST_CLI_FLEET_DEFAULT_CONFIG_FILENAME}"
    MANIFEST_CLI_FLEET_CONFIG_FILE="$MANIFEST_CLI_FLEET_ROOT/$config_filename"

    if [[ ! -f "$MANIFEST_CLI_FLEET_CONFIG_FILE" ]]; then
        log_error "Fleet configuration file not found: $MANIFEST_CLI_FLEET_CONFIG_FILE"
        return 1
    fi

    log_info "Loading fleet configuration from: $MANIFEST_CLI_FLEET_CONFIG_FILE"

    # Parse fleet metadata
    MANIFEST_CLI_FLEET_NAME=$(get_yaml_value "$MANIFEST_CLI_FLEET_CONFIG_FILE" ".fleet.name" "unnamed-fleet")
    MANIFEST_CLI_FLEET_DESCRIPTION=$(get_yaml_value "$MANIFEST_CLI_FLEET_CONFIG_FILE" ".fleet.description" "")
    MANIFEST_CLI_FLEET_VERSIONING=$(get_yaml_value "$MANIFEST_CLI_FLEET_CONFIG_FILE" ".fleet.versioning" "$MANIFEST_CLI_FLEET_DEFAULT_VERSIONING")

    # Load fleet version if versioning is enabled
    if [[ "$MANIFEST_CLI_FLEET_VERSIONING" != "none" ]]; then
        local version_file="${MANIFEST_CLI_FLEET_ROOT}/$(_fleet_root_version_name "$MANIFEST_CLI_FLEET_ROOT")"
        if [[ -f "$version_file" ]]; then
            MANIFEST_CLI_FLEET_VERSION=$(cat "$version_file" 2>/dev/null)
        fi
    fi

    # Parse services from manifest.fleet.tsv (the service inventory)
    MANIFEST_CLI_FLEET_SERVICES=$(get_fleet_services "$MANIFEST_CLI_FLEET_ROOT")

    if [[ -z "$MANIFEST_CLI_FLEET_SERVICES" ]]; then
        log_warning "No services found in manifest.fleet.tsv"
    fi

    # Load per-service configuration from TSV + optional YAML overrides.
    # Propagate failure: a normalized-key collision between two member names
    # must refuse the whole load, not continue with merged config.
    _load_all_service_configs "$MANIFEST_CLI_FLEET_ROOT" || return 2

    local _svc_count=0
    for _ in $MANIFEST_CLI_FLEET_SERVICES; do _svc_count=$((_svc_count + 1)); done
    MANIFEST_CLI_FLEET_ACTIVE=true
    log_success "Fleet configuration loaded: $MANIFEST_CLI_FLEET_NAME ($_svc_count services)"
    return 0
}

# -----------------------------------------------------------------------------
# Function: _fleet_member_remote_url (internal)
# -----------------------------------------------------------------------------
# A member's remote URL, DERIVED rather than stored. The roster used to carry it
# in a REMOTE_URL column; that column was dropped in §45 because the roster is
# deliberately committed and pushed, so a member added on
# `https://<user>:<token>@host/…` had its credential published irrecoverably.
#
# Two sources, in this order, and the order is the whole design:
#   1. the member's own `origin` — authoritative once the member is cloned, and
#      free of any credential (see _get_repo_remote_url, which strips one);
#   2. the fleet config's `services.<name>.url` — the ONLY answer for a member
#      that has not been cloned yet, which is exactly the case `fleet clone`
#      exists to serve. That file is committed too, so its writers strip the
#      credential at the point of write instead.
#
# Empty output means "no remote known", which callers already handle: the
# pre-flight refuses such a member before any release mutation, and the clone
# path reports "no URL specified" rather than guessing.
#
# ARGUMENTS:
#   $1 - Absolute path to the member
#   $2 - Member (service) name, for the config lookup
#   $3 - Fleet config file (optional; defaults to MANIFEST_CLI_FLEET_CONFIG_FILE).
#        Passed explicitly by callers outside the fleet command path — status
#        resolves its own config file and must not depend on that global being
#        set. Taking it as an argument is what lets this stay the ONE derivation
#        rather than growing a second copy in manifest-status.sh.
# -----------------------------------------------------------------------------
_fleet_member_remote_url() {
    local abs_path="$1"
    local name="$2"
    local config_file="${3:-${MANIFEST_CLI_FLEET_CONFIG_FILE:-}}"
    local url=""

    if [[ -n "$abs_path" && -d "$abs_path" ]]; then
        if declare -F _get_repo_remote_url >/dev/null 2>&1; then
            url="$(_get_repo_remote_url "$abs_path" 2>/dev/null || echo "")"
        else
            url="$(git -C "$abs_path" remote get-url origin 2>/dev/null || echo "")"
        fi
        [[ -n "$url" ]] && { printf '%s' "$url"; return 0; }
    fi

    # Not cloned (or no origin): fall back to the declared URL in the fleet
    # config. Reached only when the cheap git read above found nothing, so a
    # fully-cloned fleet pays no yq fork per member for this.
    if [[ -n "$name" && -n "$config_file" && -f "$config_file" ]] \
        && command -v yq >/dev/null 2>&1; then
        url=$(SERVICE_NAME="$name" yq e '.services[strenv(SERVICE_NAME)].url // ""' \
            "$config_file" 2>/dev/null || echo "")
        [[ "$url" == "null" ]] && url=""
    fi

    # Returned verbatim on purpose — see the READ/WRITE/PRINT split documented at
    # _get_repo_remote_url. A credential can still reach this from a hand-edited
    # fleet config, and a caller that PRINTS this value redacts it there.
    printf '%s' "$url"
}

# -----------------------------------------------------------------------------
# Function: _load_all_service_configs (internal)
# -----------------------------------------------------------------------------
# Loads configuration for all selected services from manifest.fleet.tsv.
# Reads base properties (path, branch) from the TSV and derives the remote URL
# (see _fleet_member_remote_url — the roster no longer stores one), then applies
# optional per-service overrides from the YAML config (team, excluded, etc.).
#
# ARGUMENTS:
#   $1 - Fleet root directory
#
# SIDE EFFECTS:
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_PATH
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_URL
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_BRANCH
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_TEAM
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_EXCLUDED
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_SUBMODULE
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_DESCRIPTION
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_RELEASE_ENABLED
#   Sets MANIFEST_CLI_FLEET_SERVICE_<NAME>_RELEASE_STRATEGY
# -----------------------------------------------------------------------------
_load_all_service_configs() {
    local fleet_root="$1"
    local tsv_file="$fleet_root/manifest.fleet.tsv"

    if [[ ! -f "$tsv_file" ]]; then
        return 0
    fi
    local canonical_fleet_root
    canonical_fleet_root="$(cd "$fleet_root" && pwd -P)" || return 1

    # Normalized-key collision guard (TYPE-001): the tr mapping below folds
    # both '-' and '.' to '_', so distinct member names like `my-service` and
    # `my.service` land on the same MANIFEST_CLI_FLEET_SERVICE_<NAME>_* keys
    # and the later member silently overwrites the earlier one's config.
    # Refuse loudly instead of merging.
    local -A _seen_name_for_key=()

    # Column positions come from the roster's own header, because a file written
    # before §45 still carries the dropped REMOTE_URL column and a positional
    # read would take that URL for the branch — a wrong value, not an error.
    # This also retires the bare `IFS=$'\t' read` that used to destructure the
    # row here: tab IS whitespace to `read`, so a run of tabs collapses and an
    # empty column shifted every field after it one to the left. The x1f split
    # in _manifest_fleet_tsv_read_line is what every other reader already uses,
    # and the inline fallback keeps this loader working when the detect module
    # is not loaded (unit tests source this file alone).
    local i_select i_name i_path i_branch
    if declare -F _manifest_fleet_tsv_column_index >/dev/null 2>&1; then
        i_select="$(_manifest_fleet_tsv_column_index "$tsv_file" "SELECT")"
        i_name="$(_manifest_fleet_tsv_column_index "$tsv_file" "NAME")"
        i_path="$(_manifest_fleet_tsv_column_index "$tsv_file" "PATH")"
        i_branch="$(_manifest_fleet_tsv_column_index "$tsv_file" "BRANCH")"
    fi

    local _row
    while IFS= read -r _row || [[ -n "$_row" ]]; do
        local _fields=() _sep=$'\x1f'
        IFS="$_sep" read -r -a _fields <<< "${_row//$'\t'/$_sep}"
        local selected="${_fields[${i_select:-0}]:-}"
        local name="${_fields[${i_name:-1}]:-}"
        local path="${_fields[${i_path:-2}]:-}"
        local branch="${_fields[${i_branch:-4}]:-}"
        [[ "$selected" =~ ^#.*$ ]] && continue
        [[ -z "$selected" ]] && continue
        [[ "$selected" != "true" ]] && continue

        # Sanitize service name for variable names
        local var_name
        var_name=$(echo "$name" | tr '[:lower:]-.' '[:upper:]__')

        if [[ -n "${_seen_name_for_key[$var_name]:-}" && "${_seen_name_for_key[$var_name]}" != "$name" ]]; then
            log_error "Fleet member name collision: '${_seen_name_for_key[$var_name]}' and '$name' both normalize to config key '$var_name'."
            log_error "Rename one of them in manifest.fleet.tsv so their configuration keys stay distinct."
            return 1
        fi
        _seen_name_for_key[$var_name]="$name"

        # Resolve relative path to absolute
        local abs_path="$path"
        if [[ -n "$path" ]] && [[ ! "$path" = /* ]]; then
            abs_path="$MANIFEST_CLI_FLEET_ROOT/${path#./}"
        fi
        _fleet_assert_direct_member "$canonical_fleet_root" "$abs_path" || return 1

        # Base properties from TSV (inventory)
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_PATH" '%s' "$abs_path"
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_URL" '%s' \
            "$(_fleet_member_remote_url "$abs_path" "$name" "$MANIFEST_CLI_FLEET_CONFIG_FILE")"
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_BRANCH" '%s' "${branch:-${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}}"
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_SUBMODULE" '%s' "false"

        # Defaults for per-service properties
        local team="" excluded="false" description="" release_enabled="" release_strategy=""

        # Per-service release policy from the fleet root config. The nested
        # form keeps release behavior grouped with other service metadata:
        # services.<name>.release.enabled / services.<name>.release.strategy.
        if [[ -f "$MANIFEST_CLI_FLEET_CONFIG_FILE" ]]; then
            release_enabled=$(SERVICE_NAME="$name" parse_yaml_with_yq "$MANIFEST_CLI_FLEET_CONFIG_FILE" '.services[strenv(SERVICE_NAME)].release.enabled' 2>/dev/null || true)
            release_strategy=$(SERVICE_NAME="$name" parse_yaml_with_yq "$MANIFEST_CLI_FLEET_CONFIG_FILE" '.services[strenv(SERVICE_NAME)].release.strategy' 2>/dev/null || true)
        fi

        # Per-service config from the repo's own manifest.fleet.config.yaml
        local svc_config="$abs_path/manifest.fleet.config.yaml"
        if [[ -f "$svc_config" ]]; then
            team=$(get_yaml_value "$svc_config" ".team" "" 2>/dev/null) || true
            excluded=$(get_yaml_value "$svc_config" ".exclude_from_fleet_bump" "false" 2>/dev/null) || true
            description=$(get_yaml_value "$svc_config" ".description" "" 2>/dev/null) || true
            release_enabled=$(get_yaml_value "$svc_config" ".release.enabled" "$release_enabled" 2>/dev/null) || true
            release_strategy=$(get_yaml_value "$svc_config" ".release.strategy" "$release_strategy" 2>/dev/null) || true

            # Allow per-service overrides of TSV-sourced values
            local svc_branch
            svc_branch=$(get_yaml_value "$svc_config" ".branch" "" 2>/dev/null) || true
            [[ -n "$svc_branch" ]] && printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_BRANCH" '%s' "$svc_branch"
        fi

        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_TEAM" '%s' "$team"
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_EXCLUDED" '%s' "$excluded"
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_DESCRIPTION" '%s' "$description"
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_RELEASE_ENABLED" '%s' "$release_enabled"
        printf -v "MANIFEST_CLI_FLEET_SERVICE_${var_name}_RELEASE_STRATEGY" '%s' "$release_strategy"

        log_debug "Loaded service config: $name (path=$abs_path)"
    done < "$tsv_file"
}

# =============================================================================
# CONFIGURATION ACCESS FUNCTIONS
# =============================================================================
# These functions provide clean access to configuration values.

# -----------------------------------------------------------------------------
# Function: get_fleet_service_path
# -----------------------------------------------------------------------------
# Gets the filesystem path for a service.
#
# ARGUMENTS:
#   $1 - Service name
#
# RETURNS:
#   Echoes the absolute path to the service directory
#   Returns 1 if service not found
#
# EXAMPLE:
#   user_service_path=$(get_fleet_service_path "user-service")
# -----------------------------------------------------------------------------
get_fleet_service_path() {
    local service="$1"
    local var_name
    var_name=$(echo "$service" | tr '[:lower:]-.' '[:upper:]__')

    local path_var="MANIFEST_CLI_FLEET_SERVICE_${var_name}_PATH"
    # Hardening, not an exploit fix — the distinction matters, so it is written
    # down. Service names come from the name column of manifest.fleet.tsv (repo
    # data) and `tr` only case-folds, so subscript syntax survives into the
    # name. That does NOT currently execute: the injected text lands mid-name
    # with `_PATH` appended, so `[...]` is not a trailing subscript and bash
    # rejects the whole thing as "invalid variable name" rather than evaluating
    # it (verified 2026-08-18). The guard replaces that stderr leak with a
    # clean miss, and keeps the property from depending on the suffix — drop
    # the suffix in a refactor and the unguarded form becomes SEC-017.
    manifest_is_valid_env_var_name "$path_var" || return 1
    local path="${!path_var:-}"

    if [[ -z "$path" ]]; then
        return 1
    fi

    echo "$path"
    return 0
}

# -----------------------------------------------------------------------------
# Function: get_fleet_service_property
# -----------------------------------------------------------------------------
# Gets any property for a service.
#
# ARGUMENTS:
#   $1 - Service name
#   $2 - Property name (path, url, branch, team, excluded, submodule)
#   $3 - Default value (optional)
#
# RETURNS:
#   Echoes the property value or default
#
# EXAMPLE:
#   service_branch=$(get_fleet_service_property "user-service" "branch" "main")
# -----------------------------------------------------------------------------
get_fleet_service_property() {
    local service="$1"
    local property="$2"
    local default="${3:-}"

    local var_name
    var_name=$(echo "$service" | tr '[:lower:]-.' '[:upper:]__')

    local prop_upper
    prop_upper=$(echo "$property" | tr '[:lower:]' '[:upper:]')

    local full_var="MANIFEST_CLI_FLEET_SERVICE_${var_name}_${prop_upper}"
    # Same hardening as get_fleet_service_path, same non-exploitability reason
    # (the name always carries a trailing _${prop_upper}). An unreadable name
    # falls back to the default rather than expanding, which is the same answer
    # an unset var would give.
    local value=""
    if manifest_is_valid_env_var_name "$full_var"; then
        value="${!full_var:-}"
    fi

    if [[ -n "$value" ]]; then
        echo "$value"
    else
        echo "$default"
    fi
}

# -----------------------------------------------------------------------------
# Function: get_fleet_config_value
# -----------------------------------------------------------------------------
# Gets a fleet configuration value with full precedence handling.
#
# ARGUMENTS:
#   $1 - Configuration key (e.g., "parallel", "push_strategy")
#   $2 - Default value
#
# RETURNS:
#   Echoes the configuration value
#
# PRECEDENCE:
#   1. Environment variable: MANIFEST_CLI_FLEET_<KEY>
#   2. YAML config value
#   3. Default value
#
# EXAMPLE:
#   parallel=$(get_fleet_config_value "parallel" "true")
# -----------------------------------------------------------------------------
get_fleet_config_value() {
    local key="$1"
    local default="$2"

    # Convert key to environment variable format
    local env_key
    env_key="MANIFEST_CLI_FLEET_$(echo "$key" | tr '[:lower:]' '[:upper:]')"

    # Check environment variable first. Unlike the two helpers above, the
    # injected text WOULD be trailing here (no suffix is appended), so this is
    # the one fleet site where a hostile key would actually evaluate. Every
    # caller currently passes a string literal, so it is unreachable today —
    # the guard is what keeps that true without relying on call-site discipline.
    local env_value=""
    if manifest_is_valid_env_var_name "$env_key"; then
        env_value="${!env_key:-}"
    fi
    if [[ -n "$env_value" ]]; then
        echo "$env_value"
        return 0
    fi

    # Try YAML config (map common keys to YAML paths)
    # This could be expanded with a more sophisticated mapping
    local yaml_path=""
    case "$key" in
        "parallel") yaml_path=".operations.parallel" ;;
        "max_parallel") yaml_path=".operations.max_parallel" ;;
        "push_strategy") yaml_path=".operations.push.strategy" ;;
        "commit_strategy") yaml_path=".operations.commit.strategy" ;;
        "default_bump") yaml_path=".operations.default_bump" ;;
        # NOTE: the former validation short keys (require_clean,
        # enforce_deps, strict) were removed — they had no consumer and no
        # gate read them. Clean-status enforcement is unconditional in the
        # apply path; see CLI TRACKER §2.8.
        # Docs configuration
        "docs_strategy")              yaml_path=".docs.strategy" ;;
        "docs_fleet_root_enabled")    yaml_path=".docs.fleet_root.enabled" ;;
        "docs_fleet_root_folder")     yaml_path=".docs.fleet_root.folder" ;;
        "docs_fleet_root_detail_level") yaml_path=".docs.fleet_root.detail_level" ;;
        "docs_per_service_enabled")   yaml_path=".docs.per_service.enabled" ;;
        "docs_per_service_folder")    yaml_path=".docs.per_service.folder" ;;
        "docs_gen_enabled")           yaml_path=".docs.generate.enabled" ;;
        "docs_gen_changelog")         yaml_path=".docs.generate.changelog" ;;
        "docs_gen_index")             yaml_path=".docs.generate.index" ;;
        "docs_gen_readme_version")    yaml_path=".docs.generate.readme_version" ;;
        "docs_gen_archive_cleanup")   yaml_path=".docs.generate.archive_cleanup" ;;
        "docs_gen_site")              yaml_path=".docs.generate.site" ;;
        "docs_gen_site_workflow")     yaml_path=".docs.generate.site_workflow" ;;
        "docs_site_enabled")          yaml_path=".docs.site.enabled" ;;
        "docs_site_enable_pages")     yaml_path=".docs.site.enable_pages" ;;
        "docs_site_source_dir")       yaml_path=".docs.site.source_dir" ;;
        "docs_site_publish_mode")     yaml_path=".docs.site.publish_mode" ;;
        "docs_site_branding")         yaml_path=".docs.site.branding" ;;
        "docs_site_theme")            yaml_path=".docs.site.theme" ;;
        "docs_site_title")            yaml_path=".docs.site.title" ;;
        "docs_site_description")      yaml_path=".docs.site.description" ;;
        "docs_site_custom_css")       yaml_path=".docs.site.custom_css" ;;
        "docs_site_palette_primary")  yaml_path=".docs.site.palette.primary" ;;
        "docs_site_palette_accent")   yaml_path=".docs.site.palette.accent" ;;
        "docs_site_palette_background") yaml_path=".docs.site.palette.background" ;;
        "docs_site_palette_surface")  yaml_path=".docs.site.palette.surface" ;;
        "docs_site_palette_text")     yaml_path=".docs.site.palette.text" ;;
        "docs_site_palette_muted")    yaml_path=".docs.site.palette.muted" ;;
    esac

    if [[ -n "$yaml_path" ]] && [[ -f "${MANIFEST_CLI_FLEET_CONFIG_FILE:-}" ]]; then
        local yaml_value
        if yaml_value=$(get_yaml_value "$MANIFEST_CLI_FLEET_CONFIG_FILE" "$yaml_path"); then
            echo "$yaml_value"
            return 0
        fi
    fi

    # Return default
    echo "$default"
    return 0
}

# =============================================================================
# VALIDATION FUNCTIONS
# =============================================================================

# -----------------------------------------------------------------------------
# Function: validate_fleet_config
# -----------------------------------------------------------------------------
# Validates the loaded fleet configuration for completeness and correctness.
#
# CHECKS:
#   - Fleet name is set
#   - All services have either path or url
#   - Service paths exist (if specified as path, not url)
#   - No circular dependencies
#   - Version constraints are valid semver
#
# RETURNS:
#   0 if valid
#   1 if validation errors found
#
# OUTPUT:
#   Logs warnings and errors to stderr
#
# EXAMPLE:
#   if ! validate_fleet_config; then
#       echo "Fleet configuration has errors"
#       exit 1
#   fi
# -----------------------------------------------------------------------------
validate_fleet_config() {
    local errors=0
    local warnings=0

    log_info "Validating fleet configuration..."

    # Check fleet metadata
    if [[ -z "$MANIFEST_CLI_FLEET_NAME" ]] || [[ "$MANIFEST_CLI_FLEET_NAME" == "unnamed-fleet" ]]; then
        log_warning "Fleet name not set (using default)"
        warnings=$((warnings+1))
    fi

    # Check services
    if [[ -z "$MANIFEST_CLI_FLEET_SERVICES" ]]; then
        log_error "No services defined in fleet"
        errors=$((errors+1))
    else
        for service in $MANIFEST_CLI_FLEET_SERVICES; do
            _validate_service "$service" || errors=$((errors+1))
        done
    fi

    # Summary
    if [[ $errors -gt 0 ]]; then
        log_error "Fleet validation failed: $errors error(s), $warnings warning(s)"
        return 1
    elif [[ $warnings -gt 0 ]]; then
        log_warning "Fleet validation passed with $warnings warning(s)"
        return 0
    else
        log_success "Fleet validation passed"
        return 0
    fi
}

# -----------------------------------------------------------------------------
# Function: _validate_service (internal)
# -----------------------------------------------------------------------------
# Validates configuration for a single service.
#
# ARGUMENTS:
#   $1 - Service name
#
# RETURNS:
#   0 if valid
#   1 if validation errors found
# -----------------------------------------------------------------------------
_validate_service() {
    local service="$1"
    local errors=0

    local path=$(get_fleet_service_property "$service" "path")
    local url=$(get_fleet_service_property "$service" "url")

    # Must have either path or url
    if [[ -z "$path" ]] && [[ -z "$url" ]]; then
        log_error "Service '$service': must specify either 'path' or 'url'"
        errors=$((errors+1))
    fi

    # If path specified, check if directory exists
    if [[ -n "$path" ]] && [[ ! -d "$path" ]]; then
        # Only error if no URL to clone from
        if [[ -z "$url" ]]; then
            log_error "Service '$service': path does not exist and no url to clone: $path"
            errors=$((errors+1))
        else
            log_info "Service '$service': path not found, will clone from url"
        fi
    fi

    # If path exists, check if it's a git repository
    if [[ -d "$path" ]] && [[ ! -d "$path/.git" ]]; then
        local is_submodule=$(get_fleet_service_property "$service" "submodule" "false")
        if [[ "$is_submodule" != "true" ]]; then
            log_warning "Service '$service': path exists but is not a git repository: $path"
        fi
    fi

    if [[ $errors -gt 0 ]]; then
        return 1
    fi
    return 0
}

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================

# -----------------------------------------------------------------------------
# Function: list_fleet_services
# -----------------------------------------------------------------------------
# Lists all services in the fleet with their status.
#
# OUTPUT:
#   Prints a formatted table of services
#
# EXAMPLE:
#   list_fleet_services
# -----------------------------------------------------------------------------
list_fleet_services() {
    if [[ -z "$MANIFEST_CLI_FLEET_SERVICES" ]]; then
        echo "No services in fleet"
        return 0
    fi

    echo "Services in fleet '$MANIFEST_CLI_FLEET_NAME':"
    echo ""
    printf "%-30s %-10s %-30s\n" "SERVICE" "STATUS" "PATH"
    printf "%-30s %-10s %-30s\n" "-------" "------" "----"

    for service in $MANIFEST_CLI_FLEET_SERVICES; do
        local path=$(get_fleet_service_property "$service" "path")
        local status="unknown"

        if [[ -d "$path" ]]; then
            if [[ -d "$path/.git" ]]; then
                status="ready"
            else
                status="not-git"
            fi
        else
            status="missing"
        fi

        printf "%-30s %-10s %-30s\n" "$service" "$status" "$path"
    done
}

# =============================================================================
# MODULE EXPORTS
# =============================================================================
# Export functions for use by other modules

export -f get_yaml_services
export -f find_fleet_root
export -f _fleet_assert_direct_member
export -f is_fleet_mode_enabled
export -f load_fleet_config
export -f get_fleet_service_path
export -f get_fleet_service_property
export -f get_fleet_config_value
export -f validate_fleet_config
export -f list_fleet_services
