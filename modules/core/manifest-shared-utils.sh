#!/bin/bash

# Manifest Shared Utilities Module
# Provides common functions, colors, and patterns used across all modules

# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Logging configuration
MANIFEST_CLI_LOG_LEVEL="${MANIFEST_CLI_LOG_LEVEL:-INFO}"

# Logging levels (numeric for comparison)
MANIFEST_CLI_SHARED_LOG_LEVEL_DEBUG=0
MANIFEST_CLI_SHARED_LOG_LEVEL_INFO=1
MANIFEST_CLI_SHARED_LOG_LEVEL_WARN=2
MANIFEST_CLI_SHARED_LOG_LEVEL_ERROR=3

# Get current log level.
# _get_log_level_var sets a global instead of echoing so the log_* guards can
# probe the level WITHOUT a $() fork — every log_* call used to pay two
# subshells even when its message was suppressed, which dominated hot loops
# (measured: ~400ms of a config load was suppressed log_debug forks).
# Re-reads MANIFEST_CLI_LOG_LEVEL on every call on purpose: the level may
# change mid-process (tests and load_configuration both re-export it).
_get_log_level_var() {
    case "${MANIFEST_CLI_LOG_LEVEL^^}" in
        DEBUG) _MANIFEST_CLI_LOG_LEVEL_CURRENT=$MANIFEST_CLI_SHARED_LOG_LEVEL_DEBUG ;;
        INFO)  _MANIFEST_CLI_LOG_LEVEL_CURRENT=$MANIFEST_CLI_SHARED_LOG_LEVEL_INFO ;;
        WARN)  _MANIFEST_CLI_LOG_LEVEL_CURRENT=$MANIFEST_CLI_SHARED_LOG_LEVEL_WARN ;;
        ERROR) _MANIFEST_CLI_LOG_LEVEL_CURRENT=$MANIFEST_CLI_SHARED_LOG_LEVEL_ERROR ;;
        *)     _MANIFEST_CLI_LOG_LEVEL_CURRENT=$MANIFEST_CLI_SHARED_LOG_LEVEL_INFO ;;
    esac
}

get_log_level() {
    _get_log_level_var
    echo "$_MANIFEST_CLI_LOG_LEVEL_CURRENT"
}

# Enhanced logging functions with levels
# Every log_* message is passed through manifest_redact so a token that slips
# into a log/error/verbose line is never printed verbatim.
log_debug() {
    _get_log_level_var
    if [[ $_MANIFEST_CLI_LOG_LEVEL_CURRENT -le $MANIFEST_CLI_SHARED_LOG_LEVEL_DEBUG ]]; then
        echo -e "${PURPLE}🐛 DEBUG: $(manifest_redact "$1")${NC}" >&2
    fi
}

log_info() {
    _get_log_level_var
    if [[ $_MANIFEST_CLI_LOG_LEVEL_CURRENT -le $MANIFEST_CLI_SHARED_LOG_LEVEL_INFO ]]; then
        echo -e "${BLUE}ℹ️  INFO: $(manifest_redact "$1")${NC}" >&2
    fi
}

log_success() {
    _get_log_level_var
    if [[ $_MANIFEST_CLI_LOG_LEVEL_CURRENT -le $MANIFEST_CLI_SHARED_LOG_LEVEL_INFO ]]; then
        echo -e "${GREEN}✅ SUCCESS: $(manifest_redact "$1")${NC}" >&2
    fi
}

log_warning() {
    _get_log_level_var
    if [[ $_MANIFEST_CLI_LOG_LEVEL_CURRENT -le $MANIFEST_CLI_SHARED_LOG_LEVEL_WARN ]]; then
        echo -e "${YELLOW}⚠️  WARN: $(manifest_redact "$1")${NC}" >&2
    fi
}

log_error() {
    _get_log_level_var
    if [[ $_MANIFEST_CLI_LOG_LEVEL_CURRENT -le $MANIFEST_CLI_SHARED_LOG_LEVEL_ERROR ]]; then
        echo -e "${RED}❌ ERROR: $(manifest_redact "$1")${NC}" >&2
    fi
}

log_trace() {
    _get_log_level_var
    if [[ $_MANIFEST_CLI_LOG_LEVEL_CURRENT -le $MANIFEST_CLI_SHARED_LOG_LEVEL_DEBUG ]]; then
        echo -e "${CYAN}🔍 TRACE: $(manifest_redact "$1")${NC}" >&2
    fi
}

# -----------------------------------------------------------------------------
# Config value normalization — forgiving grammar for YAML/env-driven settings.
# -----------------------------------------------------------------------------
# YAML config flows through MANIFEST_CLI_* env vars. Without normalization,
# a trailing space, a capital letter, or an alternate spelling silently fails
# the dispatch and falls back to defaults — invisible to the user.
#
# These helpers are the canonical answer:
#   - is_truthy   : 0 if the value means "yes/on" (1|true|yes|on, case-insensitive)
#   - is_falsy    : 0 if the value means "no/off" (0|false|no|off|empty, case-insensitive)
#   - normalize_enum_value : trim + lowercase, for closed-set enum dispatch
#
# All three trim leading/trailing whitespace and are case-insensitive.
# is_truthy/is_falsy are NOT strict inverses — "garbage" is neither truthy
# nor falsy; callers decide how to treat unknown values.
# -----------------------------------------------------------------------------

# Trim leading/trailing whitespace.  Echoes the trimmed value.
_trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# Trim whitespace and lowercase.  Used by is_truthy/is_falsy and by enum
# dispatch sites that want forgiving config matching.
normalize_enum_value() {
    local s
    s="$(_trim_ws "$1")"
    printf '%s' "${s,,}"
}

# Returns 0 if $1 normalizes to a recognized truthy token, 1 otherwise.
# Recognized: 1, true, yes, on (case-insensitive, whitespace-tolerant).
is_truthy() {
    case "$(normalize_enum_value "${1:-}")" in
        1|true|yes|on) return 0 ;;
        *) return 1 ;;
    esac
}

# Returns 0 if $1 normalizes to a recognized falsy token, 1 otherwise.
# Recognized: 0, false, no, off, empty string (case-insensitive,
# whitespace-tolerant).  Useful for "explicitly off" vs "unset" distinctions.
is_falsy() {
    case "$(normalize_enum_value "${1:-}")" in
        0|false|no|off|'') return 0 ;;
        *) return 1 ;;
    esac
}

# -----------------------------------------------------------------------------
# Subcommand help renderer — single source of truth for `manifest X --help`.
# -----------------------------------------------------------------------------
# Args:
#   $1 — usage line (e.g. "manifest ship repo <patch|minor|major|revision> [--local]")
#   $2 — description (1-3 lines; can contain embedded newlines)
#   $3+ — alternating "Section" "body" pairs. Body lines are emitted verbatim,
#         so callers control alignment. Common sections: "Options", "Scopes",
#         "Examples", "Flow".
#
# Example:
#   _render_help \
#       "manifest ship repo <patch|minor|major|revision> [--local] [--interactive]" \
#       "Publish a release: version bump, docs, commit, tag, push." \
#       "Options" "  --local            Local only (no tag, push, Homebrew)
#   --interactive   Enable interactive safety prompts" \
#       "Examples" "  manifest ship repo patch
#   manifest ship repo minor --local"
# -----------------------------------------------------------------------------
_render_help() {
    local usage="$1"; shift
    local description="$1"; shift

    echo "Usage: $usage"
    echo ""
    printf '%s\n' "$description"

    while [[ $# -ge 2 ]]; do
        local heading="$1"; shift
        local body="$1"; shift
        echo ""
        echo "${heading}:"
        printf '%s\n' "$body"
    done
}

# -----------------------------------------------------------------------------
# Subcommand error renderer — emits "Unknown option" / "missing arg" plus usage.
# Always returns 1 so callers can `_render_help_error ... && return 1` or
# `_render_help_error ...; return $?`.
# -----------------------------------------------------------------------------
_render_help_error() {
    local message="$1"
    local usage="$2"
    log_error "$message"
    echo "Usage: $usage" >&2
    return 1
}

# -----------------------------------------------------------------------------
# Short, portable hash for fingerprinting (NOT for security).
# Reads stdin, prints a hex digest. Uses md5 on macOS, md5sum on Linux,
# falls back to cksum if neither is installed.
# -----------------------------------------------------------------------------
_manifest_hash_short() {
    if command -v md5 >/dev/null 2>&1; then
        md5 -q
    elif command -v md5sum >/dev/null 2>&1; then
        md5sum | awk '{print $1}'
    else
        cksum | awk '{print $1}'
    fi
}

# -----------------------------------------------------------------------------
# Plan fingerprint — a stable, short digest of a release plan's salient inputs.
# Each argument is one plan field; order matters. The same fields produce the
# same fingerprint, so a preview and its later apply can be compared, and the
# future apply-event audit log can record exactly which plan was applied.
# Truncated to 12 hex chars — identification, not cryptographic integrity.
# Usage: manifest_plan_fingerprint "$increment_type" "$current" "$next" "$tag"
# -----------------------------------------------------------------------------
manifest_plan_fingerprint() {
    local digest
    digest="$(printf '%s\n' "$@" | _manifest_hash_short)"
    printf '%s' "${digest:0:12}"
}

# -----------------------------------------------------------------------------
# Shared plan-table renderer — one source of truth for the preview key/value
# rows and the fingerprint line, so ship/fleet/PR previews stop hand-rolling
# their own alignment and label wording (CLI tracker §2.2). Callers still
# choose WHICH fields to show; this only fixes how a field and the fingerprint
# line are rendered, keeping every surface visually consistent.
# -----------------------------------------------------------------------------
# A single "  Label: value" row, label left-padded to a shared column width.
manifest_plan_render_field() {
    printf '  %-17s %s\n' "${1}:" "${2}"
}

# The "Plan fingerprint: <hash>" row. Shared so the literal label never drifts
# between the surface that prints it at preview time and the apply-time drift
# check that re-reads it.
manifest_plan_render_fingerprint_line() {
    manifest_plan_render_field "Plan fingerprint" "${1}"
}

# -----------------------------------------------------------------------------
# Preview fingerprint persistence + apply-time drift warning (CLI tracker §2.2).
#
# At preview time we stash the fingerprint the user actually read under a
# repo-scoped run/status dir. At apply time we re-read it and warn (never block)
# if the freshly-recomputed fingerprint differs — i.e. the plan changed between
# the preview the user approved and the apply they authorized. Purely additive:
# a missing or unreadable stash is silent, so the historical apply path is
# unchanged when no preview was persisted.
# -----------------------------------------------------------------------------
# Run/status dir for a repo's persisted preview state. Lives under the same
# TTL-swept cache root as other scratch, keyed by the repo's git root so two
# checkouts never collide. $1 = repo root (defaults to MANIFEST_CLI_PROJECT_ROOT/PWD).
manifest_plan_run_dir() {
    local repo_root="${1:-${MANIFEST_CLI_PROJECT_ROOT:-$PWD}}"
    local git_root key root
    git_root="$(git -C "$repo_root" rev-parse --show-toplevel 2>/dev/null || echo "$repo_root")"
    key="$(printf '%s' "$git_root" | _manifest_hash_short)"
    root="${TMPDIR:-/tmp}/manifest-cli/run/${key}"
    mkdir -p "$root" 2>/dev/null || return 1
    printf '%s' "$root"
}

# Persist the previewed fingerprint for a named plan kind (e.g. "ship-repo").
# $1 = plan kind, $2 = fingerprint, $3 = repo root (optional). Best-effort.
manifest_plan_fingerprint_persist() {
    local kind="$1" fingerprint="$2" repo_root="${3:-${MANIFEST_CLI_PROJECT_ROOT:-$PWD}}"
    [[ -n "$kind" && -n "$fingerprint" ]] || return 0
    local dir
    dir="$(manifest_plan_run_dir "$repo_root")" || return 0
    printf '%s\n' "$fingerprint" > "${dir}/${kind}.fingerprint" 2>/dev/null || return 0
    return 0
}

# At apply time, compare the recomputed fingerprint against the persisted one.
# $1 = plan kind, $2 = recomputed fingerprint, $3 = repo root (optional).
# Warns to stderr when they differ; silent when no preview was persisted or the
# fingerprints match. Always returns 0 — this is advisory, not a gate.
manifest_plan_fingerprint_warn_on_drift() {
    local kind="$1" current="$2" repo_root="${3:-${MANIFEST_CLI_PROJECT_ROOT:-$PWD}}"
    [[ -n "$kind" && -n "$current" ]] || return 0
    local dir file previewed
    dir="$(manifest_plan_run_dir "$repo_root")" || return 0
    file="${dir}/${kind}.fingerprint"
    [[ -r "$file" ]] || return 0
    previewed="$(tr -d '[:space:]' < "$file" 2>/dev/null)"
    [[ -n "$previewed" ]] || return 0
    if [[ "$previewed" != "$current" ]]; then
        log_warning "Plan changed since preview: previewed ${previewed}, applying ${current}. Re-preview to review the new plan."
    fi
    rm -f "$file" 2>/dev/null
    return 0
}

# -----------------------------------------------------------------------------
# Preview exit code — the single self-describing knob that lets CI wrappers
# distinguish "preview happened, no consent" from "applied successfully" (both
# historically exited 0). Config key preview.exit_code reads in English:
#   "zero"     -> previews exit 0 (the historical contract; the default)
#   "distinct" -> previews exit 10 ("preview happened, no consent")
# A bare integer is also honored. --dry-run and apply exit semantics are
# untouched: this only colors the no-consent preview return.
# -----------------------------------------------------------------------------
MANIFEST_CLI_PREVIEW_NO_CONSENT_EXIT_CODE=10

# -----------------------------------------------------------------------------
# Exit code for a ship that PAUSED for a documentation handoff (§78).
#
# Distinct from 1 for the same reason 2 is distinct for a partial fleet ship:
# the caller has to be able to tell "this failed, nothing happened" from "this
# stopped on purpose and is waiting for you". Nothing was committed, tagged or
# pushed; re-running the identical command verifies the documentation and
# continues. Documented in docs/COMMAND_REFERENCE.md and in the agent-facing
# catalog the installer writes, because an agent that reads any non-zero status
# as a failed release will try to recover from something that never happened.
# -----------------------------------------------------------------------------
MANIFEST_CLI_SHIP_HANDOFF_PAUSED_EXIT_CODE=4

manifest_preview_exit_code() {
    case "$(normalize_enum_value "${MANIFEST_CLI_PREVIEW_EXIT_CODE:-zero}")" in
        ''|zero|0) printf '0' ;;
        distinct)  printf '%s' "$MANIFEST_CLI_PREVIEW_NO_CONSENT_EXIT_CODE" ;;
        *[!0-9]*)  printf '0' ;;  # unrecognized word -> safe historical default
        *)         printf '%s' "$(normalize_enum_value "${MANIFEST_CLI_PREVIEW_EXIT_CODE}")" ;;
    esac
}

# -----------------------------------------------------------------------------
# Secret redaction — keep tokens out of stdout/stderr, logs, and status files.
# -----------------------------------------------------------------------------
# Two layers: the exact values of known credential env vars (so a token leaks
# nothing even if its shape is unusual), plus token-shaped patterns (so a secret
# from an unknown source is still caught). Not a security boundary — defense in
# depth so an accidental echo/verbose-dump never prints a live credential.

# True when $1 is a syntactically valid shell identifier, i.e. safe to hand to
# bash's indirect expansion `${!name}`.
#
# WHY THIS EXISTS: `${!name}` treats a trailing `[...]` as an ARRAY SUBSCRIPT,
# and bash evaluates array subscripts in an ARITHMETIC context, where command
# substitution runs. So `name='x[$(touch /tmp/pwned)]'` EXECUTES on read — the
# expansion is not a lookup, it is an evaluation. Names reaching indirect reads
# are not always ours: cloud.api_key_env is a repo-supplied config value, and
# fleet service names come from manifest.fleet.tsv. Prove the shape first.
#
# `case` rather than `[[ =~ ]]`: no regex engine, no subshell, no fork — this
# sits on the logging hot path via manifest_redact.
manifest_is_valid_env_var_name() {
    case "${1-}" in
        '' | [!A-Za-z_]* | *[!A-Za-z0-9_]*) return 1 ;;
        *) return 0 ;;
    esac
}

# Value of the env var NAMED by $1, or empty. Returns 1 without expanding when
# the name is not a valid identifier, so a hostile name can never reach `${!}`.
manifest_env_value_of() {
    manifest_is_valid_env_var_name "${1-}" || return 1
    printf '%s' "${!1-}"
}

# Names of env vars whose VALUES must never appear in output. Includes the var
# named by MANIFEST_CLI_CLOUD_API_KEY_ENV (the cloud key is indirected).
#
# The indirected name is repo-controlled (manifest.config.yaml -> cloud.api_key_env),
# so it is shape-checked HERE as well as at the read below. Emitting it at all
# is what turned the redactor into an execution sink: config validation rejects a
# malformed name but reports the rejection through log_warning, which runs the
# redactor over the still-hostile value.
_manifest_redaction_env_var_names() {
    printf '%s\n' \
        GITHUB_TOKEN GH_TOKEN HOMEBREW_GITHUB_API_TOKEN \
        MANIFEST_CLI_CLOUD_API_KEY MANIFEST_CLI_CLOUD_API_TOKEN
    if manifest_is_valid_env_var_name "${MANIFEST_CLI_CLOUD_API_KEY_ENV:-}"; then
        printf '%s\n' "$MANIFEST_CLI_CLOUD_API_KEY_ENV"
    fi
    return 0
}

# Redact secrets from the single string argument; echoes the redacted text.
manifest_redact() {
    local text="${1-}"
    [ -n "$text" ] || { printf '%s' "$text"; return 0; }

    # Value-based: replace the exact value of each known credential env var.
    # Pure bash substitution (no fork) keeps this cheap on the logging hot path.
    local var val
    while IFS= read -r var; do
        [ -n "$var" ] || continue
        # Defence in depth: the producer already filters, but this is the actual
        # expansion site, so it re-proves the shape rather than trusting its
        # caller. Checked inline (not via manifest_env_value_of) to stay
        # fork-free on the logging hot path.
        manifest_is_valid_env_var_name "$var" || continue
        val="${!var-}"
        # Require a non-trivial length so a short/empty value can't over-redact.
        [ -n "$val" ] && [ "${#val}" -ge 8 ] && text="${text//"$val"/[REDACTED]}"
    done < <(_manifest_redaction_env_var_names)

    # Pattern-based: only fork sed when a token sigil is actually present.
    #
    # The credentialed-URL clause (`scheme://user:pass@host` -> `scheme://[REDACTED]@host`)
    # collapses the whole userinfo, not just the password: the username half of a
    # PAT-in-URL remote is itself the credential often enough (`https://<token>@…`,
    # `https://x-access-token:<token>@…`) that keeping it is not worth the risk.
    # Scheme and host survive so the line still identifies WHICH remote it is.
    #
    # The password class excludes `/` (RFC 3986 forbids it unencoded in userinfo,
    # and git's own parser ends the authority at the first `/`) — that is a
    # deliberate narrowing of the obvious `[^@[:space:]]+`, which would swallow
    # path text and turn `http://host:8443/p@v1` into `http://[REDACTED]@v1`.
    #
    # STRUCTURAL NOTE: redaction is wired into log_* only. Thousands of bare
    # `echo`/`printf` calls across the modules bypass it entirely, so a pattern
    # added here protects only the sites that actually call manifest_redact. The
    # apply-target banner, `status --json` remote_url, the fleet bootstrap
    # preview, and the tap-push success line were routed through it alongside
    # this clause; that is the set that was confirmed, NOT a claim that the class
    # is closed. Closing it needs an output helper every site goes through.
    case "$text" in
        *gh[pousr]_*|*github_pat_*|*AKIA*|*sk-*|*eyJ*|*[Bb]earer\ *|*://*:*@*)
            text="$(printf '%s' "$text" | sed -E \
                -e 's/github_pat_[A-Za-z0-9_]{20,}/[REDACTED]/g' \
                -e 's/gh[pousr]_[A-Za-z0-9]{20,}/[REDACTED]/g' \
                -e 's/AKIA[0-9A-Z]{16}/[REDACTED]/g' \
                -e 's/sk-[A-Za-z0-9]{20,}/[REDACTED]/g' \
                -e 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/[REDACTED]/g' \
                -e 's/([Bb]earer )[A-Za-z0-9._-]{12,}/\1[REDACTED]/g' \
                -e 's#([A-Za-z][A-Za-z0-9+.-]*://)[^:/@[:space:]]+:[^/@[:space:]]+@#\1[REDACTED]@#g')"
            ;;
    esac
    printf '%s' "$text"
}

# -----------------------------------------------------------------------------
# Credentials embedded in a remote URL: detect, and strip without breaking it.
#
# These are the WRITE-side counterpart to manifest_redact, which is a DISPLAY
# redactor: it rewrites `scheme://<user>:<pass>@host/p` to `scheme://[REDACTED]@host/p`
# so a log line still says which remote it is. That output is deliberately NOT
# clone-able, which is exactly wrong for a value being persisted into a file the
# CLI later feeds to `git clone` — redacting a stored URL converts a credential
# leak into a broken clone. Stripping keeps the URL usable and lets git's own
# credential helper supply the secret, which is where a secret belongs.
#
# The pattern is deliberately the same narrow one manifest_redact uses, and the
# narrowing is load-bearing in BOTH directions:
#   - the userinfo must contain a `:` — `ssh://git@host/p` and the scp-like
#     `git@host:p` carry a USERNAME, not a credential, and stripping those
#     breaks every SSH remote in a fleet;
#   - the password class excludes `/` because RFC 3986 forbids it unencoded in
#     userinfo and git's parser ends the authority at the first `/`, so the
#     obvious `[^@[:space:]]+` would swallow path text and mangle a URL like
#     `http://host:8443/p@v1` that carries no credential at all.
# -----------------------------------------------------------------------------
manifest_url_has_credentials() {
    case "${1-}" in
        *://*:*@*) ;;
        *) return 1 ;;
    esac
    # The case glob above is only a cheap prefilter — `http://host:8443/p@v1`
    # matches it and carries no credential. The regex is the actual decision.
    [[ "${1-}" =~ ^[A-Za-z][A-Za-z0-9+.-]*://[^:/@[:space:]]+:[^/@[:space:]]+@ ]]
}

manifest_url_strip_credentials() {
    local url="${1-}"
    manifest_url_has_credentials "$url" || { printf '%s' "$url"; return 0; }
    printf '%s' "$(printf '%s' "$url" | sed -E \
        's#^([A-Za-z][A-Za-z0-9+.-]*://)[^:/@[:space:]]+:[^/@[:space:]]+@#\1#')"
}

# Fail-closed write boundary. Refuses a value carrying an embedded credential
# and names where it was about to be written, so a NEW writer added later to a
# persisted surface cannot reintroduce the leak silently — per-writer stripping
# cannot bound a set that grows. Callers must treat a non-zero return as fatal.
manifest_assert_no_embedded_credential() {
    local value="${1-}"
    local context="${2:-<unknown>}"
    manifest_url_has_credentials "$value" || return 0
    log_error "Refusing to write a credentialed URL into $context."
    log_error "  Value: $(manifest_redact "$value")"
    log_error "  A credential in a committed file is published the moment it is pushed and"
    log_error "  cannot be recovered by any local action. Store the URL without credentials"
    log_error "  and let git's credential helper supply the secret at clone time."
    return 1
}

# -----------------------------------------------------------------------------
# Permission bits of an existing file as an octal string (e.g. "644").
# Empty + non-zero when the path is absent or neither stat dialect answers.
#
# Both dialects are tried because the wrong one exits non-zero on the other
# platform: GNU/busybox is `stat -c %a`, BSD/macOS is `stat -f %Lp`. GNU's `-f`
# means --file-system and prints unrelated numbers, so the digit check is what
# makes the fallback safe rather than merely lucky.
#
# NOTE: `manifest_install_paths_file_mode` in manifest-install-paths.sh is a
# deliberate twin of this function, not drift. The profile rewrite in that
# module runs where only that module is loaded (install-cli.sh sources it, and
# uninstall-cli.sh may run without either). Change both together.
# -----------------------------------------------------------------------------
manifest_file_mode() {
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

# -----------------------------------------------------------------------------
# Why a list-valued setting is not the flat comma string its consumer splits.
#   manifest_comma_list_malformed_reason <raw-value>
# Prints the reason and returns 0 when the value cannot be read as a comma
# list; prints nothing and returns 1 when it can.
#
# Every list-valued key is consumed with `IFS=',' read -r -a`, and `read` stops
# at the first newline - so a value that spans lines is NARROWED to its first
# line, with no error, and the consumer acts on a list it was never given
# (TRACKER §2(c)). The config loader joins YAML sequences before they reach a
# consumer; a value exported into the process is applied on top of every YAML
# layer and never passes the loader. A consumer that cannot read its own
# configuration must fail, not narrow, and this is the one test for "cannot
# read": a newline, or the residue of a YAML list that arrived unjoined.
# None of these shapes can be a real entry in any of the lists that use it.
# -----------------------------------------------------------------------------
manifest_comma_list_malformed_reason() {
    local raw="${1:-}" reason="" shape
    # A newline ANYWHERE is refused, at either end too. The consumers split the
    # value they were given, not a tidied copy: with a leading newline `read`
    # takes the empty first line and the list is empty, which for the security
    # scan means "no private files" and a clean report over a tracked secret.
    # (A first cut of the trim below dropped newlines with the other
    # whitespace and opened exactly that; found in review, never released.)
    if [[ "$raw" == *$'\n'* ]]; then
        reason="it spans multiple lines (a YAML list, not a comma-separated string)"
    else
        # The shape tests look past whitespace around the value - the same
        # class every consumer trims its entries with. Every consumer trims, so
        # " [a, b] " reached them as a list whose middle entries matched while
        # the bracket tests, run on the untrimmed value, never fired. Trimming
        # less than the consumers (spaces and tabs only, in a first cut) let
        # "[.env,x" after a carriage return through as the entry "[.env". A
        # newline cannot reach this trim: it is refused above.
        shape="${raw#"${raw%%[![:space:]]*}"}"
        shape="${shape%"${shape##*[![:space:]]}"}"
        case "$shape" in
            '- '*|'-') reason="it begins with a YAML block-sequence marker (\"- \")" ;;
            '['*)      reason="it begins with \"[\" (a YAML flow sequence, not a comma-separated string)" ;;
            *']')      reason="it ends with \"]\" (a YAML flow sequence, not a comma-separated string)" ;;
        esac
    fi
    [[ -n "$reason" ]] || return 1
    printf '%s\n' "$reason"
    return 0
}

# -----------------------------------------------------------------------------
# True when a file holds no text at all: zero bytes, or whitespace only.
#   manifest_file_is_blank <file>
#
# This is the test for "replacing this file loses nothing" (TRACKER §3(b)). The
# two .gitignore writers used to ask a different question - does it hold any
# RULE - and so counted a file of comments as empty and wrote ~200 lines over a
# placeholder somebody had written on purpose. A comment is text a person
# wrote; only the absence of any text makes a replacement free.
#
# A missing or unreadable file is not blank: the callers decide "create"
# separately, and an unreadable file must never be judged safe to replace.
#
# Two details, each found by a reviewer running it:
#   - `LC_ALL=C`. In a UTF-8 locale grep does not match a byte that is not
#     valid UTF-8, so a file written in a legacy 8-bit encoding with no ASCII
#     character in it (a CP1251 rule, say) read as blank and was replaced.
#     Byte-wise, any non-whitespace byte is text.
#   - Blank means grep RAN and found nothing (status 1). A grep that could not
#     read the file exits 2, and `! grep -q` would have called that blank too.
# -----------------------------------------------------------------------------
manifest_file_is_blank() {
    local file="${1:-}" rc=0
    [[ -n "$file" && -f "$file" && -r "$file" ]] || return 1
    LC_ALL=C grep -q '[^[:space:]]' "$file" 2>/dev/null || rc=$?
    [[ "$rc" -eq 1 ]]
}

# -----------------------------------------------------------------------------
# Replace a file's contents atomically, keeping its permission bits (TRACKER §3).
#   manifest_replace_file_atomically <target> <source-file | ->
#
# The one rule for landing content on a user-owned file, stated in
# manifest-install-paths.sh and applied piecemeal before this helper existed:
#   1. stage in a temp BESIDE the target (`mktemp "${target}.XXXXXX"`), so the
#      rename stays on one filesystem and is atomic — a scratch-dir temp under
#      $TMPDIR crosses devices in a container, where mv degrades to copy+unlink;
#   2. reapply the target's own mode (or the umask default for a new file) —
#      mktemp creates 0600 and a rename carries the temp's bits onto the target,
#      which is how eight tracked files in this repo silently became 0600;
#   3. check the rename, and on any failure leave the target untouched.
# `-` reads the new contents from stdin. The source file is the caller's to
# remove. Returns 1 with the target untouched on any failure.
# -----------------------------------------------------------------------------
manifest_replace_file_atomically() {
    local target="$1" source="${2:-}" staged mode
    [ -n "$target" ] || return 1
    if [ "$source" != "-" ] && [ ! -f "$source" ]; then
        log_error "Cannot replace $target: source file is missing: ${source:-<none>}"
        return 1
    fi
    # Write THROUGH a symlink, as the redirects this replaced did: resolve the
    # link chain so the mode is read from, and the rename lands on, the real
    # file. Renaming onto the link path itself would turn a symlinked README
    # into a regular file carrying the link's own bits (measured: 755).
    local hops=0 link
    while [ -L "$target" ] && [ "$hops" -lt 32 ]; do
        link="$(readlink "$target")" || break
        case "$link" in
            /*) target="$link" ;;
            *)  target="$(dirname "$target")/$link" ;;
        esac
        hops=$((hops + 1))
    done
    if [ -L "$target" ]; then
        log_error "Cannot replace $1: symlink chain too deep"
        return 1
    fi
    if [ -e "$target" ] && [ ! -f "$target" ]; then
        # `mv -f file dir` would move INTO a directory and report success.
        log_error "Cannot replace $1: not a regular file"
        return 1
    fi
    if ! mkdir -p "$(dirname "$target")" 2>/dev/null; then
        log_error "Cannot replace $target: its directory cannot be created"
        return 1
    fi
    if ! staged="$(mktemp "${target}.XXXXXX" 2>/dev/null)"; then
        log_error "Cannot replace $target: could not stage a temporary file beside it"
        return 1
    fi
    if [ "$source" = "-" ]; then
        cat > "$staged"
    else
        cat "$source" > "$staged"
    fi || {
        log_error "Cannot replace $target: staging its new contents failed; the existing file is untouched"
        rm -f "$staged"
        return 1
    }
    mode="$(manifest_file_mode "$target" 2>/dev/null || true)"
    [ -n "$mode" ] || mode="$(printf '%o' "$(( 0666 & ~0$(umask) ))")"
    if ! chmod "$mode" "$staged" 2>/dev/null; then
        # Landing the 0600 temp anyway is the exact clobber this helper exists
        # to prevent, so a failed chmod is a failed replace.
        log_error "Cannot replace $target: could not set mode $mode on the staged file; the existing file is untouched"
        rm -f "$staged"
        return 1
    fi
    if ! mv -f "$staged" "$target" 2>/dev/null; then
        log_error "Cannot replace $target: rename failed; the existing file is untouched"
        rm -f "$staged"
        return 1
    fi
    return 0
}

# -----------------------------------------------------------------------------
# JSON helpers — minimal hand-rolled emitters so --json works without jq.
# We only support the small subset of JSON the CLI actually emits: strings,
# numbers/booleans/null (caller-classified), and flat arrays/objects.
# -----------------------------------------------------------------------------

# Escape a string for inclusion as a JSON string literal.
# Echoes the escaped value WITHOUT surrounding quotes.
_json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"     # backslash first
    s="${s//\"/\\\"}"     # double quote
    s="${s//$'\n'/\\n}"   # newline
    s="${s//$'\r'/\\r}"   # carriage return
    s="${s//$'\t'/\\t}"   # tab
    # Any remaining C0 control byte must be \u-escaped (RFC 8259) or the line is
    # invalid JSON — matters for the apply-event audit log, whose value is being
    # machine-parseable. Only pay the per-char loop when one is actually present;
    # the common path (no control bytes) skips it entirely.
    if [[ "$s" == *[$'\x01'-$'\x1f']* ]]; then
        local out="" c i
        for (( i=0; i<${#s}; i++ )); do
            c="${s:i:1}"
            [[ "$c" == [$'\x01'-$'\x1f'] ]] && printf -v c '\\u%04x' "'$c"
            out+="$c"
        done
        s="$out"
    fi
    printf '%s' "$s"
}

# Emit `"key":"value"` with the value quoted-and-escaped. Caller handles
# trailing commas if any.
_json_kv_str() {
    printf '"%s":"%s"' "$(_json_escape "$1")" "$(_json_escape "$2")"
}

# Emit `"key":<value>` raw — for booleans, numbers, or pre-built JSON.
_json_kv_raw() {
    printf '"%s":%s' "$(_json_escape "$1")" "$2"
}

# Detect whether a value should be JSON-classified as bool/null/number, else
# fall through to a quoted string. Echoes the JSON form.
_json_value() {
    local v="$1"
    case "$v" in
        true|false|null) printf '%s' "$v" ;;
        '') printf '""' ;;
        *)
            if [[ "$v" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
                printf '%s' "$v"
            else
                printf '"%s"' "$(_json_escape "$v")"
            fi
            ;;
    esac
}

# -----------------------------------------------------------------------------
# Apply-event audit log (CLI tracker §5.8). Append-only NDJSON record of every
# apply that crosses the apply boundary: who authorized which plan, when, and
# whether the authorization succeeded. This is the *who-authorized-what-when*
# compliance record; per-run diagnostic logs (§5.6) are the separate
# *what-happened-for-debug* record. Mirrors workspace cross-cut §1.2.
#
# One line per apply attempt. Every string field is routed through
# manifest_redact so no token-shaped value can land in the audit log. The log
# lives under the preserved global-state dir (in preserved_subdirs, so an
# upgrade swap never wipes it; NOT under manifest_install_paths_cache_dirs, so
# the runtime cache sweep never collects it). Best-effort: a failure to write
# the audit line must never abort the apply, so every error path returns 0.
#
# Two events are emitted per apply (CLI tracker §8.3a): an "authorized" event at
# the apply guard recording who authorized which plan and whether the
# *confirmation* succeeded, and a "completed" event after the workflow runs
# carrying the REAL workflow rc. An auditor reading only the authorization event
# would see a clean success for a ship that later failed at push/gate; the
# completion event closes that gap. The optional gate_status field (§8.3b)
# records the release-gate disposition (none/unverified/verified-local/...) so a
# fail-open or env-var bypass is observable in the durable log.
#
# Usage: manifest_audit_apply_event SOURCE COMMAND SCOPE PLAN_HASH EXIT_STATUS \
#                                   [EVENT] [GATE_STATUS] [GATE_LAYER] [GATE_REASON]
#   EVENT       defaults to "authorized" (the pre-apply guard event); the
#               completion path passes "completed".
#   GATE_STATUS optional release-gate disposition; emitted only when non-empty.
#   GATE_LAYER  which config layer set release.gate, and
#   GATE_REASON the operator's release.gate_reason — both optional, both emitted
#               only when non-empty (§81). A bypass is the one gate disposition
#               an auditor has to be able to JUDGE rather than merely count, and
#               "who turned it off and why" is that judgement. Free text reaches
#               _json_escape here like every other field, which C0-escapes and
#               quotes it; the caller has separately stripped control characters
#               so the same value is safe in the plain key=value status file.
# Existing 5-arg callers are unchanged: all four are trailing optionals.
# -----------------------------------------------------------------------------
manifest_audit_apply_event() {
    local event_source="$1" command="$2" scope="$3" plan_hash="$4" exit_status="$5"
    local event="${6:-authorized}" gate_status="${7:-}"
    local gate_layer="${8:-}" gate_reason="${9:-}"
    local actor ts state_dir audit_dir audit_file line

    actor="${MANIFEST_CLI_ACTOR:-${USER:-$(id -un 2>/dev/null || echo unknown)}}"
    ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

    if declare -F manifest_install_paths_global_state_dir >/dev/null 2>&1; then
        state_dir="$(manifest_install_paths_global_state_dir)"
    else
        state_dir="$HOME/.manifest-cli"
    fi
    audit_dir="$state_dir/audit"
    audit_file="$audit_dir/apply-events.ndjson"
    # The audit log is the compliance record a missed token shape would sit in,
    # so lock it down (§8.3d): dir 0700, file 0600. umask 077 in a subshell makes
    # the create-with-mode atomic (no 0644 window). Best-effort: a umask/mkdir
    # failure must never abort the apply (the "audit never aborts a ship"
    # contract), and chmod after the fact repairs a dir that pre-existed 0755.
    ( umask 077; mkdir -p "$audit_dir" ) 2>/dev/null || return 0
    chmod 700 "$audit_dir" 2>/dev/null || true

    # Single O_APPEND write of one short line: atomic on local POSIX filesystems
    # regardless of PIPE_BUF (that governs pipes, not regular-file appends).
    # Fleet ship is sequential, so the only concurrency is independent manifest
    # processes; on a network filesystem append-atomicity is not guaranteed.

    line="{$(_json_kv_str "ts" "$ts"),"
    line+="$(_json_kv_str "actor" "$(manifest_redact "$actor")"),"
    line+="$(_json_kv_str "source" "$(manifest_redact "$event_source")"),"
    line+="$(_json_kv_str "event" "$(manifest_redact "$event")"),"
    line+="$(_json_kv_str "command" "$(manifest_redact "$command")"),"
    line+="$(_json_kv_str "scope" "$(manifest_redact "$scope")"),"
    line+="$(_json_kv_str "plan_hash" "$(manifest_redact "$plan_hash")"),"
    # Gate disposition is part of the completion record; emit only when present
    # so the authorization event's shape is unchanged for existing consumers.
    if [ -n "$gate_status" ]; then
        line+="$(_json_kv_str "gate_status" "$(manifest_redact "$gate_status")"),"
    fi
    if [ -n "$gate_layer" ]; then
        line+="$(_json_kv_str "gate_layer" "$(manifest_redact "$gate_layer")"),"
    fi
    if [ -n "$gate_reason" ]; then
        line+="$(_json_kv_str "gate_reason" "$(manifest_redact "$gate_reason")"),"
    fi
    line+="$(_json_kv_raw "exit_status" "$(_json_value "$exit_status")")}"

    # Create the file 0600 before the first append (umask 077 covers the touch),
    # so the record is never world-readable even for a single write window.
    if [ ! -e "$audit_file" ]; then
        ( umask 077; : >> "$audit_file" ) 2>/dev/null || true
        chmod 600 "$audit_file" 2>/dev/null || true
    fi
    printf '%s\n' "$line" >> "$audit_file" 2>/dev/null || return 0
    return 0
}

# -----------------------------------------------------------------------------
# Per-run diagnostic ship log (CLI tracker §5.6). A timestamped plain-text log
# of one ship run — each step boundary, the step's exit status, and any captured
# stderr — so when a ship leaves the install or repo in an unexpected state,
# diagnosis is "read the file" instead of guessing from git log + brew Cellar
# timestamps. This is the *what-happened-for-debug* record; the apply-event
# audit log above is the separate *who-authorized-what-when* compliance record.
#
# The log lives under manifest_install_paths_logs_dir() — in preserved_subdirs
# (an upgrade swap never wipes it) and deliberately NOT under
# manifest_install_paths_cache_dirs (the TTL-gated runtime cache sweep must
# never collect a forensic log). Growth is bounded by keep-last-N rotation
# (manifest_ship_log_rotate), not by the cache sweep.
#
# Every line that can carry interpolated values — step labels and captured
# stderr — is routed through manifest_redact so a token-shaped value can never
# land in the log. Best-effort throughout: a logging failure must never abort a
# ship, so every error path returns 0. The active log path is carried in
# MANIFEST_CLI_SHIP_LOG_FILE for the duration of the run.
# -----------------------------------------------------------------------------

# Resolve the logs dir, tolerating shared-utils being sourced before
# install-paths (mirrors the audit emitter's fallback).
_manifest_ship_log_dir() {
    if declare -F manifest_install_paths_logs_dir >/dev/null 2>&1; then
        manifest_install_paths_logs_dir
    else
        echo "$HOME/.manifest-cli/logs"
    fi
}

# Number of past ship logs to retain. One self-describing knob: an integer count
# of runs to keep. <1 disables rotation (keep everything).
MANIFEST_CLI_SHIP_LOG_KEEP=${MANIFEST_CLI_SHIP_LOG_KEEP:-20}

# Begin a per-run log. Echoes the log path (also exported as
# MANIFEST_CLI_SHIP_LOG_FILE) so the caller can reference it; returns 0 even if
# the file can't be created so a ship never aborts on logging.
# Usage: manifest_ship_log_begin COMMAND
manifest_ship_log_begin() {
    local command="$1"
    local dir ts file
    dir="$(_manifest_ship_log_dir)"
    # Diagnostic logs can carry captured stderr that a missed redaction pattern
    # left token-shaped, so lock them down like the audit log (§8.3d): dir 0700,
    # files 0600, created with mode under umask 077 to avoid a 0644 window.
    # Best-effort: a perm failure must never abort a ship.
    ( umask 077; mkdir -p "$dir" ) 2>/dev/null || { export MANIFEST_CLI_SHIP_LOG_FILE=""; return 0; }
    chmod 700 "$dir" 2>/dev/null || true
    # ship-<ts> sorts logs by start time. The date stamp is only second-resolved,
    # so a PID + $RANDOM suffix guarantees uniqueness when two runs start in the
    # same second (e.g. a ship and its auto-followup-patch) — otherwise they
    # would append into one file and the diagnostic record would conflate runs.
    ts="$(date -u +"%Y%m%dT%H%M%SZ")"
    file="$dir/ship-${ts}-$$${RANDOM}.log"
    ( umask 077; : >> "$file" ) 2>/dev/null || true
    chmod 600 "$file" 2>/dev/null || true
    {
        printf 'ship-log v1\n'
        printf 'started: %s\n' "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
        printf 'command: %s\n' "$(manifest_redact "$command")"
        printf 'actor:   %s\n' "$(manifest_redact "${MANIFEST_CLI_ACTOR:-${USER:-$(id -un 2>/dev/null || echo unknown)}}")"
        printf -- '---\n'
    } >> "$file" 2>/dev/null || { export MANIFEST_CLI_SHIP_LOG_FILE=""; return 0; }
    export MANIFEST_CLI_SHIP_LOG_FILE="$file"
    manifest_ship_log_rotate
    printf '%s' "$file"
    return 0
}

# Record a step boundary with its exit status and optional captured stderr.
# Usage: manifest_ship_log_step STEP EXIT_STATUS [CAPTURED_STDERR]
manifest_ship_log_step() {
    local step="$1" exit_status="$2" captured="${3:-}"
    local file="${MANIFEST_CLI_SHIP_LOG_FILE:-}"
    [ -n "$file" ] || return 0
    {
        printf '%s  step=%s  exit=%s\n' \
            "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
            "$(manifest_redact "$step")" \
            "$exit_status"
        if [ -n "$captured" ]; then
            # Indent and redact every captured stderr line so no token leaks.
            while IFS= read -r line || [ -n "$line" ]; do
                printf '    stderr: %s\n' "$(manifest_redact "$line")"
            done <<< "$captured"
        fi
    } >> "$file" 2>/dev/null || return 0
    return 0
}

# Close out a per-run log with the overall result and the step it stopped at.
# Usage: manifest_ship_log_end RESULT [LAST_STEP]
manifest_ship_log_end() {
    local result="$1" last_step="${2:-}"
    local file="${MANIFEST_CLI_SHIP_LOG_FILE:-}"
    [ -n "$file" ] || return 0
    {
        printf -- '---\n'
        printf 'ended:   %s\n' "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
        printf 'result:  %s\n' "$(manifest_redact "$result")"
        [ -n "$last_step" ] && printf 'last_step: %s\n' "$(manifest_redact "$last_step")"
    } >> "$file" 2>/dev/null || return 0
    return 0
}

# Keep only the most recent MANIFEST_CLI_SHIP_LOG_KEEP ship logs; delete older
# ones. Tied to a TTL marker (rotate.last) so the prune runs at most once per
# MANIFEST_CLI_SHIP_LOG_ROTATE_PERIOD seconds — a burst of ships in one window
# doesn't re-scan the dir on every run. Best-effort; returns 0 always.
MANIFEST_CLI_SHIP_LOG_ROTATE_PERIOD=${MANIFEST_CLI_SHIP_LOG_ROTATE_PERIOD:-3600}
manifest_ship_log_rotate() {
    local keep="${MANIFEST_CLI_SHIP_LOG_KEEP:-20}"
    [[ "$keep" =~ ^[0-9]+$ ]] || keep=20
    [ "$keep" -lt 1 ] && return 0

    local dir marker period now last
    dir="$(_manifest_ship_log_dir)"
    [ -d "$dir" ] || return 0
    marker="$dir/rotate.last"
    period="${MANIFEST_CLI_SHIP_LOG_ROTATE_PERIOD:-3600}"
    [[ "$period" =~ ^[0-9]+$ ]] || period=3600

    now="$(date -u +%s)"
    last=0
    if [ -f "$marker" ]; then
        last="$(tr -d '[:space:]' < "$marker" 2>/dev/null || echo 0)"
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
    fi
    # period 0 disables the TTL gate (rotate every call) — used by tests.
    if [ "$period" -gt 0 ] && [ $((now - last)) -lt "$period" ]; then
        return 0
    fi

    # Newest-first by name (the ship-<ts> stamp sorts lexically by time); drop
    # everything past the keep count. The rotate marker itself is not a log.
    local f n=0
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        n=$((n + 1))
        [ "$n" -le "$keep" ] && continue
        rm -f "$f" 2>/dev/null || true
    done < <(find "$dir" -maxdepth 1 -type f -name 'ship-*.log' 2>/dev/null | sort -r)

    printf '%s\n' "$now" > "$marker" 2>/dev/null || true
    return 0
}

# Echo the path of the most recent prior ship log (newest by name), or nothing.
# The newest log in the per-USER directory: it may belong to another repo's ship, so
# nothing decides from it. A repo's own unfinished release is read from its in-flight
# record (manifest_ship_repo_unfinished), which names the log that release wrote.
manifest_ship_log_latest() {
    local dir
    dir="$(_manifest_ship_log_dir)"
    [ -d "$dir" ] || return 0
    find "$dir" -maxdepth 1 -type f -name 'ship-*.log' 2>/dev/null | sort -r | head -n1
    return 0
}

# Echo the last recorded step label from a ship log, for a "stopped at step X"
# report. Reads the trailing `last_step:` footer if present, else
# the final `step=` boundary line.
# Usage: manifest_ship_log_last_step LOGFILE
manifest_ship_log_last_step() {
    local file="$1"
    [ -n "$file" ] && [ -f "$file" ] || return 0
    local footer
    footer="$(grep '^last_step: ' "$file" 2>/dev/null | tail -n1)"
    if [ -n "$footer" ]; then
        printf '%s' "${footer#last_step: }"
        return 0
    fi
    local last
    last="$(grep '  step=' "$file" 2>/dev/null | tail -n1)"
    [ -n "$last" ] || return 0
    last="${last#*step=}"
    printf '%s' "${last%%  exit=*}"
    return 0
}

# Common validation functions
# Common path resolution utilities
get_script_dir() {
    echo "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
}

get_script_parent_dir() {
    echo "$(dirname "$(get_script_dir)")"
}

get_project_root() {
    # Try to find project root by looking for VERSION file
    local current_dir="$(pwd)"
    local search_dir="$current_dir"
    
    # Search up to 5 levels for VERSION file
    for i in {1..5}; do
        if [[ -f "$search_dir/VERSION" ]]; then
            echo "$search_dir"
            return 0
        fi
        search_dir="$(dirname "$search_dir")"
    done
    
    # Fallback to current directory
    echo "$current_dir"
}

# Check if we're running from the installation directory
is_installation_directory() {
    local current_dir="$1"
    local install_location="${MANIFEST_CLI_INSTALL_LOCATION:-$HOME/.manifest-cli}"

    if [ -z "$current_dir" ]; then
        current_dir="$(pwd)"
    fi

    # Check if current directory is the installation directory
    if [[ "$current_dir" == "$install_location" ]]; then
        return 0
    fi

    # Check if current directory is a subdirectory of installation directory
    if [[ "$current_dir" == "$install_location"/* ]]; then
        return 0
    fi

    # Also check legacy location for security
    local legacy_path="/usr/local/share/manifest-cli"
    if [[ "$current_dir" == "$legacy_path" ]] || [[ "$current_dir" == "$legacy_path"/* ]]; then
        return 0
    fi

    return 1
}

# Validate and ensure we're running from repository root
validate_repository_root() {
    local current_dir="$(pwd)"
    local git_root=""
    
    # SECURITY: Prevent running from installation directory
    if is_installation_directory "$current_dir"; then
        log_error "❌ SECURITY ERROR: Cannot run Manifest CLI from installation directory"
        log_error "   Installation directory: ${MANIFEST_CLI_INSTALL_LOCATION:-$HOME/.manifest-cli}"
        log_error "   Current directory: $current_dir"
        log_error ""
        log_error "💡 Please run Manifest CLI from your project directory instead:"
        log_error "   cd /path/to/your/project"
        log_error "   manifest [command]"
        return 1
    fi
    
    # Check if we're in a git repository
    if ! git rev-parse --git-dir >/dev/null 2>&1; then
        log_error "Not in a Git repository. Please run Manifest from within a Git repository."
        return 1
    fi
    
    # Get the git repository root
    git_root="$(git rev-parse --show-toplevel 2>/dev/null)"
    if check_string_empty "$git_root"; then
        log_error "Could not determine Git repository root"
        return 1
    fi
    
    # Check if current directory is the repository root
    if compare_strings "$current_dir" "!=" "$git_root"; then
        log_error "Manifest must be run from the repository root directory"
        log_error "Current directory: $current_dir"
        log_error "Repository root: $git_root"
        log_error ""
        log_error "Please run: cd \"$git_root\" && manifest $*"
        return 1
    fi
    
    # Additional validation: ensure we have a .git directory
    if ! check_directory_exists ".git"; then
        log_error "No .git directory found in current location"
        return 1
    fi
    
    log_debug "Repository root validation passed: $current_dir"
    return 0
}

# Ensure we're in repository root and change directory if needed
ensure_repository_root() {
    local current_dir="$(pwd)"
    local git_root=""
    
    # Check if we're in a git repository
    if ! git rev-parse --git-dir >/dev/null 2>&1; then
        log_error "Not in a Git repository. Please run Manifest from within a Git repository."
        return 1
    fi
    
    # Get the git repository root
    git_root="$(git rev-parse --show-toplevel 2>/dev/null)"
    if check_string_empty "$git_root"; then
        log_error "Could not determine Git repository root"
        return 1
    fi
    
    # Check if current directory is the repository root
    if compare_strings "$current_dir" "!=" "$git_root"; then
        log_warning "Not running from repository root. Changing to repository root..."
        log_warning "From: $current_dir"
        log_warning "To: $git_root"
        
        # Change to repository root
        if ! cd "$git_root"; then
            log_error "Failed to change to repository root: $git_root"
            return 1
        fi
        
        log_success "Changed to repository root: $git_root"
    fi
    
    # Additional validation: ensure we have a .git directory
    if ! check_directory_exists ".git"; then
        log_error "No .git directory found in current location"
        return 1
    fi
    
    log_debug "Repository root ensured: $(pwd)"
    return 0
}

# Require that a Git work tree exists. With no $2 the subject is the caller's
# cwd — the "run this from inside a repo" contract that `manifest status repo`,
# prep, refresh and ship repo enforce. Pass $2 to check an EXPLICIT target
# instead: a caller that already resolved which repository it is acting on must
# have that repository validated, not whatever directory it happens to be
# standing in. Without the parameter such a caller gets a vacuous check whenever
# its cwd is any git repo at all, and a false refusal whenever its cwd is not
# one — the verdict tracks the ambient directory rather than the subject.
manifest_repo_scope_require_git() {
    local replay_command="${1:-manifest status repo}"
    local target="${2:-}"
    local subject_dir subject_label

    if [[ -n "$target" ]]; then
        subject_dir="$target"
        subject_label="Target directory: $target"
    else
        subject_dir="$(pwd)"
        subject_label="Current directory: $subject_dir"
    fi

    if git -C "$subject_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        return 0
    fi

    if [[ -n "$target" ]]; then
        log_error "repo scope requires a Git repository at the requested target."
        log_error "$subject_label"
        log_error ""
        log_error "The target is not a Git work tree. Initialize or correct it:"
        log_error "  git -C $target init"
        log_error "  $replay_command"
    else
        log_error "repo scope requires running inside a Git repository."
        log_error "$subject_label"
        log_error ""
        log_error "Run from the intended repository folder:"
        log_error "  cd /path/to/repo"
        log_error "  $replay_command"
    fi
    return 1
}

manifest_git_preflight_write_access() {
    local project_root="${1:-${MANIFEST_CLI_PROJECT_ROOT:-$(pwd)}}"
    local operation="${2:-manifest apply}"
    local index_lock probe_dir probe_file

    if ! git -C "$project_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        log_error "Cannot verify Git write access outside a Git work tree."
        log_error "Operation: $operation"
        return 1
    fi

    index_lock="$(git -C "$project_root" rev-parse --git-path index.lock 2>/dev/null || true)"
    probe_dir="$(git -C "$project_root" rev-parse --git-path "manifest-preflight-write-$$-${RANDOM}" 2>/dev/null || true)"
    if [[ -z "$index_lock" || -z "$probe_dir" ]]; then
        log_error "Could not resolve Git metadata paths before apply."
        log_error "Operation: $operation"
        return 1
    fi

    case "$index_lock" in
        /*) ;;
        *) index_lock="$project_root/$index_lock" ;;
    esac
    case "$probe_dir" in
        /*) ;;
        *) probe_dir="$project_root/$probe_dir" ;;
    esac
    probe_file="$probe_dir/probe"

    if [[ -e "$index_lock" ]]; then
        log_error "Git index lock already exists; refusing to mutate files before Git can commit."
        log_error "Lock path: $index_lock"
        log_error "Operation: $operation"
        return 1
    fi

    # Probe Git metadata writability by creating a uniquely-named subdir + file
    # under .git/. Do NOT probe by writing to .git/index.lock — that's a real
    # Git lock; clobbering it (or leaking it on cleanup failure) would block
    # subsequent git operations. If .git/ is writable and index.lock does not
    # exist (checked above), git will be able to claim the lock when it needs to.
    if ! mkdir "$probe_dir" 2>/dev/null; then
        log_error "Git metadata is not writable; refusing to mutate files before Git can commit."
        log_error "Probe path: $probe_dir"
        log_error "Operation: $operation"
        log_error "Run release/apply commands outside restrictive execution sandboxes, or grant the command Git write access."
        return 1
    fi

    if ! : > "$probe_file" 2>/dev/null; then
        rm -rf "$probe_dir" 2>/dev/null || true
        log_error "Git metadata probe file could not be written."
        log_error "Probe path: $probe_file"
        log_error "Operation: $operation"
        return 1
    fi

    if ! rm -f "$probe_file" 2>/dev/null || ! rmdir "$probe_dir" 2>/dev/null; then
        log_error "Git metadata preflight cleanup failed; refusing to continue before mutation."
        log_error "Probe path: $probe_dir"
        log_error "Operation: $operation"
        return 1
    fi
    return 0
}

# Consent model C: is the apply target unambiguous enough to auto-confirm in a
# non-interactive context (after apply intent was given via -y)? Returns 0 iff:
#   * if head_required is true: HEAD is a NAMED branch (not detached).
#     `symbolic-ref --short -q HEAD` prints the branch name even for an unborn
#     branch on a fresh `git init` (e.g. "main" with no commits) — that counts as
#     unambiguous. Detached HEAD prints nothing → ambiguous.
#   * if origin_required is true: `git remote get-url origin` succeeds (a
#     non-empty origin remote exists).
# git-root existence is guaranteed by the manifest_repo_scope_require_git call
# at the top of the gate, so it is not re-checked here.
#
# Both requirements default to TRUE, so every existing caller (ship, init,
# refresh, pr) keeps byte-identical semantics.
#
# WHEN A REQUIREMENT MAY BE RELAXED. The test is not "does this operation
# publish" — it is: **is the condition being required the operation's own
# premise?** A requirement that the operation exists to establish cannot also
# be its precondition; demanding it makes the operation unreachable rather
# than safe. The qualifying callers are:
#
#   * `cleanup` passes false for BOTH (manifest_cleanup_dispatch). It deletes
#     local, untracked, regenerable files and publishes nothing, so "where
#     will this land" has no content for it.
#
#   * the connect phase of `init` passes origin_required=false, and ONLY when
#     --create-repo-private/--create-repo-public is set
#     (manifest_init_connect_repo). That operation DOES publish — it creates a
#     GitHub repository — so the older wording here ("relaxable only by an
#     operation that PUBLISHES NOTHING", "`cleanup` is the sole such caller")
#     forbade it and was left behind when it landed. It qualifies under the
#     premise rule instead: the flag exists precisely for a repo that has no
#     origin yet, so requiring an origin left it with no state in which it
#     could run. head_required stays TRUE for it — a detached HEAD is still
#     ambiguous, and nothing about creating a remote resolves that.
#
#   * `revert` passes false for BOTH. The target is an explicit local tag or
#     recorded fleet snapshot commit, and checkout deliberately establishes detached
#     HEAD. An existing branch or publishing remote is irrelevant to that target;
#     it creates no commit, tag, or push. Git's checkout protections still apply.
#
# Relaxing a requirement an operation does NOT establish is still forbidden.
# Nothing that commits, tags or pushes to an EXISTING remote may pass false
# for origin_required, and nothing at all should pass false for head_required
# without a reason of this shape written down here.
manifest_repo_scope_target_unambiguous() {
    local git_root="$1"
    local origin_required="${2:-true}"
    local head_required="${3:-true}"
    local head_ref

    if [[ "$head_required" == "true" ]]; then
        head_ref="$(git -C "$git_root" symbolic-ref --short -q HEAD 2>/dev/null)"
        [[ -n "$head_ref" ]] || return 1
    fi

    if [[ "$origin_required" == "true" ]]; then
        git -C "$git_root" remote get-url origin >/dev/null 2>&1 || return 1
    fi
    return 0
}

# Human-readable byte count. Single implementation on purpose: before this there
# was none, and every size that reached a user was either raw bytes or a hand-run
# `du -sh`, which disagree. Integer-only (no bc/awk dependency), rounds to one
# decimal from KB up, and keeps whole bytes below 1024 so a small file never
# reads as "0.0 KB".
manifest_format_bytes() {
    local bytes="${1:-0}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0

    if [ "$bytes" -lt 1024 ]; then
        printf '%s B' "$bytes"
        return 0
    fi

    local -a units=("KB" "MB" "GB" "TB")
    local idx=0
    local scaled="$bytes"
    # Scale by 1024 while the next unit still applies. Track tenths separately so
    # the result carries one decimal without floating point.
    while [ "$scaled" -ge 1048576 ] && [ "$idx" -lt 3 ]; do
        scaled=$((scaled / 1024))
        idx=$((idx + 1))
    done
    # $scaled is now in [1024, 1048576) and units[$idx] is its unit.
    local whole=$((scaled / 1024))
    local tenths=$(((scaled % 1024) * 10 / 1024))
    printf '%s.%s %s' "$whole" "$tenths" "${units[$idx]}"
}

# True when apply consent for an AMBIGUOUS target reached this process from an
# origin the operator actually controls. There are exactly TWO such origins, and
# they are deliberately kept distinct rather than collapsed into one variable:
#
#  (1) MANIFEST_CLI_AUTO_CONFIRM=1 present in the PROCESS ENVIRONMENT AT PROCESS
#      START. Read only through manifest-config.sh's source-time snapshot, never
#      live: `automation.auto_confirm` is a MAPPED key, so reading the variable
#      live let a CLONED REPO's committed manifest.config.yaml take this branch
#      and authorize an apply in exactly the states this gate exists to refuse
#      -- a detached HEAD, or no origin remote (TRACKER §46).
#
#  (2) _MANIFEST_CLI_DELEGATED_APPLY_CONSENT=1 -- fleet's IN-PROCESS delegation.
#      `manifest ship fleet -y` is operator consent given at the fleet level;
#      manifest-fleet.sh then calls manifest_ship_repo
#      in the SAME process image (a subshell, modules already sourced), so that
#      consent can never appear in this process's start environment and origin
#      (1) cannot see it. §46 routed this gate through the process-start snapshot
#      alone, which refused every fleet member sitting on a detached HEAD or
#      without an origin -- the very cases `fleet ship -y` exists to carry
#      through. This is a THIRD provenance, not a loophole in the other two:
#      _confirm_global_config_write does NOT consult it, which is what
#      manifest-fleet.sh's own comment promises ("fleet consent cannot authorize
#      incidental config migration").
#
# Why (2) cannot be forged by a config file -- verified, not assumed. Every
# YAML->env assignment in this CLI funnels through
# _manifest_yaml_export_mapped_value (manifest-yaml.sh), and the variable NAME it
# exports comes from the static _MANIFEST_YAML_TO_ENV table (manifest-yaml.sh:50),
# never from the config file's own key text: the batch reader skips any dot-path
# absent from that table and the per-key reader iterates the table's keys. The
# table is written once by its literal `declare -gA` and is never assigned to
# anywhere in the tree; every one of its targets begins with `MANIFEST_CLI_` and
# none begins with an underscore. The single config key that holds a variable
# NAME -- cloud.api_key_env -- only READS the named variable
# (_manifest_config_apply_secret_env_refs) and writes solely to the fixed
# MANIFEST_CLI_CLOUD_API_KEY. And _manifest_config_capture_process_env_overrides
# admits a name only when it is ALREADY in the process environment AND matches
# `MANIFEST_CLI_*` AND is a mapped key -- three conditions a leading-underscore,
# unmapped, never-exported-by-config name fails. Pinned by
# tests/fleet_delegated_apply_consent.bats.
#
# The declare -F probe: the pre-load snapshot lives in manifest-config.sh, which
# manifest-core.sh sources AFTER this module (:56 vs :38), so this resolves the
# predicate at CALL time rather than depending on source order -- the same shape
# as the declare -F probes already used in this file (:579, :647) and in
# manifest-execution-policy.sh (:87, :121).
#
# The fallback is safe rather than a residual hole IN THIS PROCESS: if
# manifest-config.sh is not loaded then no YAML layer has been read either, so
# the live variable can only have come from the process environment.
#
# That reasoning does NOT survive an exec'd child, and the scope limit is the
# point (TRACKER §59). A child inherits environment variables but not shell
# functions, so the YAML loader can have exported MANIFEST_CLI_AUTO_CONFIRM
# from a repo's committed config while the probe below still misses -- and the
# fallback would then read a config-sourced value as if the operator had set it,
# i.e. §46 verbatim. The protection is that neither this predicate nor
# manifest_repo_scope_confirm_apply is exported, so a child cannot reach this
# line at all; see the export list at the foot of this file. Do not add either
# function to it.
_manifest_repo_scope_auto_confirm_authorized() {
    if [ "${_MANIFEST_CLI_DELEGATED_APPLY_CONSENT:-0}" = "1" ]; then
        return 0
    fi
    if declare -F _manifest_config_auto_confirm_authorized >/dev/null 2>&1; then
        _manifest_config_auto_confirm_authorized
        return $?
    fi
    [[ "${MANIFEST_CLI_AUTO_CONFIRM:-0}" == "1" ]]
}

manifest_repo_scope_confirm_apply() {
    local project_root="${1:-${MANIFEST_CLI_PROJECT_ROOT:-$(pwd)}}"
    local replay_command="${2:-manifest command -y}"
    local origin_required="${3:-true}"
    # See manifest_repo_scope_target_unambiguous for why this is relaxable only
    # by an operation that publishes nothing. Default true keeps every existing
    # caller unchanged.
    local head_required="${4:-true}"
    local git_root branch origin

    # Validate the repository this call is actually about. The gate receives an
    # explicit $project_root and every line below operates on it, so checking
    # the caller's cwd here would let an unrelated ambient repo satisfy the
    # precondition for a target that is not a work tree at all.
    if ! manifest_repo_scope_require_git "$replay_command" "$project_root"; then
        return 1
    fi

    git_root="$(git -C "$project_root" rev-parse --show-toplevel 2>/dev/null || echo "$project_root")"
    branch="$(git -C "$git_root" branch --show-current 2>/dev/null || echo "(detached)")"
    origin="$(git -C "$git_root" remote get-url origin 2>/dev/null || echo "(no origin remote)")"

    echo ""
    if declare -F manifest_repo_identity_block >/dev/null 2>&1; then
        manifest_repo_identity_block "$git_root"
        echo ""
    fi
    echo "Apply target repository"
    echo "-----------------------"
    echo "  Changes will be made to this Git repository only."
    echo "  Git root: $git_root"
    # Redacted: `git remote get-url origin` returns whatever is configured, and a
    # credential-in-URL remote would otherwise print its password on every single
    # apply confirmation. This is a bare echo, so the log_* redaction wiring
    # does not reach it — the call has to be explicit.
    echo "  Origin:   $(manifest_redact "$origin")"
    echo "  Branch:   $branch"
    echo "  Command:  $replay_command"
    echo ""

    # Explicit override: authorize even an ambiguous target. The escape hatch
    # for a detached HEAD / no-origin apply.
    #
    # Consent must come from the OPERATOR -- either the process environment at
    # process start, or a fleet run that already holds -y and is delegating this
    # apply in-process -- and never from a config file (TRACKER §46).
    # `automation.auto_confirm` is a mapped key, so reading the variable live let
    # a CLONED REPO's committed manifest.config.yaml take this branch and
    # authorize an apply in exactly the states this function exists to refuse --
    # a detached HEAD, or no origin remote. See
    # _manifest_repo_scope_auto_confirm_authorized for both origins and for why
    # the delegation flag is closed to config data.
    #
    # The two origins are reported separately: a fleet member's log must say the
    # consent came from `fleet ship -y`, not name an environment variable the
    # operator never set in their shell.
    if _manifest_repo_scope_auto_confirm_authorized; then
        if [ "${_MANIFEST_CLI_DELEGATED_APPLY_CONSENT:-0}" = "1" ]; then
            echo "Auto-confirmed repository target (delegated by fleet -y): $git_root"
        else
            echo "Auto-confirmed repository target (MANIFEST_CLI_AUTO_CONFIRM=1): $git_root"
        fi
        manifest_git_preflight_write_access "$git_root" "$replay_command"
        return $?
    fi

    # -y is full apply authorization — the target is never confirmed by a
    # prompt, whether or not a TTY is attached. An unambiguous target (named
    # branch + origin when required) applies on the strength of -y alone; an
    # ambiguous one is refused (not prompted) — fix the repo, or set
    # MANIFEST_CLI_AUTO_CONFIRM=1 to authorize it explicitly.
    if manifest_repo_scope_target_unambiguous "$git_root" "$origin_required" "$head_required"; then
        echo "Auto-confirmed unambiguous target (apply via -y): $git_root"
        manifest_git_preflight_write_access "$git_root" "$replay_command"
        return $?
    fi

    log_error "Ambiguous apply target (detached HEAD, or no origin remote when one is required); no changes written."
    log_error "Fix the repo (named branch + an origin remote), or set MANIFEST_CLI_AUTO_CONFIRM=1 to authorize explicitly."
    log_error "  Target: $git_root"
    return 1
}

get_modules_dir() {
    local script_dir="$(get_script_dir)"
    # If we're in a module subdirectory, go up to modules root
    if [[ "$script_dir" == */modules/* ]]; then
        echo "$(dirname "$(dirname "$script_dir")")/modules"
    else
        echo "$script_dir/modules"
    fi
}

# Common file operations
ensure_directory() {
    local dir="$1"
    if [[ ! -d "$dir" ]]; then
        log_info "Creating directory: $dir"
        mkdir -p "$dir" || {
            log_error "Failed to create directory: $dir"
            return 1
        }
    fi
}

# Common help function pattern
# Standardized error message functions
show_file_error() {
    log_error "File operation failed: $1"
    return 1
}

show_git_error() {
    log_error "Git operation failed: $1"
    return 1
}

show_config_error() {
    log_error "Configuration error: $1"
    return 1
}

show_validation_error() {
    log_error "Validation failed: $1"
    return 1
}

show_permission_error() {
    log_error "Permission denied: $1"
    return 1
}

show_dependency_error() {
    log_error "Missing dependency: $1"
    echo "Please install $1 and try again"
    return 1
}

# Common error handling functions
show_usage_error() {
    local command="$1"
    log_error "Unknown command: $command"
    echo "Use '$0 help' for usage information"
    exit 1
}

show_required_arg_error() {
    local arg_name="$1"
    local usage="$2"
    log_error "$arg_name is required"
    echo "Usage: $0 $usage"
    return 1
}

# create_main_function() - Removed: unused function that generated boilerplate code

# Input sanitization and validation functions
sanitize_filename() {
    local filename="$1"
    # Remove dangerous characters and limit length
    echo "$filename" | sed 's/[^a-zA-Z0-9._-]//g' | cut -c1-255
}

sanitize_version() {
    local version="$1"
    # Only allow alphanumeric, dots, and hyphens
    echo "${version//[^a-zA-Z0-9.-]/}"
}

sanitize_path() {
    local path="$1"
    # Remove path traversal attempts and normalize
    path="${path//../}"
    path="${path//\/\//\/}"
    path="${path#//}"
    echo "$path"
}

# Canonical ERE for a version string as this CLI GENERATES them, unanchored so
# each consumer can anchor and extend it. manifest_version_next() emits X.Y.Z
# for patch/minor/major and X.Y.Z.R for `revision`, so a pattern that hardcodes
# three segments stops matching the moment a repo ships its first revision —
# and every one of these consumers fails by silently skipping its rewrite, not
# by reporting. The fourth segment is subordinate, so it also DISAPPEARS again
# at the next patch/minor/major: a repo can move between the two shapes
# repeatedly and a pattern must match both. The trailing group is open-ended so
# a repo can change version syntax again mid-lifecycle without another round of
# edits.
#
# Three segments are required, not two: these patterns scan prose and filenames
# for "the version", and a 2+ shape would let an unrelated backticked `3.11` in
# a README win the first-match scan.
#
# Digits and dots only, which is what makes it safe to interpolate into a sed
# replacement — no "/", "&" or "\" can reach the substitution.
#
# NOT interchangeable with MANIFEST_CLI_VERSION_REGEX (config: version.regex):
# that one is user-configurable and validates version INPUT; this one guards
# internal rewrites, so it stays fixed and out of user reach.
_MANIFEST_CLI_VERSION_ERE='[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)*'

validate_version_format() {
    local version="$1"
    local pattern="${MANIFEST_CLI_VERSION_REGEX:-^[0-9]+(\.[0-9]+)*$}"
    
    # Skip validation for template patterns
    if [[ "$version" == *"X"* ]] || [[ "$version" == *"XX"* ]]; then
        log_debug "Skipping validation for template version: $version"
        return 0
    fi
    
    if [[ ! "$version" =~ $pattern ]]; then
        show_validation_error "Invalid version format: $version (expected pattern: $pattern)"
        return 1
    fi
    return 0
}

validate_file_exists() {
    local file="$1"
    
    if [[ ! -f "$file" ]]; then
        show_file_error "File not found: $file"
        return 1
    fi
    return 0
}

validate_directory_exists() {
    local dir="$1"
    
    if [[ ! -d "$dir" ]]; then
        show_file_error "Directory not found: $dir"
        return 1
    fi
    return 0
}

# Export functions for use in other modules
export -f log_debug log_info log_success log_warning log_error log_trace
export -f ensure_directory
export -f show_usage_error show_required_arg_error
export -f _trim_ws normalize_enum_value is_truthy is_falsy
export -f _render_help _render_help_error _manifest_hash_short manifest_plan_fingerprint
export -f manifest_plan_render_field manifest_plan_render_fingerprint_line
export -f manifest_plan_run_dir manifest_plan_fingerprint_persist manifest_plan_fingerprint_warn_on_drift
export -f manifest_preview_exit_code
export -f manifest_redact _manifest_redaction_env_var_names
export -f _json_escape _json_kv_str _json_kv_raw _json_value
export -f manifest_audit_apply_event
export -f _manifest_ship_log_dir manifest_ship_log_begin manifest_ship_log_step
export -f manifest_ship_log_end manifest_ship_log_rotate
export -f manifest_ship_log_latest manifest_ship_log_last_step
export -f get_script_dir get_script_parent_dir get_project_root get_modules_dir
export -f is_installation_directory validate_repository_root ensure_repository_root
# manifest_repo_scope_confirm_apply is deliberately NOT exported (TRACKER §59).
# It hard-calls _manifest_repo_scope_auto_confirm_authorized, which is not
# exported and must not be: in an exec'd child the config predicate's own
# declare -F probe misses (manifest-config.sh exports no such function) and the
# provenance snapshot _MANIFEST_CLI_AUTO_CONFIRM_FROM_ENV is `declare -g`, not
# -gx, so the predicate would fall through to a live read of
# MANIFEST_CLI_AUTO_CONFIRM -- which manifest-yaml.sh's mapped-value export
# writes from a repo's COMMITTED config. Exporting the gate's closure is
# therefore how §46 reopens. The other three are export-safe: they depend only
# on log_error/manifest_redact (exported above) and on declare -F-probed
# optionals. Pinned by tests/consent_gate_not_exported.bats.
export -f manifest_repo_scope_require_git manifest_git_preflight_write_access manifest_repo_scope_target_unambiguous
export -f manifest_format_bytes
export -f show_file_error show_git_error show_config_error
export -f show_validation_error show_permission_error show_dependency_error
export -f sanitize_filename sanitize_version sanitize_path validate_version_format
export -f validate_file_exists validate_directory_exists
export -f manifest_file_mode manifest_replace_file_atomically
