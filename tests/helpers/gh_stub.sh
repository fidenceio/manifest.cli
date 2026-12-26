#!/usr/bin/env bash
# Test stub for the `gh` CLI. Drop into a directory and PATH-prepend it.
#
# Behaviour is driven by env vars so each test can set its own contract:
#   MANIFEST_CLI_GH_STUB_LOG       - file to append invocations to (TSV: epoch \t argv...)
#   MANIFEST_CLI_GH_STUB_EXIT      - exit code for non-`auth status` calls (default 0)
#   MANIFEST_CLI_GH_STUB_AUTH_EXIT - exit code for `gh auth status` (default $MANIFEST_CLI_GH_STUB_EXIT)
#   MANIFEST_CLI_GH_STUB_STDOUT    - text echoed to stdout before exit
#   MANIFEST_CLI_GH_STUB_STDERR    - text echoed to stderr before exit
#   MANIFEST_CLI_GH_STUB_ADD_REMOTE - when true, successful `repo create`
#                                     simulates --remote by adding an origin
#   MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT - when SET, `gh run list ...` prints
#                                     this instead of the generic stdout and
#                                     exits RUN_LIST_EXIT. Set-but-empty means
#                                     "no runs": print nothing, exit 0 — the
#                                     shape gh's --jq gives for an empty list.
#                                     Unset leaves `run list` on the generic
#                                     contract (existing scenarios unchanged).
#   MANIFEST_CLI_GH_STUB_RUN_LIST_EXIT - exit code for `gh run list` when the
#                                     RUN_LIST hook is active (default 0)
#   MANIFEST_CLI_GH_STUB_RUN_LIST_JSON - when SET, a JSON array of runs, newest
#                                     first. `gh run list` applies --event,
#                                     --limit, --json and --jq as gh does, so a
#                                     test can check WHICH run a filter picks;
#                                     the canned STDOUT hook cannot. Needs jq.
#
# The stub never touches the network. Each invocation is recorded so tests
# can assert exactly what was called.

set -u

if [[ -n "${MANIFEST_CLI_GH_STUB_LOG:-}" ]]; then
    printf '%s' "$(date +%s)" >> "$MANIFEST_CLI_GH_STUB_LOG"
    for arg in "$@"; do
        printf '\t%s' "$arg" >> "$MANIFEST_CLI_GH_STUB_LOG"
    done
    printf '\n' >> "$MANIFEST_CLI_GH_STUB_LOG"
fi

if [[ "${1:-}" == "run" && "${2:-}" == "list" \
    && -n "${MANIFEST_CLI_GH_STUB_RUN_LIST_JSON+set}" ]]; then
    event="" limit=20 filter="." fields=""
    shift 2
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --event) event="$2"; shift ;;
            --limit) limit="$2"; shift ;;
            --jq) filter="$2"; shift ;;
            --json) fields="$2"; shift ;;
        esac
        shift
    done
    # Only the requested fields come back, as from gh: a filter that reads a
    # field the query forgot to ask for must see it missing.
    jq -c --arg event "$event" --argjson limit "$limit" --arg fields "$fields" \
        '[.[] | select($event == "" or .event == $event)][:$limit]
            | ($fields | split(",")) as $f
            | map(with_entries(select(.key as $k | $f | index($k))))' \
        <<<"$MANIFEST_CLI_GH_STUB_RUN_LIST_JSON" | jq -r "$filter"
    exit $?
fi

# `gh run list` hook (opt-in, keyed on the variable being SET): lets one test
# drive the CI-verdict pre-flight / completion report while every other stubbed
# call keeps the generic contract. Placed before the generic stdout/stderr
# blocks so a run-list call emits ONLY its own contract.
if [[ "${1:-}" == "run" && "${2:-}" == "list" \
    && -n "${MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT+set}" ]]; then
    if [[ -n "$MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT" ]]; then
        printf '%s\n' "$MANIFEST_CLI_GH_STUB_RUN_LIST_STDOUT"
    fi
    exit "${MANIFEST_CLI_GH_STUB_RUN_LIST_EXIT:-0}"
fi

if [[ -n "${MANIFEST_CLI_GH_STUB_STDOUT:-}" ]]; then
    printf '%s\n' "$MANIFEST_CLI_GH_STUB_STDOUT"
fi
if [[ -n "${MANIFEST_CLI_GH_STUB_STDERR:-}" ]]; then
    printf '%s\n' "$MANIFEST_CLI_GH_STUB_STDERR" >&2
fi

# `gh auth status` gets its own exit hook so we can simulate "installed
# but not authenticated" without forcing every other call to fail.
if [[ "${1:-}" == "auth" && "${2:-}" == "status" ]]; then
    exit "${MANIFEST_CLI_GH_STUB_AUTH_EXIT:-${MANIFEST_CLI_GH_STUB_EXIT:-0}}"
fi

if [[ "${1:-}" == "repo" && "${2:-}" == "create" \
    && "${MANIFEST_CLI_GH_STUB_ADD_REMOTE:-false}" == "true" \
    && "${MANIFEST_CLI_GH_STUB_EXIT:-0}" -eq 0 ]]; then
    target="${3:-}"
    source_dir=""
    remote_name="origin"
    for arg in "$@"; do
        case "$arg" in
            --source=*) source_dir="${arg#--source=}" ;;
            --remote=*) remote_name="${arg#--remote=}" ;;
        esac
    done
    if [[ -n "$source_dir" ]]; then
        [[ "$target" == */* ]] || target="authenticated-user/$target"
        git -C "$source_dir" remote add "$remote_name" "${MANIFEST_CLI_GH_STUB_REMOTE_URL:-git@github.com:${target}.git}"
    fi
fi

exit "${MANIFEST_CLI_GH_STUB_EXIT:-0}"
