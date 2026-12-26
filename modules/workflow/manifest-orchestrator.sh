#!/bin/bash

# Manifest Orchestrator Module
# Coordinates the complete manifest workflow using atomized modules

# Orchestrator module - uses MANIFEST_CLI_PROJECT_ROOT from core module

# Orchestrator module - modules are already sourced by manifest-core.sh

# Ship-failure classification is shared with the fleet recovery report — see
# core/manifest-ship-classify.sh (RED-001: two divergent copies of the
# post-push step set advised rollback of an already-public release). Guard the
# source because this module is also sourced standalone by tests and
# partial-tree subshells, where load order is not guaranteed.
if ! declare -f manifest_ship_recovery_mode >/dev/null 2>&1; then
    _manifest_orch_classify_modules_dir="${MANIFEST_CLI_CORE_MODULES_DIR:-}"
    if [ -z "$_manifest_orch_classify_modules_dir" ]; then
        _manifest_orch_classify_modules_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    fi
    # shellcheck disable=SC1091
    source "$_manifest_orch_classify_modules_dir/core/manifest-ship-classify.sh"
    unset _manifest_orch_classify_modules_dir
fi

_emit_ship_status_file() {
    # Writes key=value lines to $MANIFEST_CLI_SHIP_STATUS_FILE when set.
    # Used by fleet ship to classify per-member outcomes without parsing stdout.
    [[ -n "${MANIFEST_CLI_SHIP_STATUS_FILE:-}" ]] || return 0
    : > "$MANIFEST_CLI_SHIP_STATUS_FILE" 2>/dev/null || return 0
    while [[ $# -ge 2 ]]; do
        # Defense in depth: redact in case a value ever carries a credential.
        printf '%s=%s\n' "$1" "$(manifest_redact "$2")" >> "$MANIFEST_CLI_SHIP_STATUS_FILE"
        shift 2
    done
}

# Report a ship that stopped ON PURPOSE for a documentation handoff (§78).
#
# Deliberately NOT emit_ship_failure_report, and the distinction is the point:
# that report exists to help someone recover from a half-done release, so it
# offers rollback, `git reset --hard`, or `git checkout HEAD -- VERSION
# CHANGELOG.md README.md docs/INDEX.md` depending on how far the ship got. Every
# one of those would tell the driver to throw away the documentation it has just
# been asked to write. A pause has no wreckage to clean up: nothing was
# committed, tagged or pushed, and the only next step is to finish the docs and
# re-run.
#
#   $1 step  $2 version  $3 increment  $4 publish_release  $5 outcome
#   $6 start_sha — HEAD when the ship began, so this report can state what
#                  actually happened instead of asserting "nothing".
emit_ship_pause_report() {
    local step="$1" version="$2" increment="$3" publish_release="$4" outcome="${5:-paused}"
    local start_sha="${6:-}"
    local brief="" replay="manifest ship repo $increment"
    [ "$publish_release" != "true" ] && replay="$replay --local"
    replay="$replay -y"

    if declare -F manifest_handoff_pending >/dev/null 2>&1; then
        brief="$(manifest_handoff_pending "$MANIFEST_CLI_PROJECT_ROOT" | cut -f4)"
    fi

    # What exists NOW, measured — not asserted. A first ship into a repo that
    # was missing scaffolding runs the pre-release auto-commit before this
    # point, so "nothing was committed" would be a plain falsehood, and a
    # report that lies about the tree is the defect this whole feature exists
    # to remove. Count the commits this run actually made.
    local commits_made=0
    if [ -n "$start_sha" ]; then
        commits_made="$(git -C "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}" rev-list --count "${start_sha}..HEAD" 2>/dev/null || echo 0)"
        case "$commits_made" in ''|*[!0-9]*) commits_made=0 ;; esac
    fi

    echo ""
    if [ "$outcome" = "not-verified" ]; then
        echo "⏸️  Documentation handoff — not complete for $version"
        echo "   No release commit, tag or push was made; your edits are untouched on disk."
    else
        echo "⏸️  Documentation handoff — release paused at $version"
        echo "   No release commit, tag or push was made. VERSION and the CHANGELOG skeleton"
        echo "   are written and uncommitted, waiting for the documentation to be finished."
    fi
    if [ "$commits_made" -gt 0 ]; then
        echo "   already committed by this run: $commits_made pre-release auto-commit(s) of files that"
        echo "   were pending before the ship began. The release commit itself has NOT been made."
    fi
    [ -n "$brief" ] && echo "   brief:    $brief"
    echo "   continue: $replay"
    echo "   abandon:  git checkout HEAD -- VERSION CHANGELOG.md && rm -rf \"\$(git rev-parse --git-dir)/manifest-ship/handoff\""
    echo ""

    _emit_ship_status_file \
        result "paused" \
        paused_step "$step" \
        version "$version" \
        tag "none" \
        push_status "not_attempted" \
        homebrew_status "not_applicable" \
        commits_created "$commits_made" \
        brief "${brief:-none}" \
        driver "$(declare -F manifest_driver_describe >/dev/null 2>&1 && manifest_driver_describe || echo unknown)"

    if declare -F manifest_ship_log_end >/dev/null 2>&1; then
        manifest_ship_log_end "paused" "$step"
    fi
    return 0
}

# Run one ship step, recording its boundary in the per-run diagnostic log
# (§5.6). Captures the step's stderr to a scratch file so it can be appended to
# the log (redacted by manifest_ship_log_step) for forensic replay, then
# replays that stderr to the terminal so the operator still sees it. Tracks the
# step label in _MANIFEST_CLI_SHIP_LAST_STEP so a failing run's log footer and
# the failure report agree on where the ship stopped. Returns the step's own
# exit status, so callers keep their existing `if ! _ship_step ...; then` flow.
#
# Stderr is redirected to a file (not tee'd through a process substitution) so
# the capture is exact and race-free: an async tee can outlive the step and
# interleave with the next one, which would corrupt a forensic record. The
# tradeoff is that a step's stderr surfaces after the step finishes rather than
# streaming live — acceptable for these discrete, short-lived boundaries.
# Usage: _manifest_ship_step STEP cmd [args...]
_manifest_ship_step() {
    local step="$1"; shift
    _MANIFEST_CLI_SHIP_LAST_STEP="$step"

    # No log this run (logging disabled or dir uncreatable) → run plainly.
    if [ -z "${MANIFEST_CLI_SHIP_LOG_FILE:-}" ]; then
        "$@"
        return $?
    fi

    local err_file rc
    err_file="$(mktemp "$(manifest_make_scratch_path ship-log)/stderr.XXXXXXXX" 2>/dev/null || true)"
    if [ -z "$err_file" ]; then
        "$@"
        rc=$?
        manifest_ship_log_step "$step" "$rc"
        return $rc
    fi

    # Capture stderr synchronously, then replay it to the terminal.
    "$@" 2>"$err_file"
    rc=$?
    cat "$err_file" >&2 2>/dev/null || true
    manifest_ship_log_step "$step" "$rc" "$(cat "$err_file" 2>/dev/null || true)"
    rm -f "$err_file" 2>/dev/null || true
    return $rc
}

emit_ship_failure_report() {
    local failure_step="$1"
    local start_sha="$2"
    local version="$3"
    local tag_name="$4"
    local push_status="$5"
    local homebrew_status="$6"

    local branch upstream ahead behind commits_created
    branch="$(git branch --show-current 2>/dev/null || echo "unknown")"
    upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || echo "none")"
    ahead="unknown"
    behind="unknown"
    if [ "$upstream" != "none" ]; then
        local lr_counts=""
        lr_counts="$(git rev-list --left-right --count "${upstream}...HEAD" 2>/dev/null || echo "")"
        if [ -n "$lr_counts" ]; then
            behind="$(echo "$lr_counts" | awk '{print $1}')"
            ahead="$(echo "$lr_counts" | awk '{print $2}')"
        fi
    fi

    commits_created="unknown"
    if [ -n "$start_sha" ] && git cat-file -e "$start_sha^{commit}" 2>/dev/null; then
        commits_created="$(git rev-list --count "${start_sha}..HEAD" 2>/dev/null || echo "unknown")"
    fi

    echo ""
    echo "🚨 Ship Failure Report"
    echo "======================"
    echo "   failed step:        ${failure_step}"
    echo "   target version:     ${version:-unknown}"
    echo "   commits created:    ${commits_created}"
    echo "   tag:                ${tag_name:-none}"
    echo "   push status:        ${push_status}"
    echo "   homebrew status:    ${homebrew_status}"
    echo "   branch:             ${branch}"
    echo "   upstream:           ${upstream}"
    echo "   ahead/behind:       ${ahead}/${behind}"
    echo "   start commit:       ${start_sha:-unknown}"
    echo ""
    echo "📋 Git status snapshot:"
    git status --short --branch 2>/dev/null || echo "   (unavailable)"
    echo ""
    echo "🛠️  Recovery commands:"
    # One spelling for "finish this release", used by every branch below that
    # has a tag to finish. The release type is irrelevant to a finish — any
    # ship of this repo plans it first — so the hint names the plain patch
    # form, and the plan form at that: nothing applies without -y.
    local finish_hint="   Finish:      manifest ship repo patch   (plans finishing ${tag_name:-this release}; add -y to apply — it bumps nothing)"
    # Advice is decided by the shared classifier (core/manifest-ship-classify.sh)
    # so this report and the fleet recovery report can never diverge (RED-001).
    local recovery_mode
    recovery_mode="$(manifest_ship_recovery_mode "$push_status" "$failure_step" "$commits_created")"
    if [[ "$recovery_mode" == "post-push" && "$failure_step" == "completion_clean" ]]; then
        echo "   Release artifacts are already pushed. Do not delete the tag or hard-reset unless you are intentionally rolling back a public release."
        echo "   Inspect status:  git status --short"
        if [ -n "$tag_name" ] && [ "$tag_name" != "none" ]; then
            echo "   Inspect commits: git log --oneline ${tag_name}..HEAD"
            echo "   Verify tag:      git ls-remote --tags origin ${tag_name}"
        fi
    elif [[ "$recovery_mode" == "post-push" ]]; then
        echo "   Release artifacts are already pushed. Do not delete the tag or hard-reset unless you are intentionally rolling back a public release."
        echo "$finish_hint"
        echo "   Retry branch push if needed: git push origin ${branch}"
        if [ -n "$tag_name" ] && [ "$tag_name" != "none" ]; then
            echo "   Verify tag:  git ls-remote --tags origin ${tag_name}"
        fi
    elif [[ "$recovery_mode" == "partial-push" ]]; then
        # §8.1a: the push reached some remotes but not all. Public state exists
        # wherever it landed, so a hard reset / tag delete would diverge from a
        # remote that already serves the release.
        echo "   Push reached some remotes but not all — the release is already public on every remote marked success below."
        echo "   Do NOT hard-reset or delete the tag: a remote that has the release already serves it."
        local _pr_entry _pr_remote _pr_state _pr_refspec
        _pr_refspec="${branch}"
        if [ -n "$tag_name" ] && [ "$tag_name" != "none" ]; then
            _pr_refspec="${branch} ${tag_name}"
        fi
        for _pr_entry in "${_MANIFEST_CLI_GIT_PUSH_REMOTE_RESULTS[@]}"; do
            _pr_remote="${_pr_entry%%|*}"
            _pr_state="${_pr_entry##*|}"
            echo "   Remote ${_pr_remote}: ${_pr_state}"
            if [ "$_pr_state" != "success" ]; then
                echo "      Retry:    git push ${_pr_remote} ${_pr_refspec}"
            fi
        done
        echo "$finish_hint"
        echo "   Note: finishing re-pushes every configured remote, but its remote status lines check origin only."
    elif [[ "$failure_step" == "auto_commit" ]]; then
        # §82: the pre-bump sweep failed, so this run wrote nothing — there is
        # no push to retry and nothing of Manifest's to revert.
        echo "   Nothing was written by this run; your pending files are untouched."
        echo "   Fix the cause above (a hook's output, or git's), then re-run the ship."
    elif manifest_ship_step_is_finish "$failure_step"; then
        # A finish made nothing, and an unreachable remote reads exactly like
        # a missing tag — so "Remove tag" here would be advice to delete a tag
        # that may already be public.
        echo "   This run created nothing: the release commit and ${tag_name:-the tag} already existed."
        echo "   Do NOT delete the tag or reset — an earlier attempt may already have published them."
        if [[ "$push_status" != "success" ]]; then
            echo "   Retry push:  git push origin ${branch} ${tag_name}"
        fi
        echo "$finish_hint"
    elif [ -n "$tag_name" ] && [ "$tag_name" != "none" ] \
        && ! git rev-parse -q --verify "refs/tags/${tag_name}^{commit}" >/dev/null 2>&1; then
        # The ship stopped before the tag existed (a failed create_tag). There
        # is no tag to push, remove or finish, and "Finish:" here would send
        # the operator to a command that plans the NEXT version instead.
        echo "   The tag ${tag_name} was not created, so nothing was pushed and there is nothing to finish."
    elif [ -n "$tag_name" ] && [ "$tag_name" != "none" ]; then
        echo "   Retry push:  git push origin ${branch} ${tag_name}"
        echo "$finish_hint"
        echo "   Remove tag:  git tag -d ${tag_name}"
    else
        echo "   Retry push:  git push origin ${branch}"
    fi
    case "$recovery_mode" in
        rollback)
            # A verified positive commit count: reset --hard only discards the
            # commits this run created (nothing public exists in this mode).
            if [ -n "$start_sha" ]; then
                echo "   Roll back:   git reset --hard ${start_sha}"
            fi
            ;;
        checkout-files)
            # §9.10: zero commits created — a hard reset would erase UNCOMMITTED
            # work unrecoverably (no commit, no reflog, no stash). Revert only
            # the files the ship generates. The destructive command is not even
            # named here, so it cannot be copy-pasted from this report.
            echo "   No commits were created by this run — do NOT hard-reset; it would erase uncommitted work unrecoverably."
            echo "   Revert ship-generated files instead:"
            echo "                git checkout HEAD -- VERSION CHANGELOG.md README.md docs/INDEX.md"
            ;;
        no-destructive)
            # §9.10 fail-safe: an unverifiable commit count must not authorize a
            # destructive command (§6: absence is not a value). The auto-commit
            # step lands here by design (§82) — its count IS verifiable, but the
            # only files in play are the operator's own — so say that instead.
            if [[ "$failure_step" != "auto_commit" ]] && ! manifest_ship_step_is_finish "$failure_step"; then
                echo "   (rollback advice suppressed: the commits-created count is unverifiable, so no destructive command is advised)"
            fi
            ;;
    esac
    echo ""

    _emit_ship_status_file \
        result failed \
        failure_step "$failure_step" \
        version "${version:-}" \
        tag "${tag_name:-}" \
        push_status "$push_status" \
        homebrew_status "$homebrew_status" \
        commits_created "$commits_created"

    # Close the per-run diagnostic log (§5.6) on the failure path, and note the
    # step in the in-flight record when this failure belongs to the release it
    # describes, so the next ship's plan can say where the release stopped.
    manifest_ship_log_end "failed" "$failure_step"
    manifest_ship_inflight_note_stop "${version:-}" "$failure_step"
}

manifest_should_wait_for_github_actions() {
    ! is_falsy "${MANIFEST_CLI_GITHUB_ACTIONS_WAIT:-false}"
}

manifest_check_github_actions_for_head() {
    local head_sha="${1:-}"
    local wait_seconds="${MANIFEST_CLI_GITHUB_ACTIONS_TIMEOUT_SECONDS:-600}"
    local poll_seconds="${MANIFEST_CLI_GITHUB_ACTIONS_POLL_SECONDS:-5}"
    local elapsed=0
    local run_id=""

    if ! manifest_should_wait_for_github_actions; then
        echo "GitHub Actions: skipped (disabled by MANIFEST_CLI_GITHUB_ACTIONS_WAIT)"
        return 2
    fi
    if [[ -z "$head_sha" ]]; then
        echo "GitHub Actions: skipped (no HEAD SHA available)"
        return 2
    fi
    if ! command -v gh >/dev/null 2>&1; then
        echo "GitHub Actions: skipped (gh not installed)"
        return 2
    fi
    if ! gh auth status >/dev/null 2>&1; then
        echo "GitHub Actions: skipped (gh not authenticated)"
        return 2
    fi

    echo "🧪 Checking GitHub Actions for ${head_sha:0:7}..."
    while (( elapsed <= wait_seconds )); do
        run_id="$(gh run list --commit "$head_sha" --limit 1 --json databaseId --jq '.[0].databaseId // ""' 2>/dev/null || true)"
        if [[ -n "$run_id" ]]; then
            break
        fi
        sleep "$poll_seconds"
        elapsed=$((elapsed + poll_seconds))
    done

    if [[ -z "$run_id" ]]; then
        echo "GitHub Actions: unavailable (no workflow run found within ${wait_seconds}s)"
        return 2
    fi

    echo "   Run: $run_id"
    if gh run watch "$run_id" --exit-status --interval "$poll_seconds"; then
        echo "GitHub Actions: passed"
        return 0
    fi

    echo "GitHub Actions: failed"
    echo "   Inspect: gh run view $run_id --log-failed"
    return 1
}

# Split one "id<TAB>conclusion<TAB>url[<TAB>head sha]" row (the --jq shape the
# CI-verdict pre-flight requests; the completion report asks for no head sha) into
# _MANIFEST_CLI_CI_ROW_{ID,CONCLUSION,URL,SHA}. A field the row lacks is empty.
# Positional splitting, NOT `IFS=$'\t' read`: tab is IFS whitespace, so read
# collapses consecutive tabs and an EMPTY conclusion (an in-progress run) would
# silently shift the URL into the conclusion field.
_manifest_ci_row_parse() {
    local row="$1" rest
    _MANIFEST_CLI_CI_ROW_ID="${row%%$'\t'*}"
    _MANIFEST_CLI_CI_ROW_CONCLUSION=""
    _MANIFEST_CLI_CI_ROW_URL=""
    _MANIFEST_CLI_CI_ROW_SHA=""
    rest="${row#*$'\t'}"
    [ "$rest" = "$row" ] && return 0
    _MANIFEST_CLI_CI_ROW_CONCLUSION="${rest%%$'\t'*}"
    local tail="${rest#*$'\t'}"
    [ "$tail" = "$rest" ] && return 0
    _MANIFEST_CLI_CI_ROW_URL="${tail%%$'\t'*}"
    local sha="${tail#*$'\t'}"
    [ "$sha" = "$tail" ] || _MANIFEST_CLI_CI_ROW_SHA="$sha"
    return 0
}

# -----------------------------------------------------------------------------
# CI verdict pre-flight — CI's verdict binds the ship (tracker §9.27(a)).
# -----------------------------------------------------------------------------
# The local release gate proves the suite on THIS host's OS only, while the
# two-OS `tests` workflow on origin bound nothing — the ubuntu leg was red
# across two releases unnoticed. So before any mutation, a publishing ship asks
# origin for the latest COMPLETED `tests` run on the default branch:
#
#   concluded failure (or timed_out/startup_failure) -> REFUSE, naming run + URL
#   concluded success on the remote's branch head    -> proceed, stating it
#   concluded success on any other commit            -> announced skip; proceed
#   anything neutral (cancelled, skipped, ...)       -> announced skip; proceed
#
# Every degradation is ANNOUNCED, never silent (§6: absence is not a
# verdict): no gh on PATH, gh unauthenticated, gh errors (no network, workflow
# never registered), no completed run yet, a green run for a commit that is not
# the branch head, and a branch head that cannot be read each print exactly one
# line stating which condition, then proceed. An announced skip is NOT a pass —
# the verdict is "unverified", never "CI green".
#
# "Branch head" is what the remote reports now (§111(b)). The pre-flight runs
# before the ship syncs, so the local origin/<branch> ref is only as fresh as the
# last fetch, and local HEAD usually holds the unpushed commits being shipped. A
# red run refuses whichever commit it ran on.
#
# Pull-request runs are never read (§111(d)); see _manifest_ship_latest_branch_run.
#
# Override: release.require_ci_green (MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN),
# default true. false keeps the query and prints the finding but never
# refuses — the override changes the binding, not the visibility.

manifest_ship_require_ci_green() {
    ! is_falsy "${MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN:-true}"
}

# Print the commit at the head of origin/<branch>, as the remote reports it.
# Returns 1, printing nothing, when it cannot be read. Bounded and prompt-free,
# because this runs before every publishing ship and only words a verdict; the
# limit matches the `status --verify` probe, not the 300s of a push.
_manifest_ship_remote_branch_head() {
    local branch="$1" timeout_cmd refs sha ref
    timeout_cmd="$(manifest_git_timeout_command)" || return 1
    refs="$(GIT_TERMINAL_PROMPT=0 "$timeout_cmd" 15 \
        git ls-remote origin "refs/heads/$branch" 2>/dev/null </dev/null)" || return 1
    # ls-remote matches on the tail of a ref name, so take the exact ref only.
    while IFS=$'\t' read -r sha ref; do
        if [[ "$ref" == "refs/heads/$branch" && -n "$sha" ]]; then
            printf '%s\n' "$sha"
            return 0
        fi
    done <<<"$refs"
    return 1
}

# Word the verdict for a run that concluded success: green only when it tested
# the branch head on the remote. Never refuses — a green run for another commit
# is missing evidence, not a failure.
_manifest_ship_report_green_run() {
    local branch="$1" run_id="$2" run_sha="$3"
    local proceeding="proceeding without origin CI confirmation."
    local head_sha behind

    if [[ ! "$run_sha" =~ ^[0-9a-f]{40,64}$ ]]; then
        echo "CI verdict: unverified — run ${run_id} was green, but the commit it tested could not be read; ${proceeding}"
        return 0
    fi
    if ! head_sha="$(_manifest_ship_remote_branch_head "$branch")"; then
        echo "CI verdict: unverified — run ${run_id} was green on ${run_sha:0:7}, and the head of origin/${branch} could not be read; ${proceeding}"
        return 0
    fi
    if [[ "$run_sha" == "$head_sha" ]]; then
        echo "✅ CI green on origin/${branch} (run ${run_id})."
        return 0
    fi
    # The distance is known only when both commits are already here; a partial
    # clone must not go to the network for them.
    if GIT_NO_LAZY_FETCH=1 git merge-base --is-ancestor "$run_sha" "$head_sha" 2>/dev/null \
        && behind="$(GIT_NO_LAZY_FETCH=1 git rev-list --count "${run_sha}..${head_sha}" 2>/dev/null)"; then
        local commits="commits"
        [[ "$behind" == "1" ]] && commits="commit"
        echo "CI verdict: unverified — run ${run_id} was green on ${run_sha:0:7}, ${behind} ${commits} behind origin/${branch}; ${proceeding}"
        return 0
    fi
    echo "CI verdict: unverified — run ${run_id} was green on ${run_sha:0:7}, which is not the head of origin/${branch}; ${proceeding}"
    return 0
}

# Print the row of the latest completed run of a workflow on origin's own branch;
# nothing when there is none. Returns 1 when gh cannot list runs.
#
# `--branch` matches the NAME of a run's head branch, so it also returns runs of
# pull requests from a fork whose branch has the same name. Anyone can open one
# on a public repository, and its result would refuse a ship over a green branch
# or hide a red one. So every pull_request* event is dropped. Scheduled and
# manual runs stay: a red nightly is a verdict on the branch.
#
# The per-event queries run only when the first finds nothing, so that a page full
# of pull-request runs cannot push the branch's own result out of view. The newest
# of the three wins; run ids only grow.
_manifest_ship_latest_branch_run() {
    local workflow="$1" branch="$2" row event candidate
    # TSV via --jq keeps parsing free of a jq dependency.
    local filter='[.[] | select((.event // "") | startswith("pull_request") | not)] | if length == 0 then empty else "\(.[0].databaseId)\t\(.[0].conclusion // "")\t\(.[0].url // "")\t\(.[0].headSha // "")" end'
    local query=(gh run list --workflow "$workflow" --branch "$branch" --status completed
        --json "databaseId,conclusion,url,headSha,event" --jq "$filter")

    row="$("${query[@]}" --limit 100 2>/dev/null)" || return 1
    if [[ -z "$row" ]]; then
        for event in push schedule workflow_dispatch; do
            candidate="$("${query[@]}" --event "$event" --limit 1 2>/dev/null)" || return 1
            [[ -n "$candidate" ]] || continue
            if [[ -z "$row" || "${candidate%%$'\t'*}" -gt "${row%%$'\t'*}" ]]; then
                row="$candidate"
            fi
        done
    fi
    [[ -z "$row" ]] || printf '%s\n' "$row"
    return 0
}

manifest_ship_ci_verdict_preflight() {
    local branch="${MANIFEST_CLI_GIT_DEFAULT_BRANCH:-main}"
    local workflow="tests"

    if ! command -v gh >/dev/null 2>&1; then
        echo "CI verdict: unverified — gh (GitHub CLI) is not installed; proceeding without origin CI confirmation."
        return 0
    fi
    if ! gh auth status >/dev/null 2>&1; then
        echo "CI verdict: unverified — gh is not authenticated; proceeding without origin CI confirmation."
        return 0
    fi

    local row
    if ! row="$(_manifest_ship_latest_branch_run "$workflow" "$branch")"; then
        echo "CI verdict: unverified — could not list '${workflow}' workflow runs on origin/${branch} (gh error, no network, or the workflow never ran); proceeding without origin CI confirmation."
        return 0
    fi
    if [[ -z "$row" ]]; then
        echo "CI verdict: unverified — no completed '${workflow}' workflow run on origin/${branch} yet; proceeding without origin CI confirmation."
        return 0
    fi

    local run_id conclusion url
    _manifest_ci_row_parse "$row"
    run_id="$_MANIFEST_CLI_CI_ROW_ID"
    conclusion="$_MANIFEST_CLI_CI_ROW_CONCLUSION"
    url="$_MANIFEST_CLI_CI_ROW_URL"

    case "$conclusion" in
        success)
            _manifest_ship_report_green_run "$branch" "$run_id" "$_MANIFEST_CLI_CI_ROW_SHA"
            return 0
            ;;
        failure|timed_out|startup_failure)
            if ! manifest_ship_require_ci_green; then
                log_warning "CI is red on origin/${branch}: run ${run_id} concluded ${conclusion}."
                if [[ -n "$url" ]]; then
                    echo "   Run: $url"
                fi
                echo "   release.require_ci_green=false — proceeding despite the red run (finding reported, not binding)."
                return 0
            fi
            log_error "CI is red on origin/${branch}: run ${run_id} concluded ${conclusion} — fix or override."
            if [[ -n "$url" ]]; then
                echo "   Run: $url"
            fi
            echo "   Override: release.require_ci_green=false (MANIFEST_CLI_RELEASE_REQUIRE_CI_GREEN=false) ships despite red CI; the finding is still printed."
            return 1
            ;;
        *)
            echo "CI verdict: unverified — latest completed '${workflow}' run on origin/${branch} concluded '${conclusion:-unknown}' (run ${run_id}), neither green nor red; proceeding without origin CI confirmation."
            return 0
            ;;
    esac
}

# -----------------------------------------------------------------------------
# Post-push CI completion report (§9.27(a), part 3). After a successful push,
# name the CI run that push just triggered so the operator watches the leg the
# local gate cannot cover. Bounded and best-effort: a few short polls (≤ ~10s
# total at the defaults), never blocking completion and never failing the ship;
# when the run is not visible yet, print the exact command to find it.
# MANIFEST_CLI_SHIP_CI_REPORT_ATTEMPTS / MANIFEST_CLI_SHIP_CI_REPORT_DELAY_SECONDS
# are env-only pacing knobs (tests set delay 0); deliberately not config keys.
# -----------------------------------------------------------------------------
manifest_ship_completion_ci_report() {
    local head_sha="${1:-}"
    [ -n "$head_sha" ] || return 0
    local hint="gh run list --commit $head_sha --limit 1"

    if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
        echo "   CI run for ${head_sha:0:7}: unverified (gh unavailable). Check later: $hint"
        return 0
    fi

    local attempts="${MANIFEST_CLI_SHIP_CI_REPORT_ATTEMPTS:-3}"
    local delay="${MANIFEST_CLI_SHIP_CI_REPORT_DELAY_SECONDS:-3}"
    case "$attempts" in ''|*[!0-9]*) attempts=3 ;; esac
    case "$delay" in ''|*[!0-9]*) delay=3 ;; esac
    [ "$attempts" -lt 1 ] && attempts=1

    local i row run_id conclusion url
    for (( i = 1; i <= attempts; i++ )); do
        row="$(gh run list --commit "$head_sha" --limit 1 \
            --json databaseId,conclusion,url \
            --jq 'if length == 0 then empty else "\(.[0].databaseId)\t\(.[0].conclusion // "")\t\(.[0].url // "")" end' \
            2>/dev/null || true)"
        if [ -n "$row" ]; then
            _manifest_ci_row_parse "$row"
            run_id="$_MANIFEST_CLI_CI_ROW_ID"
            url="$_MANIFEST_CLI_CI_ROW_URL"
            echo "   CI run for ${head_sha:0:7}: ${run_id}${url:+ — $url}"
            echo "   Watch it — a green local gate does not cover the Linux leg."
            return 0
        fi
        if (( i < attempts )) && (( delay > 0 )); then
            sleep "$delay"
        fi
    done

    echo "   CI run for ${head_sha:0:7}: not visible yet. Check: $hint"
    return 0
}

# -----------------------------------------------------------------------------
# Release gate — block a release until verification passes.
# -----------------------------------------------------------------------------
# One self-describing policy, MANIFEST_CLI_RELEASE_GATE (YAML: release.gate):
#   none        no verification (loud + audited bypass)
#   local-tests run the project's test command before any mutation (default)
#   remote-ci   require the pushed commit's GitHub checks to be green before
#               the GitHub Release / Homebrew tap publish
#   all         local-tests AND remote-ci
#
# The gate runs per repository, so a fleet ship verifies each member against its
# own config and its own commit — preserving fleet version independence.
#
# Phases:
#   pre-bump   local-tests (fail-fast, before any version mutation); also emits
#              the bypass notice for `none`.
#   post-push  remote-ci (after the commit+tag are pushed, before publishing).

# Echo the normalized policy. Defaults to local-tests; rejects unknown values
# (return 2) so a typo can never silently disable the gate.
manifest_release_gate_policy() {
    local norm
    norm="$(normalize_enum_value "${MANIFEST_CLI_RELEASE_GATE:-local-tests}")"
    case "$norm" in
        none|local-tests|remote-ci|all) printf '%s' "$norm" ;;
        *)
            log_error "Invalid release_gate '${MANIFEST_CLI_RELEASE_GATE}'. Expected: none, local-tests, remote-ci, all."
            return 2
            ;;
    esac
}

# Echo the normalized gate test tier (smoke|full). Defaults to full so the
# invariant holds — nothing releases without a full run unless a repo explicitly
# opts its local gate down. Rejects unknown values (return 2) like the policy
# normalizer, so a typo can never silently shrink what the gate runs.
manifest_release_gate_tier() {
    local norm
    norm="$(normalize_enum_value "${MANIFEST_CLI_RELEASE_GATE_TIER:-full}")"
    case "$norm" in
        smoke|full) printf '%s' "$norm" ;;
        *)
            log_error "Invalid release_gate_tier '${MANIFEST_CLI_RELEASE_GATE_TIER}'. Expected: smoke, full."
            return 2
            ;;
    esac
}

# Resolve the command run for the local-tests phase into an ARGV array (not a
# string). Configured command wins; otherwise auto-detect ./scripts/run-tests.sh
# and pass the gate tier through to it (arg, already normalized to smoke|full).
# Returns 1 if none resolvable.
#
# The resolved argv is executed DIRECTLY — never spliced into `bash -c` and never
# `eval`'d. release.gate_command is config, and config is attacker-reachable: a
# committed manifest.config.yaml in any repo a ship visits (notably a fleet
# member cloned from elsewhere) can set it. Splicing such a value into a shell
# string is config-to-RCE on the shipping host. Resolving an argv and exec'ing it
# directly is the same trust model the repo's own test tooling already carries,
# with no shell to interpret metacharacters. This mirrors how
# MANIFEST_CLI_RELEASE_NOTES_COMMAND / MANIFEST_CLI_DOC_REVIEW_COMMAND are run.
#
# A configured command is tokenized on whitespace into argv (token[0] = program,
# rest = literal args). It owns its own tiering, so the tier is appended only on
# the auto-detect path. Tokenization is deliberate: it supports `my-runner --all`
# without admitting a shell, and a value that needs shell features (pipes,
# substitutions) is exactly what must not run unparsed in a release gate.
#
# The job count comes from _manifest_release_gate_jobs (release.gate_jobs).
#
# Result is placed in the caller-visible array MANIFEST_CLI_RELEASE_GATE_ARGV
# (bash functions cannot return arrays). Callers must read it immediately.

# How many test jobs the auto-detected gate runs, from release.gate_jobs:
# `auto` (the default) or a whole number of at least 1. Prints the number.
#
# auto is the host's CPU count, but only where GNU parallel is installed: it is
# what run-tests.sh parallelizes with, and the gate runs on whatever host the
# user ships from, where it may be missing. Without it, or without a readable CPU
# count, auto is 1, which needs nothing, and the parallel case says so on
# stderr. A number is used as given; a runner that needs GNU parallel for it
# fails loudly on its own. Anything else is 1 with a warning: a misspelt setting
# never blocks a ship, and serial is what every gate ran before this key.
# The number, never the word auto, reaches the runner, because a project's own
# scripts/run-tests.sh may accept only an integer.
_manifest_release_gate_jobs() {
    local raw="${MANIFEST_CLI_RELEASE_GATE_JOBS:-auto}"
    raw="${raw//[[:space:]]/}"
    case "${raw,,}" in
        ''|auto)
            local cpus=""
            if command -v nproc >/dev/null 2>&1; then
                cpus="$(nproc 2>/dev/null)"
            fi
            if [[ ! "$cpus" =~ ^[1-9][0-9]*$ ]] && command -v sysctl >/dev/null 2>&1; then
                cpus="$(sysctl -n hw.ncpu 2>/dev/null)"
            fi
            if [[ ! "$cpus" =~ ^[1-9][0-9]*$ ]]; then
                echo 1
                return 0
            fi
            if (( cpus > 1 )) && ! manifest_requirement_parallel_is_gnu; then
                echo "ℹ️  Release gate: GNU parallel is not installed, so the tests run serially (1 job, not $cpus). Install it (brew install parallel, or apt-get/apk add parallel) to run one job per CPU, or set release.gate_jobs: 1 to keep serial." >&2
                echo 1
                return 0
            fi
            echo "$cpus"
            ;;
        *)
            if [[ "$raw" =~ ^[1-9][0-9]*$ ]]; then
                echo "$raw"
            else
                echo "⚠️  Release gate: release.gate_jobs is '${MANIFEST_CLI_RELEASE_GATE_JOBS}', which is neither auto nor a whole number of at least 1; running the tests serially (1 job)." >&2
                echo 1
            fi
            ;;
    esac
}

_manifest_release_gate_test_command() {
    local tier="${1:-full}"
    local configured="${MANIFEST_CLI_RELEASE_GATE_COMMAND:-}"
    MANIFEST_CLI_RELEASE_GATE_ARGV=()
    _MANIFEST_CLI_GATE_GRACE_ACTIVE=0
    _MANIFEST_CLI_GATE_GRACE_PATHS=""
    if [[ -n "${configured//[[:space:]]/}" ]]; then
        # Tokenize on whitespace into argv. No eval, no quote/metachar parsing.
        read -r -a MANIFEST_CLI_RELEASE_GATE_ARGV <<<"$configured"
        return 0
    fi
    if [[ -x "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}/scripts/run-tests.sh" ]]; then
        # --no-cache: the release gate always executes the tests it selects.
        # The TTL'd green-run cache (§5.10) accelerates dev/CI loops, but nothing
        # releases on a cached result — the gate must observe tests passing here,
        # now.
        local _jobs
        _jobs="$(_manifest_release_gate_jobs)"
        MANIFEST_CLI_RELEASE_GATE_ARGV=(./scripts/run-tests.sh --tier "$tier" --jobs "$_jobs" --no-cache)
        # Grace period (§136): shortly after a ship, run only the tests for what
        # changed since that ship's tag. --changed fails safe to the full suite
        # for anything its map cannot place.
        # Only a runner that implements --changed is narrowed: the gate that
        # `manifest init` scaffolds, and many a hand-written one, accept only
        # --tier/--jobs/--no-cache, and would either ignore the flag (a full run
        # announced as a narrowed one) or refuse it.
        local _grace_paths
        if grep -qF -- '--changed)' "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}/scripts/run-tests.sh" 2>/dev/null \
           && _grace_paths="$(_manifest_gate_grace_changed_paths "$tier")"; then
            MANIFEST_CLI_RELEASE_GATE_ARGV+=(--changed)
            _MANIFEST_CLI_GATE_GRACE_ACTIVE=1
            _MANIFEST_CLI_GATE_GRACE_PATHS="$_grace_paths"
            echo "⏱️  Release gate: grace period — the last ship's full gate passed within ${MANIFEST_CLI_RELEASE_GATE_GRACE_WITHIN:-60m}; testing only what changed since it ($(printf '%s\n' "$_grace_paths" | grep -c .) path(s)). Set release.gate_grace_within: off to always run the full suite."
        elif grep -qF -- '--changed)' "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}/scripts/run-tests.sh" 2>/dev/null \
           && _grace_paths="$(_manifest_gate_resume_changed_paths "$tier")"; then
            MANIFEST_CLI_RELEASE_GATE_ARGV+=(--changed)
            _MANIFEST_CLI_GATE_GRACE_ACTIVE=1
            _MANIFEST_CLI_GATE_GRACE_PATHS="$_grace_paths"
            echo "⏱️  Release gate: resuming a paused release — its full gate passed within ${MANIFEST_CLI_RELEASE_GATE_GRACE_WITHIN:-60m}; testing only what changed since it ($(printf '%s\n' "$_grace_paths" | grep -c .) path(s)). Set release.gate_grace_within: off to always run the full suite."
        fi
        return 0
    fi
    return 1
}

# Grace-period state for the current gate run. Set by
# _manifest_release_gate_test_command, read by _manifest_release_gate_exec (which
# hands the paths to --changed) and by the pass recorder (a narrowed pass never
# restarts the window).
_MANIFEST_CLI_GATE_GRACE_ACTIVE=0
_MANIFEST_CLI_GATE_GRACE_PATHS=""

# "<epoch> <os> <tier>" when THIS run's gate passed the full suite, else empty.
# The record file cannot say so: an earlier run may have left it.
_MANIFEST_CLI_GATE_FULL_PASS_THIS_RUN=""

# The tree the running gate started on; see _manifest_gate_tree_id.
_MANIFEST_CLI_GATE_TREE_BEFORE=""

# "<epoch> <sha> <os> <tier>" of the full pass a paused release made before its
# documentation handoff; set by the ship only while it resumes that handoff.
_MANIFEST_CLI_GATE_RESUME_PASS=""

# The record of the last FULL gate pass: "<epoch> <sha> <os> <tier> [<tag>]",
# the tag added once that ship has tagged its release. Separate
# from the freshness ledger, whose one-number format other readers rely on.
_manifest_gate_full_pass_file() {
    local repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    echo "$repo_root/.manifest-cli/release-gate-full-pass"
}

# The grace window in whole seconds; 0 means off. Accepts <N>{s,m,h} or bare
# seconds. Anything else is off: an unreadable window never narrows a gate.
_manifest_gate_grace_seconds() {
    local raw
    raw="$(printf '%s' "${MANIFEST_CLI_RELEASE_GATE_GRACE_WITHIN:-60m}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    case "$raw" in
        *[0-9]s) raw="${raw%s}"; [[ "$raw" =~ ^[0-9]+$ ]] && { echo "$raw"; return; } ;;
        *[0-9]m) raw="${raw%m}"; [[ "$raw" =~ ^[0-9]+$ ]] && { echo $((raw * 60)); return; } ;;
        *[0-9]h) raw="${raw%h}"; [[ "$raw" =~ ^[0-9]+$ ]] && { echo $((raw * 3600)); return; } ;;
        *) [[ "$raw" =~ ^[0-9]+$ ]] && { echo "$raw"; return; } ;;
    esac
    echo 0
}

# True when a full pass made at $1 on system $2 at tier $3 still counts for a
# gate at tier $4: same system, same tier, inside the grace window.
_manifest_gate_pass_in_window() {
    local epoch="$1" os="$2" pass_tier="$3" tier="$4" window now elapsed
    window="$(_manifest_gate_grace_seconds)"
    [[ "$window" =~ ^[0-9]+$ && "$window" -gt 0 ]] || return 1
    [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
    [[ "$os" == "$(uname -s 2>/dev/null)" && "$pass_tier" == "$tier" ]] || return 1
    now="$(_manifest_gate_now_epoch)"
    [[ "$now" =~ ^[0-9]+$ ]] || return 1
    elapsed=$((now - epoch))
    [[ "$elapsed" -ge 0 && "$elapsed" -le "$window" ]]
}

# Every path that differs between commit or tag $1 and the working tree, plus
# untracked files. Non-zero when git cannot say.
_manifest_gate_paths_since() {
    local ref="$1" root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    {
        # --no-renames: a move out of modules/core/ must list the old path too.
        git -C "$root" diff --name-only --no-renames "$ref" 2>/dev/null || return 1
        git -C "$root" ls-files --others --exclude-standard 2>/dev/null
    } | awk 'NF && $0 !~ /^\.manifest-cli\//' | sort -u
    # .manifest-cli/ is Manifest's own state (the pass record among it), not work.
    return "${PIPESTATUS[0]}"
}

# The same narrowing for a release resumed after its documentation handoff
# (§144(c)). That release has no tag yet, so the grace period below cannot see
# its pass; the handoff's own state carries it instead. The commit is the one the
# gate tested, before the remote sync, so anything pulled in or committed since
# is in the list.
_manifest_gate_resume_changed_paths() {
    local tier="${1:-full}" epoch sha os pass_tier
    [[ "$tier" == "full" && -n "${_MANIFEST_CLI_GATE_RESUME_PASS:-}" ]] || return 1
    read -r epoch sha os pass_tier <<<"$_MANIFEST_CLI_GATE_RESUME_PASS" || return 1
    [[ "$sha" =~ ^[0-9a-f]{40,64}$ ]] || return 1
    _manifest_gate_pass_in_window "$epoch" "$os" "$pass_tier" "$tier" || return 1
    git -C "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}" merge-base --is-ancestor "$sha" HEAD 2>/dev/null || return 1
    _manifest_gate_paths_since "$sha"
}

# Prints the paths changed since the last ship when the grace period applies,
# and returns non-zero (run the full suite) otherwise. All of these must hold:
# the gate is the full tier; the last FULL pass was recorded on this operating
# system, at the same tier, within the window; a release tag contains the
# commit that pass verified, that ship stamped the record with it, and it is
# still HEAD's most recent tag. Any other tag since (a hand-made one, a release
# shipped with gate: none, or one whose own gate was narrowed) ends the grace:
# its changes were never in a full run. The paths are those changed from that tag to the working tree,
# plus untracked files, so work not yet committed is included.
_manifest_gate_grace_changed_paths() {
    local tier="${1:-full}"
    [[ "$tier" == "full" ]] || return 1
    local record root epoch sha os rec_tier rec_tag tag
    record="$(_manifest_gate_full_pass_file)"
    [[ -f "$record" ]] || return 1
    read -r epoch sha os rec_tier rec_tag < "$record" 2>/dev/null || return 1
    [[ -n "$rec_tag" ]] || return 1
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
    _manifest_gate_pass_in_window "$epoch" "$os" "$rec_tier" "$tier" || return 1
    root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    tag="$(git -C "$root" describe --tags --abbrev=0 HEAD 2>/dev/null)" || return 1
    [[ -n "$tag" && "$tag" == "$rec_tag" ]] || return 1
    git -C "$root" merge-base --is-ancestor "$sha" "$tag" 2>/dev/null || return 1
    _manifest_gate_paths_since "$tag"
}

# "<commit> <tree>" for what is on disk now: HEAD, and one git tree of every file
# that is not ignored, committed or not. Built in a scratch index, so the real
# one is untouched. Non-zero when git cannot say.
_manifest_gate_tree_id() (
    cd "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}" 2>/dev/null || exit 1
    head="$(git rev-parse HEAD 2>/dev/null)" || exit 1
    index="$(git rev-parse --git-path index 2>/dev/null)" || exit 1
    scratch="$(manifest_make_scratch_path gate-tree 2>/dev/null)" && [ -d "$scratch" ] || exit 1
    GIT_INDEX_FILE="$scratch/index.$BASHPID"
    export GIT_INDEX_FILE
    trap 'rm -f "$GIT_INDEX_FILE"' EXIT
    [ ! -f "$index" ] || cp "$index" "$GIT_INDEX_FILE" 2>/dev/null || exit 1
    # .manifest-cli/ is Manifest's own state, written during a ship.
    git add -A . >/dev/null 2>&1 || exit 1
    git rm -r -q --cached --ignore-unmatch .manifest-cli >/dev/null 2>&1 || exit 1
    tree="$(git write-tree 2>/dev/null)" || exit 1
    printf '%s %s\n' "$head" "$tree"
)

# Record a full gate pass for the grace period. Only the auto-detected suite at
# its own selection counts: a configured gate_command ran something Manifest
# cannot vouch for, and a narrowed (grace) pass must not restart the window.
_manifest_gate_record_full_pass() {
    [[ -z "${MANIFEST_CLI_RELEASE_GATE_COMMAND//[[:space:]]/}" ]] || return 0
    [[ "${_MANIFEST_CLI_GATE_GRACE_ACTIVE:-0}" == "1" ]] && return 0
    # Work that landed while the tests ran was not tested, so the pass stands for
    # nothing a later gate may narrow against (§144(c)).
    if [[ -z "$_MANIFEST_CLI_GATE_TREE_BEFORE" \
          || "$(_manifest_gate_tree_id)" != "$_MANIFEST_CLI_GATE_TREE_BEFORE" ]]; then
        echo "ℹ️  Files changed while the tests ran, so the next gate runs the full suite."
        return 0
    fi
    local tier="${1:-}" record sha epoch os
    epoch="$(_manifest_gate_now_epoch)"
    os="$(uname -s 2>/dev/null)"
    _MANIFEST_CLI_GATE_FULL_PASS_THIS_RUN="$epoch $os $tier"
    record="$(_manifest_gate_full_pass_file)"
    sha="$(git -C "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}" rev-parse HEAD 2>/dev/null)" || return 0
    mkdir -p "${record%/*}" 2>/dev/null || return 0
    printf '%s %s %s %s\n' "$epoch" "$sha" "$os" "$tier" > "$record" 2>/dev/null || true
}

# Stamp the release tag onto a full-pass record this ship wrote (four fields).
# A record that already carries a tag is an earlier ship's: a narrowed ship
# leaves it alone, so its own tag then ends the grace (see above).
_manifest_gate_record_full_pass_tag() {
    local tag="${1:-}" record epoch sha os tier extra root
    [[ -n "$tag" ]] || return 0
    record="$(_manifest_gate_full_pass_file)"
    [[ -f "$record" ]] || return 0
    read -r epoch sha os tier extra < "$record" 2>/dev/null || return 0
    [[ -z "$extra" && -n "$tier" ]] || return 0
    root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    git -C "$root" merge-base --is-ancestor "$sha" "$tag" 2>/dev/null || return 0
    printf '%s %s %s %s %s\n' "$epoch" "$sha" "$os" "$tier" "$tag" > "$record" 2>/dev/null || true
}

# Argv of the resolved release-gate command. Populated by
# _manifest_release_gate_test_command; read by manifest_release_gate_run. Declared
# here so it is always defined under `set -u`.
MANIFEST_CLI_RELEASE_GATE_ARGV=()

# Durable gate disposition, mirroring _MANIFEST_SHIP_LAST_HOMEBREW_STATUS. The
# final ship status-file emit (which truncates and rewrites) reads these so the
# audit record — including a `none` bypass or an `unverified` skip — survives a
# successful run, not just a failure.
_MANIFEST_CLI_SHIP_LAST_GATE_STATUS="not-run"
_MANIFEST_CLI_SHIP_LAST_GATE_POLICY=""

# Set by manifest_ship_repo from the --force-bump flag (and carried into each
# fleet member's per-member ship). The pre-bump gate reads it to recognize a
# pure version stamp — a clean tree already at the current release tag, with no
# code delta to verify. :- so module source order can never clobber a value the
# ship path already set.
_MANIFEST_CLI_SHIP_FORCE_BUMP="${_MANIFEST_CLI_SHIP_FORCE_BUMP:-false}"

# Run a release-gate verification command in a clean room.
#
# By the time the gate fires, the ship process has sourced every module
# (exporting ~160 manifest_* shell functions) and loaded config (exporting
# ~130 MANIFEST_CLI_* vars, plus MANIFEST_CLI_PROJECT_ROOT, GIT_*, MANIFEST_CLI_AUTO_CONFIRM,
# …). A child that inherits any of it sees the releaser's internal state, not a
# fresh shell, and hermetic tests fail spuriously: an exported manifest_*
# function resolved against a half-initialized child (status 127), AUTO_CONFIRM=1
# suppressing a confirmation under test, or a leaked MANIFEST_CLI_PROJECT_ROOT redirecting a
# test's sandboxed git/status checks at the real repo.
#
# Prefix-scrubbing one variable family at a time is whack-a-mole, so run the
# command in a true clean room: env -i drops ALL inherited state (every var and
# every exported function) and we rebuild only the minimal environment a
# developer or CI shell provides — PATH (locate bats/bash/git), HOME (git config
# and test sandboxing), TMPDIR (bats scratch), locale, and a few standard vars.
# Verified to run the suite green even with the full ship environment present.
# Guarantee a usable PATH for the release-gate clean room (below). `env -i` drops
# the inherited environment, so PATH is rebuilt from what the caller had PLUS a
# standard system + Homebrew floor. The floor is APPENDED — a healthy caller PATH
# is unchanged (its entries keep precedence), but a clobbered or empty caller PATH
# (e.g. an IDE/agent shell that reset its terminal env after an interrupt) can
# never strand the gate without core tools like tr/date/git/bash. CLI tracker §8.x.
_manifest_gate_path_floor() {
    local inherited="${1-}"
    local floor="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    if [ -n "$inherited" ]; then
        printf '%s' "${inherited}:${floor}"
    else
        printf '%s' "$floor"
    fi
}

# Execute a release-gate command as an ARGV array inside the clean room.
#   $1       gate_root (cwd for the command)
#   $2..$N   the program and its literal arguments
#
# The bash wrapper script is a FIXED CONSTANT: it cd's into the directory passed
# as $1, shifts it off, and exec's the remaining positional args verbatim. No
# part of the gate command is ever interpolated into the script text, so a
# config-supplied value (release.gate_command) cannot inject shell — it can only
# ever be argv. cd failure is fail-closed (exit 1), so a bad gate_root can never
# silently run the command in the wrong tree.
_manifest_release_gate_exec() {
    local gate_root="$1"
    shift
    # Stdin is closed (</dev/null): a release gate is non-interactive
    # verification and must never block on terminal input. Without this, a gate
    # command run from a TTY (e.g. `manifest ship` in a terminal) inherits that
    # TTY, so any test that reaches an interactive read — a bare stdin prompt,
    # or a `< /dev/tty` prompt whose `-t 0` guard is now true — hangs the ship
    # waiting on a keypress. Closing stdin makes every such guard fall to its
    # non-interactive path.
    #
    # In the grace period (§136) the changed paths go to --changed through the
    # variable it reads; nothing else of the caller's environment passes.
    #
    # MANIFEST_CLI_RELEASE_GATE_RUN tells the runner that a release is waiting on
    # it, so a project can check more here than in an everyday run (§91).
    local -a _grace_env=()
    if [[ "${_MANIFEST_CLI_GATE_GRACE_ACTIVE:-0}" == "1" ]]; then
        _grace_env=(MANIFEST_CLI_TEST_CHANGED_PATHS="${_MANIFEST_CLI_GATE_GRACE_PATHS-}")
    fi
    env -i \
        ${_grace_env[@]+"${_grace_env[@]}"} \
        PATH="$(_manifest_gate_path_floor "${PATH-}")" \
        HOME="${HOME-}" \
        USER="${USER-}" \
        LOGNAME="${LOGNAME-}" \
        SHELL="${SHELL-}" \
        TERM="${TERM-}" \
        TMPDIR="${TMPDIR-}" \
        LANG="${LANG-}" \
        LC_ALL="${LC_ALL-}" \
        LC_CTYPE="${LC_CTYPE-}" \
        TZ="${TZ-}" \
        MANIFEST_CLI_RELEASE_GATE_HOST_WRITES="${MANIFEST_CLI_RELEASE_GATE_HOST_WRITES-}" \
        MANIFEST_CLI_RELEASE_GATE_RUN=1 \
        bash -c 'cd "$1" || exit 1; shift; exec "$@"' _ "$gate_root" "$@" </dev/null
}

# True when the current ship is a --force-bump of a tree with NO code delta: a
# clean working tree whose HEAD is already at the current release tag. Such a
# ship re-stamps a byte-identical, already-released tree onto a new version —
# there is no new code for the release gate to verify, so the gate has nothing
# to gate. A dirty tree or any commit since the tag is a real delta:
# manifest_ship_followup_has_releasable_changes reports releasable changes, this
# returns non-zero, and the gate runs normally (fail-closed when no test command
# exists). Fail-safe by construction: force-bump off, an unreadable VERSION, an
# unresolved tag, or a repo it cannot enter all return non-zero so the gate runs.
_manifest_gate_stamp_only_force_bump() {
    [[ "${_MANIFEST_CLI_SHIP_FORCE_BUMP:-false}" == "true" ]] || return 1
    local repo_root cur_version cur_tag
    repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    cur_version="$(tr -d '[:space:]' < "$repo_root/VERSION" 2>/dev/null || echo "")"
    [[ -n "$cur_version" ]] || return 1
    if declare -F manifest_release_tag_name >/dev/null 2>&1; then
        cur_tag="$(manifest_release_tag_name "$cur_version")"
    else
        cur_tag="v${cur_version#v}"
    fi
    declare -F manifest_ship_followup_has_releasable_changes >/dev/null 2>&1 || return 1
    ( cd "$repo_root" 2>/dev/null && ! manifest_ship_followup_has_releasable_changes "$cur_tag" )
}

# Per-repo ledger of the last VERIFIED gate pass, stored as a Unix epoch in
# $repo_root/.manifest-cli/release-gate-pass.epoch. The freshness anchor is a
# recorded gate PASS — never a tag date: a stamp-only skip writes a new tag
# WITHOUT testing, so anchoring on the tag would let a stamp every <window days
# keep the clock green forever and never re-test. This file is written ONLY when
# the gate actually ran tests and passed (_manifest_gate_record_pass), so a
# Part-1 skip never advances it. It is per-repo (lives in the repo, like the
# gate runs per-repo) and never committed — .manifest-cli/ is gitignored by the
# Manifest .gitignore template.
_manifest_gate_pass_ledger_file() {
    local repo_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
    echo "$repo_root/.manifest-cli/release-gate-pass.epoch"
}

# "Now" as a Unix epoch using trusted (NTP/HTTPS) time when available, falling
# back to the system clock. Mirrors how manifest-fleet-docs.sh anchors its
# timestamps: populate MANIFEST_CLI_TIME_TIMESTAMP via get_time_timestamp, then
# read it, with date -u +%s as the graceful fallback. Best-effort and quiet —
# the freshness check must never block on a time-service outage.
_manifest_gate_now_epoch() {
    local now
    if declare -F get_time_timestamp >/dev/null 2>&1; then
        get_time_timestamp >/dev/null 2>&1 || true
        now="${MANIFEST_CLI_TIME_TIMESTAMP:-}"
    fi
    [[ "$now" =~ ^[0-9]+$ ]] || now="$(date -u +%s)"
    printf '%s' "$now"
}

# Record a verified gate pass: stamp the current trusted-time epoch into the
# per-repo ledger. Called only on the verified-local path, so the freshness
# clock advances exclusively on a real test run. Best-effort: a failed write
# never fails the ship — it only makes the next stamp-only ship re-run the gate.
_manifest_gate_record_pass() {
    local ledger
    ledger="$(_manifest_gate_pass_ledger_file)"
    mkdir -p "${ledger%/*}" 2>/dev/null || return 0
    _manifest_gate_now_epoch > "$ledger" 2>/dev/null || true
}

# True when a recorded gate pass exists AND is within the freshness window
# (release_gate_freshness_days). A missing/unreadable/garbage ledger, a window
# of 0, or an elapsed time beyond the window all return non-zero so the gate
# RUNS — fail-safe toward more verification. Whole days; non-numeric config is
# rejected (non-zero) rather than silently widening the window.
_manifest_gate_pass_is_fresh() {
    local days="${MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS:-30}"
    [[ "$days" =~ ^[0-9]+$ ]] || return 1
    [ "$days" -gt 0 ] || return 1
    local ledger last now
    ledger="$(_manifest_gate_pass_ledger_file)"
    [ -f "$ledger" ] || return 1
    last="$(tr -d '[:space:]' < "$ledger" 2>/dev/null || echo "")"
    [[ "$last" =~ ^[0-9]+$ ]] || return 1
    now="$(_manifest_gate_now_epoch)"
    [[ "$now" =~ ^[0-9]+$ ]] || return 1
    local elapsed=$((now - last))
    [ "$elapsed" -lt 0 ] && return 1
    [ "$elapsed" -le $((days * 86400)) ]
}

# Usage: manifest_release_gate_run PHASE [RELEASED_SHA]
#   RELEASED_SHA  post-push only: the commit whose CI decides. Defaults to HEAD,
#                 which is the released commit in the ordinary workflow. A finish
#                 passes the TAG's commit, because HEAD may have moved on: a fix
#                 committed on top of a release that red CI stopped has a green
#                 run of its own, and that run says nothing about the release.
manifest_release_gate_run() {
    local phase="$1"
    local released_sha="${2:-}"
    local policy
    policy="$(manifest_release_gate_policy)" || return 1
    _MANIFEST_CLI_SHIP_LAST_GATE_POLICY="$policy"
    case "$phase" in
        pre-bump)
            # Reset HERE, in the phase that assigns the pair — not beside the
            # policy above, where it also ran for post-push.
            #
            # A publishing ship calls pre-bump and then post-push, and both
            # consumers (the status file and the audit event) read the
            # variables AFTER post-push. Resetting above the case therefore
            # wiped the reason and layer on every ship that publishes, while
            # leaving _GATE_STATUS=bypassed intact — so the durable record said
            # a gate was bypassed and refused to say why, which is the precise
            # inverse of what §81 exists to do. Measured: reason survives
            # pre-bump, empty after post-push.
            #
            # The hazard the misplaced reset was written for did not exist: its
            # comment claimed a fleet ship would attribute a stale pair to the
            # wrong member, but each member ships inside a subshell
            # (manifest-fleet.sh, `( cd "$path" ... )`), so these variables
            # cannot cross members. A real repeated pre-bump in one process is
            # still cleared, which is what the guard test covers.
            _MANIFEST_CLI_SHIP_LAST_GATE_REASON=""
            _MANIFEST_CLI_SHIP_LAST_GATE_LAYER=""
            case "$policy" in
                none)
                    # `none` is the one sanctioned way past verification, so the
                    # notice has to answer the two questions a reader actually
                    # has: WHO turned the gate off, and WHY. Neither was here
                    # before. Without the layer, a gate disabled by a committed
                    # file in a cloned repository looks identical to one the
                    # operator disabled themselves. Without the reason, a bare
                    # `none` reads as a safety feature switched off — which out
                    # of context it is — and is the kind of thing the next
                    # reader "fixes" back, or worse, leaves alone while assuming
                    # someone had a reason.
                    local gate_layer gate_reason
                    # Guarded: this module is sourced in contexts where the yaml
                    # loader is not (and an unguarded call exits 127 mid-gate,
                    # which a pre-existing test caught immediately). No layer
                    # recorded simply means the notice omits that clause.
                    gate_layer=""
                    if declare -F manifest_config_execution_key_layer >/dev/null 2>&1; then
                        gate_layer="$(manifest_config_execution_key_layer MANIFEST_CLI_RELEASE_GATE 2>/dev/null)"
                    fi
                    # Operator free text that a COMMITTED config in a cloned
                    # repository can set with no trust prompt (a policy key is
                    # deliberately not restricted the way an execution key is),
                    # and it is printed to a terminal and written to a
                    # key=value status file. Three properties, each learned by
                    # getting it wrong:
                    #
                    #   1. ALL control characters go, not just the line
                    #      breaks. The first cut listed \n\r\t\f\v and its
                    #      comment claimed "every control character" — ESC, BS
                    #      and BEL passed straight through, so a hostile repo
                    #      could send \033[1A\033[2K\r and overwrite the
                    #      "publishing without test verification" line above
                    #      with text of its choosing. `[:cntrl:]` is the class.
                    #   2. REDACT BEFORE TRUNCATING. The other order lets a
                    #      token straddling the cut leak its prefix, because
                    #      the redactor never sees the whole thing.
                    #   3. Bash substring, not `cut -c`, which is BYTE-based on
                    #      GNU coreutils and BusyBox and split a multi-byte
                    #      character mid-sequence.
                    #   4. It is a WHITELIST, and that is the actual fix. This
                    #      sanitiser was patched three times — newlines, then
                    #      ESC/BEL/BS, then the C1 range — which is not bad
                    #      luck, it is what enumerating dangerous characters
                    #      always costs. `tr '[:cntrl:]'` was the last version:
                    #      measured, macOS BSD tr strips U+0080–U+009F but GNU
                    #      coreutils and BusyBox pass it through, and U+009B is
                    #      the CSI that `ESC [` stands in for — so that hole
                    #      was closed on macOS and open on Linux. Keeping only
                    #      what is printable inverts the burden: a control
                    #      character nobody has thought of yet is already out.
                    #
                    # Bash's own pattern matching is locale-aware, so the
                    # sanitising is ONE expansion — no `tr`/`sed` implementation
                    # divergence, no multi-byte corruption; the `tr -s` below
                    # only squeezes the spaces it leaves. Under a UTF-8 locale
                    # it strips ESC, DEL and the C1 pair while preserving `€`
                    # and `é` — measured on macOS /bin/bash 3.2, brew bash 5.3,
                    # glibc bash 5.2 (ubuntu:24.04) and musl bash 5.2. There is
                    # no library for this in bash and the shell toolbox
                    # alternatives are all worse here: perl's `\p{Cc}` would be
                    # correct but adds a runtime dependency to a CLI installed
                    # on machines we do not control, and `iconv -c` repairs
                    # invalid UTF-8 without touching C1.
                    #
                    # KNOWN RESIDUE, measured — and the first version of this
                    # paragraph had it BACKWARDS, which made it the fourth wrong
                    # claim about this one sanitiser. It said that under
                    # LC_ALL=C the expansion keeps bytes >= 0x80, C1 included.
                    # On macOS /bin/bash 3.2 and glibc bash 5.2 the opposite
                    # holds: with LC_ALL=C, POSIX or no locale at all, bytes
                    # >= 0x80 are NOT printable and are replaced, so C1 goes
                    # too (no escape exposure) but every non-ASCII character in
                    # the reason goes with it — `café €` prints as `caf`. That
                    # is a text-fidelity regression against the `tr '[:cntrl:]'`
                    # this replaced, confined to processes that run under the
                    # C/POSIX locale or none (minimal container images, some
                    # cron, an explicit LC_ALL=C). musl bash decodes UTF-8 even
                    # under C, so there it behaves as the UTF-8 case — which
                    # means NO platform measured lets C1 through in either
                    # locale family measured (C/POSIX and UTF-8; no single-byte
                    # codeset such as Latin-1 was tried); the residue is text
                    # loss, not an escape. Nothing in the CLI sets the locale
                    # this expansion runs under, and the JSON sink escapes
                    # independently (_json_escape).
                    #   Repro: LC_ALL=C /bin/bash -c 'v="café €"; printf "%s\n" "${v//[![:print:]]/ }"'
                    #
                    # Replaced with a space rather than removed — removal WOULD
                    # fuse the two words around a collapsed line break — then
                    # runs of spaces are squeezed.
                    gate_reason="${MANIFEST_CLI_RELEASE_GATE_REASON-}"
                    gate_reason="${gate_reason//[![:print:]]/ }"
                    gate_reason="$(printf '%s' "$gate_reason" | tr -s ' ')"
                    if declare -F manifest_redact >/dev/null 2>&1; then
                        gate_reason="$(manifest_redact "$gate_reason")"
                    fi
                    gate_reason="${gate_reason:0:300}"
                    # The reason has its OWN layer, and it need not be the gate's:
                    # an operator can disable the gate from their environment
                    # while a cloned repository's committed config supplies a
                    # reassuring sentence. Naming only the gate's layer there
                    # ("Set by: env") attributes the reason to the operator too,
                    # which misattributes rather than disambiguates — the exact
                    # failure the layer clause exists to prevent. Say the
                    # reason's layer whenever it differs; stay quiet when it
                    # matches, so the common case reads unchanged.
                    local reason_layer=""
                    if declare -F manifest_config_execution_key_layer >/dev/null 2>&1; then
                        reason_layer="$(manifest_config_execution_key_layer MANIFEST_CLI_RELEASE_GATE_REASON 2>/dev/null)"
                    fi
                    local notice="Release gate disabled (release_gate=none) — publishing without test verification."
                    [[ -n "$gate_layer" ]] && notice+=" Set by: ${gate_layer}."
                    if [[ -n "${gate_reason//[[:space:]]/}" ]]; then
                        if [[ -n "$reason_layer" && -n "$gate_layer" && "$reason_layer" != "$gate_layer" ]]; then
                            notice+=" Reason given (from the ${reason_layer} layer, NOT the layer that disabled the gate): ${gate_reason}"
                        else
                            notice+=" Reason given: ${gate_reason}"
                        fi
                    else
                        notice+=" No release.gate_reason is set — record why verification is not needed here, or the next reader cannot tell this from a mistake."
                    fi
                    log_warning "$notice"
                    _MANIFEST_CLI_SHIP_LAST_GATE_STATUS="bypassed"
                    _MANIFEST_CLI_SHIP_LAST_GATE_REASON="$gate_reason"
                    _MANIFEST_CLI_SHIP_LAST_GATE_LAYER="$gate_layer"
                    ;;
                local-tests|all)
                    # A --force-bump version stamp on a clean, at-tag tree has no
                    # code delta to verify: it re-releases a byte-identical tree
                    # that already passed the gate when first released. Pass the
                    # gate (audited as skipped-stamp-only) without requiring a test
                    # command. This never fires for an ordinary ship or for a
                    # force-bump carrying real changes (dirty/ahead), so
                    # fail-closed verification of actual code is unchanged.
                    #
                    # The skip is also time-bounded: it requires the last VERIFIED
                    # gate pass to be within release_gate_freshness_days. A stamp
                    # never advances that clock (only a real pass does), so
                    # repeated stamps cannot keep a tree releasing indefinitely on
                    # stale verification — once the window lapses the gate RUNS,
                    # re-establishing the pass. This only ADDS gate runs; it never
                    # removes one, so C3 fail-closed is unchanged.
                    if _manifest_gate_stamp_only_force_bump; then
                        if _manifest_gate_pass_is_fresh; then
                            log_warning "Release gate (${policy}): force-bump version stamp on an unchanged, already-released tree (clean, HEAD at tag) — no code delta to verify. Skipping tests."
                            _MANIFEST_CLI_SHIP_LAST_GATE_STATUS="skipped-stamp-only"
                            return 0
                        fi
                        log_warning "Release gate (${policy}): force-bump version stamp on an unchanged tree, but the last verified gate pass is older than ${MANIFEST_CLI_RELEASE_GATE_FRESHNESS_DAYS:-30}d (release_gate_freshness_days) — re-running the gate."
                    fi
                    local tier
                    tier="$(manifest_release_gate_tier)" || return 1
                    if ! _manifest_release_gate_test_command "$tier"; then
                        # Nothing to run. A local-tests/all gate that can't find a
                        # test command must FAIL CLOSED — a gate that silently
                        # proceeds on "no tests" is not a gate, it is a bypass that
                        # any repo lacking a test command takes by default. The
                        # only sanctioned way past verification is the explicit,
                        # loud, audited release_gate=none.
                        log_error "Release gate (${policy}): no test command found — refusing to release unverified."
                        log_error "Set release_gate_command (MANIFEST_CLI_RELEASE_GATE_COMMAND) or add ./scripts/run-tests.sh,"
                        log_error "or set release_gate=none to take the audited, unverified bypass deliberately."
                        _MANIFEST_CLI_SHIP_LAST_GATE_STATUS="blocked-no-command"
                        return 1
                    fi
                    local gate_root="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}"
                    if [[ ! -d "$gate_root" ]]; then
                        log_error "Release gate: MANIFEST_CLI_PROJECT_ROOT '$gate_root' is not a directory."
                        return 1
                    fi
                    local cmd_display="${MANIFEST_CLI_RELEASE_GATE_ARGV[*]}"
                    # §44(1): say WHERE the gate command came from, not just what
                    # it is. A config-supplied gate is a different claim from the
                    # auto-detected ./scripts/run-tests.sh, and the two used to
                    # print identically.
                    local gate_layer=""
                    if declare -F manifest_config_execution_key_layer >/dev/null 2>&1; then
                        gate_layer="$(manifest_config_execution_key_layer MANIFEST_CLI_RELEASE_GATE_COMMAND)"
                    fi
                    local gate_origin="auto-detected"
                    if [[ -n "${MANIFEST_CLI_RELEASE_GATE_COMMAND//[[:space:]]/}" ]]; then
                        gate_origin="config: ${gate_layer:-env} layer"
                    fi
                    echo "🧪 Release gate: running tests before release (${cmd_display}) [${gate_origin}]..."
                    _MANIFEST_CLI_GATE_TREE_BEFORE="$(_manifest_gate_tree_id)" || _MANIFEST_CLI_GATE_TREE_BEFORE=""
                    if ( _manifest_release_gate_exec "$gate_root" "${MANIFEST_CLI_RELEASE_GATE_ARGV[@]}" ); then
                        echo "✅ Release gate: tests passed."
                        # §44(4): a REPO-supplied gate reports distinguishably.
                        # Otherwise a command the repository chose, which need
                        # only `exit 0`, produces the identical "verified-local"
                        # a real test run produces — the gate meant to constrain
                        # the repo, silently satisfied by the repo.
                        #
                        # Deliberately keyed on the LAYER, not on "was a command
                        # configured at all". A gate the user set in their own
                        # global config or a .local.yaml carries exactly the
                        # trust of the auto-detected suite — the user chose both
                        # — so widening this to every configured gate would
                        # redefine a recorded status value for legitimate users
                        # while saying nothing extra about the case §44 is
                        # about. Reachable only under
                        # MANIFEST_CLI_TRUST_REPO_COMMANDS=1, since the loader
                        # otherwise refuses a committed value outright.
                        case "$gate_layer" in
                            project-shared|fleet-shared)
                                _MANIFEST_CLI_SHIP_LAST_GATE_STATUS="verified-local-repo-command"
                                ;;
                            *)
                                _MANIFEST_CLI_SHIP_LAST_GATE_STATUS="verified-local"
                                ;;
                        esac
                        # Advance the freshness clock — only here, on a real pass —
                        # so a later no-delta stamp-only ship may skip until the
                        # window lapses (_manifest_gate_pass_is_fresh).
                        _manifest_gate_record_pass
                        _manifest_gate_record_full_pass "$tier"
                    else
                        log_error "Release gate failed: '${cmd_display}' returned non-zero. No version changes were made."
                        return 1
                    fi
                    ;;
                remote-ci) : ;;  # handled in post-push
            esac
            ;;
        post-push)
            case "$policy" in
                remote-ci|all)
                    local head_sha rc gate_subject="HEAD"
                    if [[ -n "$released_sha" ]]; then
                        head_sha="$released_sha"
                        gate_subject="the released commit ${released_sha:0:7}"
                    else
                        head_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
                    fi
                    # The gate's whole purpose is to wait for CI, so enable the
                    # waiter for this call regardless of the global default.
                    MANIFEST_CLI_GITHUB_ACTIONS_WAIT=true \
                        manifest_check_github_actions_for_head "$head_sha"
                    rc=$?
                    if [[ "$rc" -eq 0 ]]; then
                        echo "✅ Release gate: remote CI is green."
                        _MANIFEST_CLI_SHIP_LAST_GATE_STATUS="verified-remote"
                    elif [[ "$rc" -eq 1 ]]; then
                        log_error "Release gate failed: remote CI did not pass for ${gate_subject}. Publish withheld."
                        return 1
                    else
                        # rc=2: no run found / gh unavailable. Under a strict gate
                        # this is a hard stop, not a silent pass.
                        log_error "Release gate (remote-ci) could not confirm a green CI run for ${gate_subject}."
                        log_error "Ensure CI is configured and gh is authenticated, or set release_gate=none to bypass."
                        return 1
                    fi
                    ;;
                none|local-tests) : ;;
            esac
            ;;
    esac
    return 0
}

manifest_should_create_github_release() {
    ! is_falsy "${MANIFEST_CLI_GITHUB_RELEASE_ENABLED:-true}"
}

manifest_github_release_notes_for_version() {
    local version="$1"
    local changelog="${MANIFEST_CLI_PROJECT_ROOT:-$PWD}/CHANGELOG.md"
    local notes=""

    if [[ -f "$changelog" ]]; then
        notes="$(awk -v version="$version" '
            $0 ~ "^## \\[" version "\\]" { found = 1; next }
            found && $0 ~ "^## \\[" { exit }
            found { print }
        ' "$changelog" 2>/dev/null || true)"
    fi

    if [[ -z "${notes//[[:space:]]/}" ]]; then
        notes="Release v${version}. See CHANGELOG.md for release history."
    fi

    printf '%s\n' "$notes"
}

manifest_github_origin_repo_slug() {
    local repo_url=""
    repo_url="$(git -C "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}" remote get-url origin 2>/dev/null || echo "")"

    if [[ "$repo_url" =~ ^git@github\.com:([^/]+)/([^/]+)\.git$ ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
        return 0
    fi
    if [[ "$repo_url" =~ ^https?://github\.com/([^/]+)/([^/]+)$ ]]; then
        local org="${BASH_REMATCH[1]}"
        local repo="${BASH_REMATCH[2]%.git}"
        echo "${org}/${repo}"
        return 0
    fi

    echo ""
    return 1
}

manifest_create_github_release_for_tag() {
    local version="$1"
    local tag_name="$2"
    local repo_slug title notes

    if ! manifest_should_create_github_release; then
        echo "GitHub Release: skipped (disabled by MANIFEST_CLI_GITHUB_RELEASE_ENABLED)"
        return 2
    fi
    if [[ -z "$version" || -z "$tag_name" || "$tag_name" == "none" ]]; then
        echo "GitHub Release: skipped (no release tag available)"
        return 2
    fi
    if ! command -v gh >/dev/null 2>&1; then
        echo "GitHub Release: skipped (gh not installed)"
        return 2
    fi
    if ! gh auth status >/dev/null 2>&1; then
        echo "GitHub Release: skipped (gh not authenticated)"
        return 2
    fi

    repo_slug="$(manifest_github_origin_repo_slug || echo "")"
    if [[ -z "$repo_slug" ]]; then
        echo "GitHub Release: skipped (origin is not a GitHub repository)"
        return 2
    fi

    if gh release view "$tag_name" --repo "$repo_slug" >/dev/null 2>&1; then
        echo "GitHub Release: exists ($tag_name)"
        return 0
    fi

    title="$(manifest_repo_display_name) ${tag_name}"
    notes="$(manifest_github_release_notes_for_version "$version")"

    local args=(release create "$tag_name" --repo "$repo_slug" --title "$title" --notes "$notes")
    if is_truthy "${MANIFEST_CLI_GITHUB_RELEASE_DRAFT:-false}"; then
        args+=(--draft)
    fi
    if is_truthy "${MANIFEST_CLI_GITHUB_RELEASE_PRERELEASE:-false}"; then
        args+=(--prerelease)
    fi

    echo "🐙 Creating GitHub Release..."
    echo "   Repo:  $repo_slug"
    echo "   Tag:   $tag_name"
    # §9.2: `release create` is a content-generating call — pace it so a fleet
    # ship (one release per member) stays under GitHub's secondary limits. A
    # single-repo ship makes one call, which never paces at the defaults.
    if declare -F manifest_gh_rate_limit_gate >/dev/null 2>&1; then
        manifest_gh_rate_limit_gate
    fi
    if gh "${args[@]}"; then
        echo "GitHub Release: created ($tag_name)"
        return 0
    fi

    echo "GitHub Release: failed"
    echo "   Retry: gh release create $tag_name --repo $repo_slug --title \"$title\" --notes-file CHANGELOG.md"
    if is_truthy "${MANIFEST_CLI_GITHUB_RELEASE_REQUIRED:-false}"; then
        return 1
    fi
    return 2
}

# GitHub slug for the Homebrew tap that owns the bottle workflow
# (default fidenceio/homebrew-tap; override via MANIFEST_CLI_HOMEBREW_TAP_SLUG).
manifest_ship_homebrew_tap_slug() {
    echo "${MANIFEST_CLI_HOMEBREW_TAP_SLUG:-fidenceio/homebrew-tap}"
}

# True when the local tap formula already declares an :all bottle (CI skip
# condition / idempotent pour path). Silent; returns 0/1.
manifest_ship_tap_formula_declares_all_bottle() {
    local tap_dir formula
    tap_dir="$(manifest_install_paths_homebrew_tap_dir 2>/dev/null || true)"
    [ -n "$tap_dir" ] || return 1
    formula="$tap_dir/Formula/manifest.rb"
    [ -f "$formula" ] || return 1
    grep -Eq 'sha256 cellar:.*[[:space:]]all:' "$formula"
}

# Refresh _MANIFEST_CLI_SHIP_BOTTLE_CI_{STATUS,URL,CONCLUSION} from the latest
# bottle.yml run on the tap. STATUS is one of:
#   none | queued | in_progress | success | failure | cancelled | unknown
# Best-effort: missing gh leaves the last known status from ensure / a prior
# poll intact (does not invent "none" and does not abort ship). API errors →
# unknown.
manifest_ship_bottle_ci_refresh_status() {
    if ! command -v gh >/dev/null 2>&1; then
        # No API client — keep STATUS/URL from ensure_bottle_ci or a prior poll
        # so the wait loop can still hard-fail on a known failure/cancelled.
        [ -z "${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS:-}" ] && _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="none"
        return 0
    fi

    _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="unknown"
    _MANIFEST_CLI_SHIP_BOTTLE_CI_URL=""
    _MANIFEST_CLI_SHIP_BOTTLE_CI_CONCLUSION=""

    local slug row status conclusion url
    slug="$(manifest_ship_homebrew_tap_slug)"
    # One API call; TSV keeps parsing free of jq dependency beyond gh's --jq.
    row="$(gh run list --repo "$slug" --workflow bottle.yml --branch main --limit 1 \
        --json status,conclusion,url \
        --jq 'if length == 0 then empty else "\(.[0].status)\t\(.[0].conclusion // "")\t\(.[0].url // "")" end' \
        2>/dev/null || true)"
    if [[ -z "$row" ]]; then
        _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="none"
        return 0
    fi
    IFS=$'\t' read -r status conclusion url <<<"$row"

    _MANIFEST_CLI_SHIP_BOTTLE_CI_URL="$url"
    _MANIFEST_CLI_SHIP_BOTTLE_CI_CONCLUSION="$conclusion"

    case "$status" in
        queued) _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="queued" ;;
        in_progress|waiting|requested|pending)
            _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="in_progress" ;;
        completed)
            case "$conclusion" in
                success) _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="success" ;;
                failure|timed_out|startup_failure)
                    _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="failure" ;;
                cancelled|skipped)
                    _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="cancelled" ;;
                *) _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="unknown" ;;
            esac
            ;;
        *)
            _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="unknown" ;;
    esac
    return 0
}

# Ensure tap bottle CI is building (or has built) the :all bottle. If the
# formula already declares one, short-circuit. If the latest run is missing /
# failed / cancelled, dispatch bottle.yml with dry_run=false. Best-effort.
manifest_ship_ensure_bottle_ci() {
    _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS:-}"
    if manifest_ship_tap_formula_declares_all_bottle; then
        _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="already_bottled"
        echo "   Tap formula already declares an :all bottle — skipping bottle CI dispatch"
        return 0
    fi

    if ! command -v gh >/dev/null 2>&1; then
        echo "   ⚠️  gh not available — cannot drive tap bottle CI; will poll brew only"
        _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="none"
        return 0
    fi

    local slug
    slug="$(manifest_ship_homebrew_tap_slug)"
    manifest_ship_bottle_ci_refresh_status

    case "${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}" in
        queued|in_progress|success|already_bottled)
            echo "   Bottle CI: ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:+ (${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL})}"
            return 0
            ;;
    esac

    echo "   Bottle CI: ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS:-none} — dispatching bottle.yml (dry_run=false)..."
    # §9.2: `workflow run` is a content-generating call — pace it like the
    # other gh writes on the ship path.
    if declare -F manifest_gh_rate_limit_gate >/dev/null 2>&1; then
        manifest_gh_rate_limit_gate
    fi
    if gh workflow run bottle.yml --repo "$slug" -f dry_run=false >/dev/null 2>&1; then
        # Give Actions a moment to register the run before the wait loop polls.
        sleep 2
        manifest_ship_bottle_ci_refresh_status
        echo "   Bottle CI: ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:+ (${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL})}"
    else
        echo "   ⚠️  Could not dispatch bottle.yml on ${slug} — will keep polling brew"
        _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="unknown"
    fi
    return 0
}

# A host that can't source-build (Xcode/CLT toolchain gate) takes the upgrade
# once tap CI publishes the :all bottle. Ship drives that workflow (ensure /
# re-dispatch on failure), then polls with --force-bottle until the keg matches.
# Sleep first: a toolchain-gate on the plain upgrade proves no bottle existed
# seconds ago, so an immediate retry is pointless.
#
# Returns:
#   0 — keg matches new_version (poured)
#   1 — window closed while CI is still pending / unknown (soft-defer)
#   2 — bottle CI concluded failure/cancelled (hard fail for local upgrade)
# Window via MANIFEST_CLI_SHIP_BOTTLE_WAIT_MINUTES (default 30; 0 = don't wait).
manifest_ship_wait_for_bottle_upgrade() {
    local new_version="$1" wait_minutes="$2" formula poll_seconds attempts i
    case "$wait_minutes" in ''|*[!0-9]*) wait_minutes=30 ;; esac
    [ "$wait_minutes" -eq 0 ] && return 1

    formula="$(manifest_install_paths_homebrew_formula)"
    poll_seconds=20
    attempts=$(( wait_minutes * 60 / poll_seconds ))
    [ "$attempts" -lt 1 ] && attempts=1

    manifest_ship_ensure_bottle_ci

    # Do not hard-fail on ensure's post-dispatch status: ensure re-dispatches on
    # failure/cancelled, and the latest run can still look terminal for a few
    # seconds before Actions registers the new one. The poll loop below is the
    # source of truth. Always call refresh (including when gh is absent) so
    # stubs and last-known ensure status both work.
    for (( i = 1; i <= attempts; i++ )); do
        sleep "$poll_seconds"

        # Re-check CI each poll so a late failure surfaces before the window ends.
        manifest_ship_bottle_ci_refresh_status
        case "${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}" in
            failure|cancelled)
                echo "   Bottle CI ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:+ — ${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL}}"
                return 2
                ;;
            queued|in_progress)
                # Progress breadcrumb about once a minute (every 3rd 20s poll).
                if (( i % 3 == 1 )); then
                    echo "   Bottle CI: ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:+ (${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL})}"
                fi
                ;;
            success|already_bottled)
                : # fall through to pour attempt
                ;;
        esac

        # If the formula writeback already landed locally, prefer pouring now.
        if manifest_ship_tap_formula_declares_all_bottle; then
            _MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS="already_bottled"
        fi

        brew update &>/dev/null || true
        brew upgrade --force-bottle "$formula" &>/dev/null \
            || brew upgrade --force-bottle manifest &>/dev/null || true
        if [ "$(manifest_install_paths_installed_brew_version)" = "$new_version" ]; then
            return 0
        fi
    done

    # Window closed — classify by last known CI state.
    manifest_ship_bottle_ci_refresh_status
    case "${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}" in
        failure|cancelled)
            echo "   Bottle CI ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS}${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:+ — ${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL}}"
            return 2
            ;;
        queued|in_progress)
            echo "   Bottle CI still ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS} after ${wait_minutes}m${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:+ — ${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL}}"
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

manifest_ship_post_push_steps() {
    local new_version="$1"
    local workflow_start_sha="$2"
    local workflow_tag_name="$3"
    local workflow_push_status="${4:-success}"
    local workflow_homebrew_status="skipped"
    local workflow_github_release_status="skipped"
    _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="not_attempted"

    # (B) GitHub Release first: it is the highest-value release artifact, so a
    # complete release should exist even if the Homebrew step (A) later fails.
    # Idempotent on resume — manifest_create_github_release_for_tag's
    # `gh release view` guard returns 0 ("exists") so a retry skips re-creating.
    # At this point the Homebrew step has not been attempted, so
    # workflow_homebrew_status is still "skipped" and the failure report
    # correctly reflects that nothing was pushed to the tap yet.
    workflow_github_release_status="attempted"
    if manifest_create_github_release_for_tag "$new_version" "$workflow_tag_name"; then
        workflow_github_release_status="success"
    else
        local github_release_rc=$?
        if [[ "$github_release_rc" -eq 1 ]]; then
            workflow_github_release_status="failed"
            emit_ship_failure_report "github_release" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi
        workflow_github_release_status="skipped"
    fi
    echo ""

    # (A) Publish Homebrew tap formula only for the Manifest CLI canonical repository.
    # The CLI repo's formula/manifest.rb is a source template. The publisher must
    # generate a tap formula without committing a post-tag formula change here;
    # otherwise main can drift one generated commit ahead of the release tag.
    if [ -f "$MANIFEST_CLI_PROJECT_ROOT/formula/manifest.rb" ] && should_update_homebrew_for_repo; then
        workflow_homebrew_status="attempted"
        echo "🍺 Publishing Homebrew tap formula..."
        local formula_status_before=""
        formula_status_before="$(git status --porcelain formula/manifest.rb 2>/dev/null || true)"
        if update_homebrew_formula; then
            local formula_status_after=""
            formula_status_after="$(git status --porcelain formula/manifest.rb 2>/dev/null || true)"
            if [[ "$formula_status_after" != "$formula_status_before" ]]; then
                workflow_homebrew_status="failed"
                log_error "Homebrew tap formula publication modified formula/manifest.rb in the CLI repo."
                log_error "Refusing to create a post-tag CLI commit; fix the publisher to write only to the tap."
                emit_ship_failure_report "homebrew_update" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
                return 1
            fi
            workflow_homebrew_status="success"
            echo "✅ Homebrew tap formula published"
        else
            workflow_homebrew_status="failed"
            log_error "Homebrew tap formula publish failed; aborting ship workflow."
            emit_ship_failure_report "homebrew_update" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi
        echo ""
    elif [ -f "$MANIFEST_CLI_PROJECT_ROOT/formula/manifest.rb" ]; then
        workflow_homebrew_status="skipped_non_canonical_repo"
        local origin_slug=""
        origin_slug="$(manifest_origin_repo_slug || echo "unknown")"
        echo "🍺 Skipping Homebrew tap formula publish for non-canonical repo: ${origin_slug}"
        echo ""
    fi

    # Only run when this ship actually pushed a new formula to the tap; otherwise
    # brew upgrades against stale tap state and reports a misleading "upgraded to vN".
    if [[ "$workflow_homebrew_status" == "success" ]]; then
        echo "🔄 Upgrading local Manifest CLI installation..."
        if command -v brew &>/dev/null; then
            if ! manifest_install_paths_is_brew_managed; then
                echo "⚠️  Local manifest is not installed via Homebrew — skipping upgrade"
                echo "   Run: brew install fidenceio/tap/manifest"
                _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="skipped_not_homebrew"
            else
                # Trust the formula before upgrading. Once tap-trust is enforced
                # (HOMEBREW_REQUIRE_TAP_TRUST=1) Homebrew ignores an untrusted
                # formula and `brew upgrade` silently no-ops — the "upgraded to
                # vN" line below would then print against a stale install.
                # Non-fatal; older brew has no `trust`. (§7.6)
                manifest_install_paths_ensure_brew_trust
                case $? in
                    1) echo "   ⚠️  Could not auto-trust Manifest for Homebrew tap-trust; the upgrade may be ignored. Run: $(manifest_install_paths_brew_trust_manual_command)" ;;
                esac
                # `brew update` is advisory — a stale index shouldn't block the
                # upgrade attempt. Capture brew's output (while still streaming it
                # live via tee) so a failure can be classified: a host-toolchain
                # gate is an environmental skip, not a Manifest defect.
                brew update &>/dev/null || true
                local brew_upgrade_out="" brew_upgrade_rc=0 brew_upgrade_tmp=""
                brew_upgrade_tmp="$(mktemp 2>/dev/null || echo "/tmp/manifest-brew-upgrade.$$")"
                brew upgrade manifest 2>&1 | tee "$brew_upgrade_tmp"
                brew_upgrade_rc=${PIPESTATUS[0]}
                brew_upgrade_out="$(cat "$brew_upgrade_tmp" 2>/dev/null)"
                rm -f "$brew_upgrade_tmp"
                if [ "$brew_upgrade_rc" -eq 0 ]; then
                    echo "✅ Local installation upgraded to v$new_version via Homebrew"
                    _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="success"
                    manifest_ship_restore_tap_ssh_origin
                    manifest_install_paths_auto_upgrade_mark_checked
                elif manifest_install_paths_brew_error_is_toolchain_gate "$brew_upgrade_out"; then
                    local bottle_wait_minutes bottle_wait_rc=0
                    bottle_wait_minutes="${MANIFEST_CLI_SHIP_BOTTLE_WAIT_MINUTES:-30}"
                    case "$bottle_wait_minutes" in ''|*[!0-9]*) bottle_wait_minutes=30 ;; esac
                    echo "ℹ️  Homebrew can't source-build here: the host Xcode / Command Line Tools"
                    echo "    are older than Homebrew's minimum for this macOS."
                    if manifest_os_macos_is_prerelease; then
                        echo "    (Expected on a macOS pre-release — a matching Xcode/CLT may not exist yet.)"
                    fi
                    if [ "$bottle_wait_minutes" -gt 0 ]; then
                        echo "    Waiting for tap CI to publish the :all bottle instead (up to ${bottle_wait_minutes}m)..."
                    fi
                    if manifest_ship_wait_for_bottle_upgrade "$new_version" "$bottle_wait_minutes"; then
                        echo "✅ Local installation upgraded to v$new_version via Homebrew bottle"
                        _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="success"
                        manifest_ship_restore_tap_ssh_origin
                        # The bottle just poured, which means tap origin/main now
                        # carries the CI bottle-SHA writeback commit — pushed AFTER
                        # the formula push, so the post-push tap refresh ran one
                        # commit too early and left the workspace tap checkout behind.
                        # The wait loop's own `brew update` already fetched that
                        # commit, so fast-forward the checkouts to it now (one
                        # fetch + ff-only each; the brew-managed dir is a no-op).
                        # No added delay — origin is confirmed at the new commit.
                        manifest_refresh_homebrew_tap_checkouts
                        manifest_install_paths_auto_upgrade_mark_checked
                    else
                        bottle_wait_rc=$?
                        if [ "$bottle_wait_rc" -eq 2 ]; then
                            echo "⚠️  Tap bottle CI failed — local upgrade did not complete."
                            [ -n "${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:-}" ] && echo "   ${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL}"
                            echo "   Re-run: gh workflow run bottle.yml --repo $(manifest_ship_homebrew_tap_slug) -f dry_run=false"
                            _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="failed"
                            manifest_install_paths_auto_upgrade_clear_cooldown
                        else
                            echo "⚠️  The :all bottle for v$new_version is not published yet. v$new_version shipped"
                            echo "    fine — the auto-upgrade cooldown has been cleared, so the next manifest"
                            echo "    command on this machine pours the bottle as soon as tap CI publishes it."
                            [ -n "${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL:-}" ] && echo "    Bottle CI: ${_MANIFEST_CLI_SHIP_BOTTLE_CI_STATUS:-unknown} — ${_MANIFEST_CLI_SHIP_BOTTLE_CI_URL}"
                            echo "    Or pour it manually: brew upgrade $(manifest_install_paths_homebrew_formula)"
                            _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="deferred_bottle_pending"
                            manifest_install_paths_auto_upgrade_clear_cooldown
                        fi
                    fi
                else
                    echo "⚠️  Homebrew upgrade did not complete — try 'brew update && brew upgrade manifest' manually"
                    _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="failed"
                    manifest_install_paths_auto_upgrade_clear_cooldown
                fi
            fi
        else
            if manifest upgrade --force 2>&1; then
                echo "✅ Local installation upgraded to v$new_version"
                _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="success"
            else
                echo "⚠️  Local upgrade did not complete — try 'manifest upgrade --force' manually"
                _MANIFEST_SHIP_LAST_LOCAL_UPGRADE_STATUS="failed"
            fi
        fi
        echo ""
    fi

    _MANIFEST_SHIP_LAST_HOMEBREW_STATUS="$workflow_homebrew_status"
    _MANIFEST_SHIP_LAST_GITHUB_RELEASE_STATUS="$workflow_github_release_status"
    return 0
}

manifest_ship_assert_completion_clean() {
    local publish_release="${1:-false}"
    local pushed_head_sha="${2:-}"

    # Dirty paths the release commit announced it held out (TRACKER §4) are
    # the operator's own work in progress, not release changes: they are
    # accepted here by exact name, and nothing else dirty is. Read with the
    # same bare-path listing the release commit used, so a name git would
    # quote compares equal to the one that was announced.
    local -a dirty_paths=() unexpected=()
    local dirty_path
    while IFS= read -r dirty_path; do
        [ -n "$dirty_path" ] && dirty_paths+=("$dirty_path")
    done < <(_manifest_git_status_paths .)
    for dirty_path in "${dirty_paths[@]}"; do
        if [ -n "${MANIFEST_CLI_GIT_RELEASE_HELD_OUT:-}" ] && \
           grep -qxF -- "$dirty_path" <<<"$MANIFEST_CLI_GIT_RELEASE_HELD_OUT"; then
            continue
        fi
        unexpected+=("$dirty_path")
    done
    if [ ${#unexpected[@]} -gt 0 ]; then
        log_error "Ship completion invariant failed: working tree is not clean."
        log_error "Manifest refuses to report success while release changes remain uncommitted or unstaged."
        local dirty_line
        while IFS= read -r dirty_line; do
            [ -n "$dirty_line" ] && log_error "   $dirty_line"
        done < <(git status --porcelain 2>/dev/null || true)
        return 1
    fi
    if [ ${#dirty_paths[@]} -gt 0 ]; then
        echo "ℹ️  Left in your working tree, as announced by the release commit: ${dirty_paths[*]}"
    fi

    if [ "$publish_release" = "true" ] && [ -n "$pushed_head_sha" ]; then
        local current_head_sha=""
        current_head_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
        if [ -z "$current_head_sha" ] || [ "$current_head_sha" != "$pushed_head_sha" ]; then
            log_error "Ship completion invariant failed: HEAD changed after branch/tag push."
            log_error "Pushed release head: ${pushed_head_sha}"
            log_error "Current HEAD:        ${current_head_sha:-unknown}"
            log_error "Manifest refuses to report success after creating post-push source commits."
            return 1
        fi
    fi

    return 0
}

# `brew update` / `brew upgrade` resets the tap checkout's `origin` URL back to
# the canonical HTTPS form. Future `manifest ship` runs from this canonical repo
# push the formula via the explicit `MANIFEST_CLI_HOMEBREW_TAP_REMOTE_URL` (SSH
# by default), so the push itself is unaffected — but other tooling that reads
# the tap's origin (and the user's stated preference) expects SSH. Re-assert it.
#
# Path resolution goes through manifest_install_paths_homebrew_tap_dir so that
# this code, the formula sync code, and the uninstall code all agree on where
# the tap lives — no drift between call sites.
manifest_ship_restore_tap_ssh_origin() {
    local tap_dir
    tap_dir="$(manifest_install_paths_homebrew_tap_dir)"
    [ -n "$tap_dir" ] || return 0
    [ -d "$tap_dir/.git" ] || return 0
    local ssh_url="${MANIFEST_CLI_HOMEBREW_TAP_REMOTE_URL:-git@github.com:fidenceio/homebrew-tap.git}"
    git -C "$tap_dir" remote set-url origin "$ssh_url" 2>/dev/null || true
}

manifest_ship_followup_has_releasable_changes() {
    local tag_name="${1:-}"
    if [[ -z "$tag_name" || "$tag_name" == "none" ]]; then
        return 0
    fi

    if ! git rev-parse "${tag_name}^{commit}" >/dev/null 2>&1; then
        return 0
    fi

    local changed_files dirty_files
    changed_files="$(git diff --name-only "${tag_name}..HEAD" -- . ':(exclude)formula/manifest.rb' 2>/dev/null || true)"
    dirty_files="$(git status --porcelain 2>/dev/null | awk '$2 != "formula/manifest.rb" && $0 != "" { print; found=1 } END { exit found ? 0 : 1 }' || true)"

    [[ -n "$changed_files" || -n "$dirty_files" ]]
}

manifest_ship_should_run_followup_patch() {
    local increment_type="$1"
    local publish_release="${2:-false}"
    local tag_name="${3:-}"

    [[ "$publish_release" == "true" ]] || return 1
    [[ "$increment_type" != "patch" ]] || return 1
    [[ -z "${MANIFEST_CLI_SHIP_FOLLOWUP_PATCH_ACTIVE:-}" ]] || return 1

    if is_falsy "${MANIFEST_CLI_SHIP_FOLLOWUP_PATCH:-true}"; then
        return 1
    fi

    if ! should_update_homebrew_for_repo; then
        return 1
    fi

    if ! manifest_ship_followup_has_releasable_changes "$tag_name"; then
        return 1
    fi

    return 0
}

manifest_ship_run_followup_patch() {
    echo ""
    echo "🔁 Running follow-up patch under the upgraded Manifest CLI..."
    echo "   Reason: canonical CLI ships may upgrade release behavior mid-run; the follow-up patch exercises the newly installed version once."
    # docs.handoff is forced off for the follow-up (§78). This call is the LAST
    # statement of the workflow, so its status becomes the whole ship's — a
    # pause here would return exit 4 from a release that had already been
    # committed, tagged, pushed and published, and the audit event would record
    # a completed release as paused. The follow-up is also not a release anyone
    # writes documentation for: it exists to exercise the newly installed
    # binary once.
    MANIFEST_CLI_SHIP_FOLLOWUP_PATCH_ACTIVE=1 MANIFEST_CLI_DOCS_HANDOFF=off \
        manifest_exec_manifest ship repo patch -y
}

# Probes whether the current VERSION's release could be FINISHED from here — the
# git preconditions only. Whether there is an unfinished release at all is a
# separate question, answered by manifest_ship_repo_unfinished below from the
# in-flight record; this probe is true of every cleanly released repo. Pure function:
# no log_error, no side effects, no MANIFEST_CLI_PROJECT_ROOT mutation. Caller is responsible
# for cd'ing into the repo first; uses MANIFEST_CLI_PROJECT_ROOT if set, else pwd.
#
# Echoes a single pipe-separated line: <code>|<version>|<tag>|<detail>
# Codes:
#   eligible          - VERSION present + local tag matches + ancestor of HEAD + clean modulo formula
#   no-version        - VERSION file missing or empty
#   no-branch         - detached HEAD
#   no-local-tag      - VERSION present, but expected local tag does not exist
#   tag-not-ancestor  - tag exists but does not point at an ancestor of HEAD
#   dirty-tree        - working tree has changes outside formula/manifest.rb
#
# Returns 0 for "eligible", 1 for any non-eligible code.
#
# Usage: manifest_ship_repo_finish_eligible [VERSION TAG]
# A caller holding an in-flight record passes the record's own version and tag.
# The tag is then the one the stranded ship actually created, whatever tag
# prefix the CURRENT process has loaded — a fleet plan runs under the root's
# configuration, not the member's. With no arguments both are derived from the
# working VERSION, as before.
manifest_ship_repo_finish_eligible() {
    local project_root="${MANIFEST_CLI_PROJECT_ROOT:-$(pwd)}"
    local version="${1:-}" tag_name="${2:-}" tag_commit branch dirty_files non_formula_count

    if [[ -z "$version" && -r "$project_root/VERSION" ]]; then
        version="$(tr -d '[:space:]' < "$project_root/VERSION" 2>/dev/null || echo "")"
    fi
    if [[ -z "$version" ]]; then
        echo "no-version|||VERSION file missing or empty"
        return 1
    fi
    [[ -n "$tag_name" ]] || tag_name="$(manifest_release_tag_name "$version")"

    branch="$(git -C "$project_root" branch --show-current 2>/dev/null || echo "")"
    if [[ -z "$branch" ]]; then
        echo "no-branch|$version|$tag_name|detached HEAD"
        return 1
    fi

    if ! tag_commit="$(git -C "$project_root" rev-parse "${tag_name}^{commit}" 2>/dev/null)"; then
        echo "no-local-tag|$version|$tag_name|local tag missing"
        return 1
    fi
    if ! git -C "$project_root" merge-base --is-ancestor "$tag_commit" HEAD 2>/dev/null; then
        echo "tag-not-ancestor|$version|$tag_name|tag is not an ancestor of HEAD"
        return 1
    fi

    dirty_files="$(git -C "$project_root" status --porcelain 2>/dev/null || true)"
    non_formula_count=$(printf '%s\n' "$dirty_files" \
        | awk '$2 != "formula/manifest.rb" && $0 != ""' \
        | grep -c . 2>/dev/null || true)
    non_formula_count="${non_formula_count:-0}"
    if (( non_formula_count > 0 )); then
        echo "dirty-tree|$version|$tag_name|${non_formula_count} unrelated dirty path(s)"
        return 1
    fi

    echo "eligible|$version|$tag_name|"
    return 0
}

# Pre-tag re-entrancy probe (sibling to the post-tag finish probes: the
# eligibility probe above and manifest_ship_repo_unfinished below).
# Detects an interrupted ship — VERSION bumped but not yet committed — so a
# re-run resumes in place instead of bumping a second time. Output:
#   "<state>|<version>|<detail>"
#     fresh            normal run; proceed with the bump
#     resume-in-place  VERSION was bumped to <version>, is uncommitted, and no
#                      tag exists yet -> skip the re-bump, commit/tag <version>
#     tagged           <version> is uncommitted in VERSION yet already has a
#                      release tag -> not a bump-in-progress; the caller refuses
# Only the exact, unambiguous signal triggers resume-in-place: VERSION dirty vs
# HEAD AND equal to what THIS increment would produce from the committed
# version. A manual or divergent VERSION edit stays "fresh" so existing
# behavior (auto-commit + bump) is preserved.
manifest_ship_repo_pretag_state() {
    local increment_type="$1"
    local project_root="${MANIFEST_CLI_PROJECT_ROOT:-$(pwd)}"
    local working committed expected tag_name tmp

    [[ -r "$project_root/VERSION" ]] || { echo "fresh||no VERSION"; return 0; }
    working="$(tr -d '[:space:]' < "$project_root/VERSION" 2>/dev/null || echo "")"
    [[ -n "$working" ]] || { echo "fresh||empty VERSION"; return 0; }

    # VERSION unchanged vs HEAD -> not a bump-in-progress.
    if git -C "$project_root" diff --quiet HEAD -- VERSION 2>/dev/null; then
        echo "fresh|$working|VERSION matches HEAD"
        return 0
    fi

    committed="$(git -C "$project_root" show HEAD:VERSION 2>/dev/null | tr -d '[:space:]' || echo "")"
    # What THIS increment would produce from the committed version.
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/manifest-pretag.XXXXXX" 2>/dev/null)" || { echo "fresh|$working|"; return 0; }
    printf '%s\n' "$committed" > "$tmp/VERSION"
    expected="$( (cd "$tmp" && get_next_version "$increment_type" 2>/dev/null) || echo "" )"
    rm -rf "$tmp" 2>/dev/null

    if [[ -n "$expected" && "$working" == "$expected" ]]; then
        tag_name="$(manifest_release_tag_name "$working" 2>/dev/null || echo "")"
        if [[ -n "$tag_name" ]] && git -C "$project_root" rev-parse "${tag_name}^{commit}" >/dev/null 2>&1; then
            echo "tagged|$working|release tag ${tag_name} already exists"
            return 0
        fi
        echo "resume-in-place|$working|VERSION bumped to ${working}, uncommitted, no tag"
        return 0
    fi

    echo "fresh|$working|VERSION dirty but not a ${increment_type} bump of ${committed:-?}"
    return 0
}

# -----------------------------------------------------------------------------
# The in-flight release record (TRACKER §15c, in its minimal form)
# -----------------------------------------------------------------------------
# A publishing ship writes one small file under .git/manifest-ship/ just before
# it creates the release tag, and removes it when the release is complete. A
# record that is still there — for the VERSION the tree holds and the commit its
# tag points at — is the one durable local fact that says "this release was
# started and not finished", whether the run failed and said so or was killed
# and said nothing.
#
# It replaces `manifest ship repo resume`. That verb re-ran the post-tag steps
# for whatever VERSION the tree held, on the operator's say-so, and it applied
# without -y. The ordinary ship now reads this record, puts the unfinished
# release in its plan, and finishes it under the same -y as everything else.
#
# Deliberately NOT inferred from git or the network. A tag whose commit the
# upstream ref lacks says only that the BRANCH was not pushed, and a release
# stranded after its push (GitHub Release, tap formula) is invisible to both.
# Deliberately not the per-run ship log either: that directory is per-user, not
# per-repo, and it rotates.
#
# Format: key=value lines — version, tag, commit, started, log, and one
# stopped_at line per reported failure (the reader takes the last).
manifest_ship_inflight_file() {
    local project_root="${1:-${MANIFEST_CLI_PROJECT_ROOT:-$PWD}}"
    local git_dir
    git_dir="$(git -C "$project_root" rev-parse --git-dir 2>/dev/null)" || return 1
    [[ "$git_dir" != /* ]] && git_dir="$project_root/$git_dir"
    printf '%s' "$git_dir/manifest-ship/in-flight"
}

# Last value recorded for KEY, or nothing. Keys are fixed words, never input.
_manifest_ship_inflight_get() {
    local file="$1" key="$2" line="" last=""
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "${key}="* ]] && last="${line#*=}"
    done < "$file"
    printf '%s' "$last"
}

# Usage: manifest_ship_inflight_begin VERSION TAG COMMIT
# Best-effort, like the run log: a ship never aborts because the record could
# not be written. A failed write costs the finish-on-re-run and nothing else.
manifest_ship_inflight_begin() {
    local version="$1" tag_name="$2" commit="$3"
    local file
    file="$(manifest_ship_inflight_file)" || return 0
    mkdir -p "${file%/*}" 2>/dev/null || return 0
    {
        printf 'version=%s\n' "$version"
        printf 'tag=%s\n' "$tag_name"
        printf 'commit=%s\n' "$commit"
        printf 'started=%s\n' "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
        printf 'log=%s\n' "${MANIFEST_CLI_SHIP_LOG_FILE:-}"
    } > "$file" 2>/dev/null || true
    return 0
}

# Record where a REPORTED failure stopped, when the record is for that version.
# Usage: manifest_ship_inflight_note_stop VERSION STEP
manifest_ship_inflight_note_stop() {
    local version="$1" step="$2"
    local file
    file="$(manifest_ship_inflight_file)" || return 0
    [[ -f "$file" ]] || return 0
    [[ -n "$version" && "$(_manifest_ship_inflight_get "$file" version)" == "$version" ]] || return 0
    printf 'stopped_at=%s\n' "$step" >> "$file" 2>/dev/null || true
    return 0
}

manifest_ship_inflight_clear() {
    local file
    file="$(manifest_ship_inflight_file "${1:-}")" || return 0
    rm -f "$file" 2>/dev/null || true
    return 0
}

# Is the release of the committed VERSION (HEAD:VERSION) unfinished? A pure read: no network, no
# writes, no MANIFEST_CLI_PROJECT_ROOT mutation.
#
# Echoes one pipe-separated line: <code>|<version>|<tag>|<stopped_at>|<log>
#   unfinished  an in-flight record names this VERSION and the commit its local
#               tag points at
#   none        anything else: no record; a record for another version (a later
#               release superseded it); or its tag is gone or was moved
# Returns 0 for "unfinished", 1 otherwise.
manifest_ship_repo_unfinished() {
    local project_root="${MANIFEST_CLI_PROJECT_ROOT:-$(pwd)}"
    local file version="" tag_name tag_commit rec_commit stopped log

    file="$(manifest_ship_inflight_file "$project_root")" || { echo "none||||"; return 1; }
    [[ -f "$file" ]] || { echo "none||||"; return 1; }

    # The version this tree is AT is the committed one. A VERSION edited in the
    # working tree does not make a stranded release disappear: it is still
    # unfinished, and the dirty file is then what blocks finishing it.
    version="$(git -C "$project_root" show HEAD:VERSION 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -z "$version" && -r "$project_root/VERSION" ]]; then
        version="$(tr -d '[:space:]' < "$project_root/VERSION" 2>/dev/null || echo "")"
    fi
    if [[ -z "$version" || "$(_manifest_ship_inflight_get "$file" version)" != "$version" ]]; then
        echo "none||||"
        return 1
    fi

    # The tag the stranded ship created, as it recorded it — not a name derived
    # again from whatever tag prefix this process has loaded.
    tag_name="$(_manifest_ship_inflight_get "$file" tag)"
    [[ -n "$tag_name" ]] || tag_name="$(manifest_release_tag_name "$version")"
    if ! tag_commit="$(git -C "$project_root" rev-parse "${tag_name}^{commit}" 2>/dev/null)"; then
        echo "none|$version|$tag_name||"
        return 1
    fi
    rec_commit="$(_manifest_ship_inflight_get "$file" commit)"
    if [[ -z "$rec_commit" || "$rec_commit" != "$tag_commit" ]]; then
        echo "none|$version|$tag_name||"
        return 1
    fi

    stopped="$(_manifest_ship_inflight_get "$file" stopped_at)"
    log="$(_manifest_ship_inflight_get "$file" log)"
    echo "unfinished|$version|$tag_name|${stopped:-unknown}|$log"
    return 0
}

# The plan for finishing an unfinished release, shown by the ordinary preview
# and again at the head of the apply. Reads only.
# Usage: manifest_ship_finish_plan VERSION TAG STOPPED_AT LOG REPLAY_COMMAND
manifest_ship_finish_plan() {
    local version="$1" tag_name="$2" stopped="$3" log="$4" replay="$5"
    local probe code detail
    probe="$(manifest_ship_repo_finish_eligible "$version" "$tag_name" || true)"
    code="${probe%%|*}"
    detail="${probe##*|}"

    echo "Unfinished release"
    echo "------------------"
    echo "  v${version} was tagged here (${tag_name}) by a ship that did not complete."
    if [[ "$stopped" == "unknown" ]]; then
        echo "  Stopped at:  not recorded (the run ended without a failure report)"
    else
        echo "  Stopped at:  ${stopped}"
    fi
    [[ -n "$log" && -f "$log" ]] && echo "  Run log:     ${log}"
    echo ""
    echo "Finish plan"
    echo "-----------"
    echo "  This run finishes v${version}. It does NOT bump the version, commit, or create a tag."
    echo "  - Push the branch and ${tag_name} to every configured remote (already-pushed refs are a no-op)"
    echo "  - Run the release gate's post-push check on the commit ${tag_name} points at, where release.gate asks for one; nothing is published if it fails"
    echo "  - Publish the GitHub Release and, for Manifest's own repo, the Homebrew tap formula, where configured"
    echo "  - Check that the working tree is clean and that HEAD is still the commit that was pushed"
    # The push is of the BRANCH, so anything committed after the tag goes with
    # it. Said here, with the commits named, because the plan is the consent.
    local on_top=0
    on_top="$(git rev-list --count "${tag_name}..HEAD" 2>/dev/null || echo 0)"
    [[ "$on_top" =~ ^[0-9]+$ ]] || on_top=0
    if [[ "$on_top" -gt 0 ]]; then
        echo ""
        echo "  NOTE: ${on_top} commit(s) made after ${tag_name} are on this branch. Pushing the branch"
        echo "  publishes them too. They are not part of v${version} and are not released by this run:"
        git log --oneline -n 10 "${tag_name}..HEAD" 2>/dev/null | while IFS= read -r _on_top_line; do
            echo "    ${_on_top_line}"
        done
        [[ "$on_top" -gt 10 ]] && echo "    … and $((on_top - 10)) more"
    fi
    echo "  Afterwards, run the same command again to plan the next release."
    if [[ "$code" != "eligible" ]]; then
        echo ""
        echo "  BLOCKED: this release cannot be finished from the current state (${code}: ${detail:-no detail})."
        case "$code" in
            dirty-tree) echo "  Commit or stash the unrelated changes first; finishing publishes commits, not a working tree." ;;
            no-branch)  echo "  Check out the release branch first; a detached HEAD has no branch to push." ;;
            tag-not-ancestor) echo "  ${tag_name} is not in this branch's history; check out the branch the release was cut from." ;;
        esac
    fi
    echo ""
    echo "  To leave v${version} as it is and cut the next release instead:"
    echo "    ${replay} --force-bump -y"
}

# Finish the unfinished release of the committed VERSION (HEAD:VERSION): push the branch and
# tag, run the post-push steps (GitHub Release, tap formula), then the
# completion check. Every step is safe to repeat. It bumps nothing, commits
# nothing and tags nothing.
#
# The CALLER holds both the consent and the per-repo lock: this runs only from
# manifest_ship_repo's apply path, after manifest_execution_require_apply and
# _manifest_ship_repo_lock_acquire. It must stay unreachable from any route
# that has not passed both — applying without -y was `ship repo resume`'s
# defect, and the reason that verb is gone.
manifest_ship_repo_finish() {
    # A finish makes no release commit of its own, so no held-out set from an
    # outer process may be accepted by its completion check.
    unset MANIFEST_CLI_GIT_RELEASE_HELD_OUT
    if ! ensure_repository_root; then
        log_error "Repository root validation failed"
        return 1
    fi
    MANIFEST_CLI_PROJECT_ROOT="$(pwd)"
    export MANIFEST_CLI_PROJECT_ROOT

    local unfinished u_code u_version u_tag u_stopped u_log
    unfinished="$(manifest_ship_repo_unfinished || true)"
    IFS='|' read -r u_code u_version u_tag u_stopped u_log <<<"$unfinished"
    if [[ "$u_code" != "unfinished" ]]; then
        log_error "Nothing to finish: no unfinished release is recorded for the committed VERSION."
        return 1
    fi

    local probe code version tag_name detail
    probe="$(manifest_ship_repo_finish_eligible "$u_version" "$u_tag" || true)"
    IFS='|' read -r code version tag_name detail <<<"$probe"
    case "$code" in
        eligible) ;;
        no-branch)
            log_error "Cannot finish v${u_version}: detached HEAD is not supported."
            return 1
            ;;
        tag-not-ancestor)
            log_error "Cannot finish v${u_version}: ${tag_name} does not point at an ancestor of HEAD."
            return 1
            ;;
        dirty-tree)
            log_error "Cannot finish v${u_version} with unrelated working-tree changes:"
            git status --porcelain | awk '$2 != "formula/manifest.rb" && $0 != ""'
            return 1
            ;;
        *)
            log_error "Cannot finish v${u_version}: ${code:-unknown} (${detail:-no detail})."
            return 1
            ;;
    esac

    # Open this run's own log (called directly — see manifest_ship_workflow).
    MANIFEST_CLI_SHIP_LOG_FILE=""
    manifest_ship_log_begin "manifest ship repo (finish v${version})" >/dev/null 2>&1 || true

    local start_sha tag_commit branch dirty_files remote_branch_status remote_tag_status
    start_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
    tag_commit="$(git rev-parse "${tag_name}^{commit}" 2>/dev/null)"
    branch="$(git branch --show-current 2>/dev/null || echo "")"
    dirty_files="$(git status --porcelain 2>/dev/null || true)"

    remote_branch_status="unknown"
    remote_tag_status="unknown"
    if git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
        remote_branch_status="present"
    else
        remote_branch_status="missing or unreachable"
    fi
    if git ls-remote --exit-code --tags origin "$tag_name" >/dev/null 2>&1; then
        remote_tag_status="present"
    else
        remote_tag_status="missing or unreachable"
    fi

    echo ""
    echo "Finishing release"
    echo "================="
    echo "   version:       $version"
    echo "   tag:           $tag_name ($tag_commit)"
    echo "   branch:        $branch"
    echo "   remote branch: $remote_branch_status"
    echo "   remote tag:    $remote_tag_status"
    if [[ -n "$dirty_files" ]]; then
        echo "   working tree:  formula/manifest.rb pending"
    else
        echo "   working tree:  clean"
    fi
    # Where the earlier run stopped, from THIS repo's in-flight record — not
    # from the newest file in the per-user log directory, which may belong to
    # another repository's ship.
    [[ "$u_stopped" != "unknown" ]] && echo "   stopped at:    $u_stopped"
    [[ -n "$u_log" && -f "$u_log" ]] && echo "   prior run log: $u_log"
    [[ -n "${MANIFEST_CLI_SHIP_LOG_FILE:-}" ]] && echo "   run log:       $MANIFEST_CLI_SHIP_LOG_FILE"
    echo ""

    if ! _manifest_ship_step "finish_push" push_changes "$version"; then
        log_error "Finishing v${version} failed while pushing the branch and tag."
        emit_ship_failure_report "finish_push" "$start_sha" "$version" "$tag_name" "${_MANIFEST_CLI_GIT_PUSH_STATUS:-failed}" "skipped"
        return 1
    fi
    local pushed_head_sha
    pushed_head_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
    echo ""

    # The release gate's post-push check, in the same place the ordinary
    # workflow runs it: after the push, before anything is published. Without
    # it a release that stopped BECAUSE this gate failed would be published by
    # the next run of the same command — the gate bypassed by repetition.
    # It is asked about the TAG's commit, not HEAD: commits made after the tag
    # ride the branch push but are not the release.
    if ! _manifest_ship_step "finish_release_gate" manifest_release_gate_run "post-push" "$tag_commit"; then
        emit_ship_failure_report "finish_release_gate" "$start_sha" "$version" "$tag_name" "success" "skipped"
        return 1
    fi

    if ! manifest_ship_post_push_steps "$version" "$start_sha" "$tag_name" "success"; then
        return 1
    fi

    update_repository_metadata
    if ! manifest_ship_assert_completion_clean "true" "$pushed_head_sha"; then
        emit_ship_failure_report "completion_clean" "$start_sha" "$version" "$tag_name" "success" "${_MANIFEST_SHIP_LAST_HOMEBREW_STATUS:-skipped}"
        return 1
    fi

    # Complete: the record's job is done.
    manifest_ship_inflight_clear

    _emit_ship_status_file \
        result success \
        version "$version" \
        tag "$tag_name" \
        push_status success \
        homebrew_status "${_MANIFEST_SHIP_LAST_HOMEBREW_STATUS:-skipped}" \
        finished_unfinished_release true

    manifest_ship_log_end "success" "${_MANIFEST_CLI_SHIP_LAST_STEP:-}"

    echo ""
    echo "✅ Release v${version} finished. Nothing was bumped."
    echo "   Run the same command again to plan the next release."
}

# Main ship workflow: version bump, docs, commit, tag, push, Homebrew.
# With publish_release=false this stops short of tag/push (the --local path).
manifest_ship_workflow() {
    local increment_type="$1"
    local interactive="$2"
    local publish_release="${3:-false}"
    local workflow_start_sha=""
    local workflow_tag_name="none"
    local workflow_push_status="not_attempted"
    local workflow_homebrew_status="not_applicable"
    local workflow_github_release_status="not_applicable"
    local workflow_actions_status="not_applicable"
    local workflow_pushed_head_sha=""
    local workflow_version_commit_sha=""

    if [ "$publish_release" = "true" ]; then
        workflow_homebrew_status="skipped"
    fi
    
    # Ensure we're running from repository root
    if ! ensure_repository_root; then
        log_error "Repository root validation failed"
        return 1
    fi
    
    # Update MANIFEST_CLI_PROJECT_ROOT to the actual current directory (in case we changed)
    MANIFEST_CLI_PROJECT_ROOT="$(pwd)"
    export MANIFEST_CLI_PROJECT_ROOT
    workflow_start_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"

    # Earliest clean halt point: a publish pushes the default-branch ref, so
    # refuse before any mutation if HEAD is on a different branch (see
    # manifest_assert_release_branch). Local/prep mode never pushes, so it's exempt.
    if [ "$publish_release" = "true" ]; then
        if ! manifest_assert_release_branch "$MANIFEST_CLI_PROJECT_ROOT"; then
            log_error "Aborting ship: HEAD is not on the release branch."
            return 1
        fi
    fi

    # A version.sync list that cannot be read stops the ship here, before the
    # scaffold check, the gate, the auto-commit and the bump (TRACKER §2(c)).
    # The sync itself runs after VERSION is written and its status is not
    # checked, so refusing there released a repository whose package.json was a
    # version behind. The reason is the splitter's own, printed by the call.
    if declare -F manifest_version_sync_report_unusable >/dev/null 2>&1 \
        && manifest_version_sync_report_unusable; then
        log_error "Aborting ship: version.sync cannot be read. Nothing was written."
        return 1
    fi

    # Determine version increment type
    if [ -z "$increment_type" ]; then
        increment_type="patch"
    fi

    # Open the per-run diagnostic log (§5.6). Best-effort: never aborts a ship.
    local _ship_log_path _ship_log_mode
    [ "$publish_release" = "true" ] && _ship_log_mode="publish" || _ship_log_mode="local"
    # Called DIRECTLY, never as `x="$(manifest_ship_log_begin …)"`: the function
    # exports MANIFEST_CLI_SHIP_LOG_FILE, and a command substitution keeps that
    # export in its own subshell — every step and footer writer then saw no log
    # and returned at its first line, so each `ship repo` log held its five
    # header lines and nothing else, from v52.0.0 until this was fixed. The fleet
    # path already
    # calls it this way and says why (manifest-fleet.sh, "One run log for the
    # fleet process"). Guarded through the tree's entrypoint by
    # tests/ship_diag_log_real_ship.bats.
    # A fleet member inherits the fleet's exported log path; begin replaces it
    # for this member's own process, so a member's steps land in its own log.
    MANIFEST_CLI_SHIP_LOG_FILE=""
    manifest_ship_log_begin "manifest ship repo ${increment_type} (${_ship_log_mode})" >/dev/null 2>&1 || true
    _ship_log_path="${MANIFEST_CLI_SHIP_LOG_FILE:-}"

    echo "🚀 Starting automated Manifest process..."
    echo ""
    [ -n "$_ship_log_path" ] && echo "   run log:           $_ship_log_path"
    echo "   git repo:          $(manifest_redact "$(git remote get-url origin 2>/dev/null || echo 'none')")"
    echo "   git branch (remote): $(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || echo 'none')"
    echo "   git branch (local):  $(git branch --show-current 2>/dev/null || echo 'unknown')"
    echo "   working folder:    $MANIFEST_CLI_PROJECT_ROOT"
    echo "   docs folder:       $(get_docs_folder "$MANIFEST_CLI_PROJECT_ROOT")"
    echo "   archive folder:    $(get_zarchive_dir)"
    # Captured, not just displayed: the documentation handoff's stale scan needs
    # to know which version string the docs are moving AWAY from, and by the
    # time it runs VERSION already holds the new one.
    local workflow_previous_version
    workflow_previous_version="$({ tr -d '\r' < "$MANIFEST_CLI_PROJECT_ROOT/VERSION"; } 2>/dev/null || echo 'unknown')"
    echo "   previous version:  $workflow_previous_version"
    echo ""

    # Ensure required files exist before proceeding
    echo "🔍 Checking for required files..."
    if ! ensure_required_files "$MANIFEST_CLI_PROJECT_ROOT"; then
        log_error "Failed to ensure required files are present"
        return 1
    fi
    echo ""
    
    # Interactive confirmation for safety
    local interactive_mode=false
    
    # Enable interactive mode with explicit flag values.
    if [ "$interactive" = "--interactive" ] || [ "$interactive" = "true" ] || [ "$interactive" = "1" ]; then
        interactive_mode=true
    fi
    
    # Enable interactive mode if environment variable is set to true
    if is_truthy "${MANIFEST_CLI_INTERACTIVE_MODE:-false}"; then
        interactive_mode=true
    fi
    
    # Disable interactive mode if not in a terminal (CI/CD environments)
    if [ ! -t 0 ]; then
        interactive_mode=false
    fi
    
    if [ "$interactive_mode" = "true" ]; then
        echo "🔍 Safety Check - CI/CD & Collaborative Environment Protection"
        echo "=============================================================="
        echo ""
        echo "📋 Version increment type: $increment_type"
        echo "📍 Current branch: $(git branch --show-current 2>/dev/null || echo 'unknown')"
        echo "🏷️  Current version: $(cat VERSION 2>/dev/null || echo 'unknown')"
        echo ""
        echo "⚠️  This will perform a complete version bump workflow including:"
        echo "   • Sync with remote repository"
        echo "   • Bump version to next $increment_type"
        echo "   • Generate documentation and release notes"
        echo "   • Commit local changes"
        if [ "$publish_release" = "true" ]; then
            echo "   • Create Git tag and push to remote repository"
            echo "   • Publish Homebrew tap formula"
        else
            echo "   • No remote pushes/tags (local-only prep mode)"
        fi
        echo ""
        echo "🤔 What would you like to do?"
        echo ""
        echo "   1) 🧪 Run test/dry-run first (recommended)"
        echo "   2) 🚀 Go ahead and execute $increment_type version bump now"
        echo "   3) ❌ Cancel and exit"
        echo ""
        
        while true; do
            read -r -p "   Enter your choice (1-3): " choice
            case $choice in
                1)
                    echo ""
                    echo "🧪 Running test/dry-run first..."
                    echo "================================"
                    manifest_test_dry_run "$increment_type"
                    echo ""
                    echo "🤔 Test completed. Would you like to proceed with the actual version bump?"
                    read -r -p "   Proceed with $increment_type version bump? (y/N): " proceed
                    case $proceed in
                        [Yy]|[Yy][Ee][Ss])
                            echo ""
                            echo "🚀 Proceeding with $increment_type version bump..."
                            break
                            ;;
                        *)
                            echo "❌ Version bump cancelled by user."
                            return 0
                            ;;
                    esac
                    ;;
                2)
                    echo ""
                    echo "🚀 Proceeding with $increment_type version bump..."
                    break
                    ;;
                3)
                    echo "❌ Version bump cancelled by user."
                    return 0
                    ;;
                *)
                    echo "   ❌ Invalid choice. Please enter 1, 2, or 3."
                    ;;
            esac
        done
        echo ""
    fi
    
    # Get trusted timestamp
    get_time_timestamp
    
    echo "📋 Version increment type: $increment_type"
    echo ""

    # Pre-tag re-entrancy: if a prior ship was interrupted between the version
    # bump and the commit, VERSION is already at the next value but uncommitted.
    # Resume in place (skip the re-bump) instead of double-bumping. Must run
    # BEFORE the auto-commit below, which would otherwise sweep the dirty
    # VERSION into a generic commit and destroy this signal.
    local resume_in_place=false
    local new_version=""
    local pretag_state
    pretag_state="$(manifest_ship_repo_pretag_state "$increment_type")"
    case "$pretag_state" in
        resume-in-place\|*)
            resume_in_place=true
            new_version="${pretag_state#resume-in-place|}"; new_version="${new_version%%|*}"
            log_warning "Interrupted ship detected: VERSION already bumped to ${new_version} but not committed."
            echo "↻ Resuming in place: skipping re-bump; will commit and tag ${new_version}."
            echo ""
            ;;
        tagged\|*)
            local _pt_ver="${pretag_state#tagged|}"; _pt_ver="${_pt_ver%%|*}"
            log_error "VERSION holds ${_pt_ver}, uncommitted, and that version already has a release tag; nothing to re-bump."
            log_error "Restore the committed VERSION (git checkout HEAD -- VERSION) and run the plan again."
            return 1
            ;;
    esac

    # A documentation handoff (§78) left a brief behind: this run either
    # RESUMES it or must refuse. Decided here, before the auto-commit, for the
    # same reason the probe above runs here — the sweep would commit the bumped
    # VERSION and the driver's edits under "Auto-commit before Manifest
    # process", and the bump below would then run again from the swept value,
    # skipping a version (the §76 shape).
    local handoff_pending=false _ho_rc=0
    if declare -F manifest_handoff_pending >/dev/null 2>&1; then
        local _ho_pending _ho_version _ho_increment
        _ho_pending="$(manifest_handoff_pending "$MANIFEST_CLI_PROJECT_ROOT")"
        if [ -n "$_ho_pending" ]; then
            _ho_version="${_ho_pending%%$'\t'*}"
            _ho_increment="$(printf '%s' "$_ho_pending" | cut -f2)"
            if [ "$resume_in_place" = "true" ] && [ "$_ho_version" = "$new_version" ]; then
                handoff_pending=true
                echo "↻ Resuming the documentation handoff for ${_ho_version}."
                local _ho_prior_log _ho_prior_step
                if declare -F manifest_ship_log_latest >/dev/null 2>&1; then
                    _ho_prior_log="$(manifest_ship_log_latest 2>/dev/null || true)"
                    if [ -n "$_ho_prior_log" ] && declare -F manifest_ship_log_last_step >/dev/null 2>&1; then
                        _ho_prior_step="$(manifest_ship_log_last_step "$_ho_prior_log" 2>/dev/null || true)"
                        [ -n "$_ho_prior_step" ] && echo "   prior run stopped at: $_ho_prior_step"
                    fi
                fi
                echo ""
            else
                local _ho_replay="manifest ship repo ${_ho_increment:-patch}"
                [ "$publish_release" != "true" ] && _ho_replay="$_ho_replay --local"
                _ho_replay="$_ho_replay -y"
                local _ho_clear="rm -rf \"\$(git rev-parse --git-dir)/manifest-ship/handoff\""
                log_error "A documentation handoff for ${_ho_version} is pending, and this run would not resume it."
                # WHICH advice is followable depends on why the resume state is
                # gone, and telling someone to re-run the command that just
                # refused is worse than saying nothing. The common case is a
                # driver that committed its own doc edits: VERSION is no longer
                # dirty, so the resume signal can never come back and clearing
                # the brief is the only way forward.
                # The discriminator is whether the PENDING handoff is still
                # resumable at all — not whether THIS run resumes it. A `minor`
                # run against a pending `patch` is refusable with followable
                # advice ("re-run as patch"), because VERSION is still dirty at
                # the pending version. Once that is no longer true the handoff
                # is unreachable and only clearing it moves forward.
                local _ho_disk_version _ho_head_version
                _ho_disk_version="$({ tr -d '[:space:]' < "$MANIFEST_CLI_PROJECT_ROOT/VERSION"; } 2>/dev/null || true)"
                _ho_head_version="$(git -C "$MANIFEST_CLI_PROJECT_ROOT" show HEAD:VERSION 2>/dev/null | tr -d '[:space:]' || true)"
                if [ "$_ho_disk_version" != "$_ho_version" ] || [ "$_ho_head_version" = "$_ho_version" ]; then
                    log_error "VERSION is no longer bumped-and-uncommitted, so that handoff cannot be resumed —"
                    log_error "its work is either already committed or has been reverted."
                    log_error "Clear it and ship normally:  ${_ho_clear} && ${_ho_replay}"
                else
                    log_error "This run is a '${increment_type}' and the pending handoff is a '${_ho_increment:-patch}'."
                    log_error "Re-run exactly: ${_ho_replay}"
                    log_error "Or abandon it:  git checkout HEAD -- VERSION CHANGELOG.md && ${_ho_clear}"
                fi
                log_error "Your own edits since the pause are yours to keep or revert."
                return 1
            fi
        fi
    fi

    # CI verdict pre-flight (§9.27(a)): before the local gate — and before any
    # mutation — consult origin's latest completed `tests` run. Publish mode
    # only: a --local prep pushes nothing, so origin's CI has nothing to bind.
    # Placed ahead of the local gate deliberately: the query costs seconds and
    # the local gate costs minutes, so a red-CI refusal is cheap.
    if [ "$publish_release" = "true" ]; then
        if ! _manifest_ship_step "ci_verdict" manifest_ship_ci_verdict_preflight; then
            emit_ship_failure_report "ci_verdict" "$workflow_start_sha" "$(cat "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}/VERSION" 2>/dev/null || echo unknown)" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi
        echo ""
    fi

    # Baseline the pending set BEFORE the gate: a full-tier gate runs for
    # minutes, and the auto-commit below stages whatever the tree looks like
    # afterwards. Recording it here is what lets that step distinguish the
    # operator's own work from anything that landed mid-run.
    manifest_record_pending_snapshot

    # A resumed documentation handoff hands its own full pass to the gate, which
    # then tests only what changed since (§144(c)).
    _MANIFEST_CLI_GATE_FULL_PASS_THIS_RUN=""
    _MANIFEST_CLI_GATE_RESUME_PASS=""
    if [ "$handoff_pending" = "true" ]; then
        _MANIFEST_CLI_GATE_RESUME_PASS="$(manifest_handoff_gate_pass "$MANIFEST_CLI_PROJECT_ROOT")"
    fi

    # Release gate (pre-bump): run the project's tests BEFORE auto-committing,
    # syncing the remote, or any version mutation, so a failing gate leaves the
    # repo genuinely untouched. Also emits the bypass notice for `none`.
    if ! _manifest_ship_step "release_gate" manifest_release_gate_run "pre-bump"; then
        emit_ship_failure_report "release_gate" "$workflow_start_sha" "$(cat "${MANIFEST_CLI_PROJECT_ROOT:-$PWD}/VERSION" 2>/dev/null || echo unknown)" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
        return 1
    fi
    echo ""

    # Check for uncommitted changes (skipped when resuming in place — the dirty
    # VERSION and any generated docs are captured by the release commit below).
    if [ "$resume_in_place" != "true" ] && [ -n "$(git status --porcelain)" ]; then
        echo "📝 Uncommitted changes detected. Committing first..."
        local timestamp=$(format_timestamp "$MANIFEST_CLI_TIME_TIMESTAMP" '+%Y-%m-%d %H:%M:%S UTC')
        # Add a scope hint to the auto-commit subject so `git log --oneline`
        # alone tells you what got swept up. Hint covers tracked changes
        # AND untracked files, since `commit_changes` runs `git add .`.
        # Describe only what will actually land. The drift guard withholds paths
        # that appeared after the snapshot, so counting raw status here would put
        # a file in the commit subject that the commit does not contain.
        # manifest_pending_commit_paths is the single place that answers "what
        # lands", shared with the guard so the two cannot disagree.
        local _ac_files _ac_count _ac_first _ac_hint=""
        _ac_files="$(manifest_pending_commit_paths)"
        _ac_count=$(printf '%s\n' "$_ac_files" | grep -c .)
        _ac_first=$(printf '%s\n' "$_ac_files" | head -1)
        if [ "$_ac_count" -eq 1 ] && [ -n "$_ac_first" ]; then
            _ac_hint=" ($_ac_first)"
        elif [ "$_ac_count" -gt 1 ]; then
            _ac_hint=" ($_ac_count files: $_ac_first, ...)"
        fi
        echo "⚠️  Auto-committing $_ac_count pending file(s) into this release from $MANIFEST_CLI_PROJECT_ROOT."
        # Wrapped and CHECKED (§82). This ran bare with its return value
        # ignored, so a hook that refused the sweep left the ship to fail later
        # at version_commit — on the same hook, with VERSION already dirty.
        # Failing here is before any version bump, so nothing needs undoing:
        # the pending files are still the operator's own, untouched.
        if ! _manifest_ship_step "auto_commit" commit_changes "Auto-commit before Manifest process$_ac_hint" "$timestamp"; then
            log_error "Failed to auto-commit the pending changes; aborting ship workflow before any version bump. Your files are unchanged."
            emit_ship_failure_report "auto_commit" "$workflow_start_sha" "" "" "not_attempted" "not_applicable"
            return 1
        fi
        echo ""
    fi

    # The snapshot's only job was to scope that auto-commit to what the operator
    # had pending. Drop it before any release step runs: everything Manifest
    # generates from here — VERSION, CHANGELOG, regenerated docs — legitimately
    # post-dates the snapshot. What keeps the release commit honest from here
    # is not a baseline but its scope: it stages only the release's own write
    # areas (TRACKER §4), so a snapshot is neither needed nor usable for it.
    # Cleared outside the block above so a clean tree (auto-commit skipped)
    # cannot leave a stale baseline behind either.
    unset MANIFEST_CLI_GIT_PENDING_SNAPSHOT
    # And no held-out set inherited from an outer process can speak for this
    # ship's completion check; the release commit below records its own.
    unset MANIFEST_CLI_GIT_RELEASE_HELD_OUT

    # The commit the gate's full pass stands for: after the auto-commit, which
    # commits the tree that was tested, and before the sync, which can bring in
    # commits that were not. A pause below records it.
    local _ho_gate_pass="" _gp_epoch _gp_os _gp_tier _gp_sha
    if [ -n "$_MANIFEST_CLI_GATE_FULL_PASS_THIS_RUN" ] \
        && _gp_sha="$(git rev-parse HEAD 2>/dev/null)"; then
        read -r _gp_epoch _gp_os _gp_tier <<<"$_MANIFEST_CLI_GATE_FULL_PASS_THIS_RUN"
        _ho_gate_pass="$_gp_epoch $_gp_sha $_gp_os $_gp_tier"
    fi

    # Sync with remote. Skipped when resuming an interrupted ship: the
    # pre-interrupt run already synced before bumping, and pulling now would run
    # against the dirty uncommitted VERSION and could conflict on that very
    # file — disrupting the resume this path exists to complete.
    if [ "$resume_in_place" != "true" ]; then
        echo "🔄 Syncing with remote..."
        sync_repository
        echo ""
    else
        echo "↻ Skipping remote sync on resume (recovering local release state)."
        echo ""
    fi

    # Bump version (skipped when resuming an interrupted ship — VERSION already
    # holds the intended next value).
    if [ "$resume_in_place" != "true" ]; then
        echo "📦 Bumping version..."
        if ! _manifest_ship_step "version_bump" bump_version "$increment_type"; then
            log_error "Version bump failed"
            return 1
        fi
        new_version=""
        if [ -f "VERSION" ]; then
            new_version=$(tr -d '\r' < VERSION)
        fi
    fi

    if [ -z "$new_version" ]; then
        log_error "Could not determine new version"
        return 1
    fi
    
    echo ""
    
    # Generate documentation using new architecture
    local timestamp=$(format_timestamp "$MANIFEST_CLI_TIME_TIMESTAMP" '+%Y-%m-%d %H:%M:%S UTC')
    #
    # On a documentation-handoff resume the CHANGELOG — and ONLY the CHANGELOG
    # — is left alone (§78). The guard is load-bearing rather than an
    # optimisation: prepend_root_changelog_entry deliberately DELETES an
    # existing `## [<same version>]` section and re-inserts its own, which is
    # what makes re-shipping a version idempotent, so regenerating it here
    # would silently overwrite the driver's work and commit the skeleton.
    #
    # Everything else still generates. Skipping the whole step was the first
    # cut and it was wrong in a way the handoff's own R5 caught: the README and
    # docs/INDEX.md managed version blocks are Manifest's output, not the
    # driver's, so a resume that skipped them shipped blocks still naming the
    # PREVIOUS version — and then failed its own verification for it, on every
    # re-run, in any repo carrying those markers.
    if [ "$handoff_pending" = "true" ]; then
        echo "📚 Generating documentation (keeping your CHANGELOG edits)..."
    else
        echo "📚 Generating documentation and release notes..."
    fi
    if ! MANIFEST_CLI_DOCS_GENERATE_CHANGELOG="$([ "$handoff_pending" = "true" ] && echo false || echo "${MANIFEST_CLI_DOCS_GENERATE_CHANGELOG:-true}")" \
            _manifest_ship_step "doc_generation" manifest_docs_generate "$new_version" "$timestamp" "$increment_type"; then
        log_error "Document generation aborted; aborting ship workflow."
        emit_ship_failure_report "doc_generation" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
        return 1
    fi
    echo "✅ Documentation generated successfully"
    echo ""

    # Archive previous version documentation to zArchive. Skipped on a resume
    # for the smaller reason that the first run already did it.
    if [ "$handoff_pending" != "true" ]; then
        echo "📁 Archiving previous version documentation..."
        if ! _manifest_ship_step "archive_sweep" main_cleanup "$new_version" "$timestamp"; then
            log_error "Archive sweep aborted; aborting ship workflow."
            emit_ship_failure_report "archive_sweep" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi
        echo ""
    fi
    
    # Final markdown validation, report only (TRACKER §3). This step used to
    # pass "true", which rewrote README.md and every .md under docs/ through
    # clean_markdown — hard line breaks and whitespace inside fenced code
    # stripped, blank-line runs collapsed — and the version commit below then
    # carried the rewrite, named in no preview. It validates the files as
    # written and changes nothing.
    echo "🔍 Final markdown validation (report only)..."
    if validate_project "false"; then
        echo "✅ Markdown validation completed"
    else
        echo "⚠️  Markdown validation found issues; the files are left as written, continuing..."
    fi
    echo ""
    
    # Documentation handoff (§78). Placed here deliberately: after the markdown
    # validation above, so what the driver is shown and what the re-run verifies
    # is exactly what the release commit below will carry; and before that
    # commit, so a pause leaves nothing committed, tagged or pushed.
    if [ "$handoff_pending" = "true" ]; then
        if ! _manifest_ship_step "handoff_verify" manifest_handoff_verify "$new_version"; then
            emit_ship_pause_report "handoff_verify" "$new_version" "$increment_type" "$publish_release" "not-verified" "$workflow_start_sha"
            return "${MANIFEST_CLI_SHIP_HANDOFF_PAUSED_EXIT_CODE:-4}"
        fi
        echo ""
    elif declare -F manifest_handoff_should_pause >/dev/null 2>&1 && \
         { manifest_handoff_should_pause; _ho_rc=$?; [ "$_ho_rc" -ne 2 ] || { \
             log_error "Refusing to release with an unreadable docs.handoff policy; nothing was committed."; \
             return 1; }; [ "$_ho_rc" -eq 0 ]; }; then
        local _ho_previous_version="$workflow_previous_version"
        local _ho_local="true"
        [ "$publish_release" = "true" ] && _ho_local="false"
        if ! _manifest_ship_step "doc_handoff" manifest_handoff_pause \
                "$new_version" "$_ho_previous_version" "$timestamp" "$increment_type" "$_ho_local" "$_ho_gate_pass"; then
            log_error "Documentation handoff could not be prepared; aborting before the release commit."
            emit_ship_failure_report "doc_handoff" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi
        emit_ship_pause_report "doc_handoff" "$new_version" "$increment_type" "$publish_release" "paused" "$workflow_start_sha"
        return "${MANIFEST_CLI_SHIP_HANDOFF_PAUSED_EXIT_CODE:-4}"
    fi

    # Commit version changes. `release` scope: only the release's own write
    # areas are staged (TRACKER §4). Anything else dirty — written by the
    # sync's merge, a provider command, a hook or another session during the
    # steps above — is named and left in the working tree, and the completion
    # check below accepts exactly that set.
    echo "💾 Committing version changes..."
    local pre_version_commit_sha
    pre_version_commit_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
    if ! _manifest_ship_step "version_commit" commit_changes "Bump version to $new_version" "$timestamp" release; then
        log_error "Failed to commit version bump; aborting ship workflow."
        emit_ship_failure_report "version_commit" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
        return 1
    fi
    workflow_version_commit_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
    if [[ -z "$workflow_version_commit_sha" || "$workflow_version_commit_sha" == "$pre_version_commit_sha" ]]; then
        log_error "Version commit did not advance HEAD (pre=${pre_version_commit_sha:-unknown} post=${workflow_version_commit_sha:-unknown}); aborting ship workflow."
        emit_ship_failure_report "version_commit" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
        return 1
    fi
    # The handoff is complete once its work is committed, and not before: the
    # state is cleared only after HEAD has been confirmed to advance, so a
    # refused commit leaves the brief in place for the next attempt.
    if [ "$handoff_pending" = "true" ] && declare -F manifest_handoff_clear >/dev/null 2>&1; then
        manifest_handoff_clear "$MANIFEST_CLI_PROJECT_ROOT"
    fi
    echo ""

    # Validate repository state after commit
    echo "🔍 Validating repository state..."
    validate_repository || true
    echo ""
    
    if [ "$publish_release" = "true" ]; then
        workflow_tag_name="$(manifest_release_tag_name "$new_version")"

        # Resolve which commit the release tag should point at.
        # version_commit — the explicit "Bump version to X" commit, even when
        #                  a CHANGELOG commit follows it. Default.
        # release_head   — current HEAD at tagging time (post-CHANGELOG).
        #                  Homebrew publication happens later by generating a
        #                  tap formula; it must not create a CLI repo commit.
        local tag_target_sha
        tag_target_sha="$(resolve_tag_target_sha "$workflow_version_commit_sha")"

        # From the tag onward this release is "in flight": it exists locally
        # and is not complete until the summary below. Record that BEFORE the
        # tag is made, so a run killed between any two later steps still leaves
        # the fact behind for the next ship's plan (manifest_ship_repo_unfinished).
        manifest_ship_inflight_begin "$new_version" "$workflow_tag_name" "$tag_target_sha"

        # Create git tag
        if ! _manifest_ship_step "create_tag" create_tag "$new_version" "$tag_target_sha"; then
            # No tag, nothing to finish: the record would describe a release
            # that does not exist. Kept only if the tag was in fact created.
            if ! git rev-parse "${workflow_tag_name}^{commit}" >/dev/null 2>&1; then
                manifest_ship_inflight_clear
            fi
            log_error "Tag creation failed; aborting ship workflow."
            emit_ship_failure_report "create_tag" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi
        # Only a release whose own gate ran in full starts a grace period. A
        # narrowed run, or one with no gate, may find an earlier run's record.
        if [ -n "$_MANIFEST_CLI_GATE_FULL_PASS_THIS_RUN" ]; then
            _manifest_gate_record_full_pass_tag "$workflow_tag_name"
        fi
        echo ""

        # Push changes
        workflow_push_status="attempted"
        if ! _manifest_ship_step "push_changes" push_changes "$new_version"; then
            # push_changes reports its per-remote ledger verdict: "partial" when
            # some remotes already have the release (§8.1a), else "failed".
            workflow_push_status="${_MANIFEST_CLI_GIT_PUSH_STATUS:-failed}"
            log_error "Push failed; aborting ship workflow."
            emit_ship_failure_report "push_changes" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi
        workflow_push_status="success"
        workflow_pushed_head_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
        echo ""

        # Release gate (post-push): for remote-ci/all, require the pushed
        # commit's CI to be green before publishing the GitHub Release and tap
        # formula. The tag is already pushed; only the publish is gated.
        if ! _manifest_ship_step "release_gate_post_push" manifest_release_gate_run "post-push"; then
            # Reported under the post-push step's own name: the pre-bump gate
            # shares "release_gate", and that name classifies as "nothing is
            # public", which printed tag-delete and hard-reset advice here.
            emit_ship_failure_report "release_gate_post_push" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
            return 1
        fi

        if ! manifest_ship_post_push_steps "$new_version" "$workflow_start_sha" "$workflow_tag_name" "$workflow_push_status"; then
            return 1
        fi
        workflow_homebrew_status="${_MANIFEST_SHIP_LAST_HOMEBREW_STATUS:-skipped}"
        workflow_github_release_status="${_MANIFEST_SHIP_LAST_GITHUB_RELEASE_STATUS:-skipped}"

        workflow_actions_status="attempted"
        local workflow_final_head_sha
        workflow_final_head_sha="$(git rev-parse HEAD 2>/dev/null || echo "")"
        if manifest_check_github_actions_for_head "$workflow_final_head_sha"; then
            workflow_actions_status="passed"
        else
            local actions_rc=$?
            if [[ "$actions_rc" -eq 1 ]]; then
                workflow_actions_status="failed"
                echo "⚠️  GitHub Actions failed after publish. Release artifacts were already pushed."
            else
                workflow_actions_status="skipped"
            fi
        fi
        # §9.27(a) completion report: name the CI run this push just triggered.
        # Only when the waiter above did not run (default: it is disabled and
        # reports "skipped") — when it ran, it already named and watched the run.
        if [ "$workflow_actions_status" = "skipped" ]; then
            manifest_ship_completion_ci_report "$workflow_final_head_sha"
        fi
        echo ""
    else
        echo "🧰 Prep mode complete: skipped tag/push/Homebrew tap publish steps."
        echo ""
    fi

    # Update repository metadata
    update_repository_metadata
    if ! manifest_ship_assert_completion_clean "$publish_release" "$workflow_pushed_head_sha"; then
        emit_ship_failure_report "completion_clean" "$workflow_start_sha" "$new_version" "$workflow_tag_name" "$workflow_push_status" "$workflow_homebrew_status"
        return 1
    fi
    echo ""
    
    # Success message
    echo "🎉 Manifest process completed successfully!"
    echo ""
    
    # Summary
    echo "📋 Summary:"
    echo "   - Version: $new_version"
    if [ "$publish_release" = "true" ]; then
        echo "   - Tag: $workflow_tag_name"
        echo "   - Remotes: All pushed successfully"
        echo "   - GitHub Release: $workflow_github_release_status"
        echo "   - GitHub Actions: $workflow_actions_status"
    else
        echo "   - Tag: (not created in prep mode)"
        echo "   - Remotes: (no pushes in prep mode)"
    fi
    echo "   - Timestamp: $timestamp"
    echo "   - Source: $MANIFEST_CLI_TIME_SERVER ($MANIFEST_CLI_TIME_SERVER_IP)"
    echo "   - Offset: $MANIFEST_CLI_TIME_OFFSET seconds"
    echo "   - Uncertainty: ±$MANIFEST_CLI_TIME_UNCERTAINTY seconds"
    echo "   - Method: $MANIFEST_CLI_TIME_METHOD"

    # The release is complete: it is no longer in flight.
    if [ "$publish_release" = "true" ]; then
        manifest_ship_inflight_clear
    fi

    _emit_ship_status_file \
        result success \
        version "$new_version" \
        tag "${workflow_tag_name:-}" \
        push_status "${workflow_push_status:-skipped}" \
        homebrew_status "${workflow_homebrew_status:-skipped}" \
        gate_status "${_MANIFEST_CLI_SHIP_LAST_GATE_STATUS:-not-run}" \
        gate_policy "${_MANIFEST_CLI_SHIP_LAST_GATE_POLICY:-}" \
        gate_layer "${_MANIFEST_CLI_SHIP_LAST_GATE_LAYER:-}" \
        gate_reason "${_MANIFEST_CLI_SHIP_LAST_GATE_REASON:-}"

    # Close the per-run diagnostic log (§5.6) on the success path.
    manifest_ship_log_end "success" "${_MANIFEST_CLI_SHIP_LAST_STEP:-}"

    if manifest_ship_should_run_followup_patch "$increment_type" "$publish_release" "$workflow_tag_name"; then
        manifest_ship_run_followup_patch
    fi
}

# Test/dry-run function for safety
manifest_test_dry_run() {
    local increment_type="$1"
    local current_version=$(cat VERSION 2>/dev/null || echo "unknown")
    local next_version=""
    
    echo "🧪 Manifest Test/Dry-Run Mode"
    echo "============================="
    echo ""
    echo "   git repo:          $(manifest_redact "$(git remote get-url origin 2>/dev/null || echo 'none')")"
    echo "   git branch (remote): $(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || echo 'none')"
    echo "   git branch (local):  $(git branch --show-current 2>/dev/null || echo 'unknown')"
    echo "   working folder:    $MANIFEST_CLI_PROJECT_ROOT"
    echo "   docs folder:       $(get_docs_folder "$MANIFEST_CLI_PROJECT_ROOT")"
    echo "   archive folder:    $(get_zarchive_dir)"
    echo "   previous version:  $(cat "$MANIFEST_CLI_PROJECT_ROOT/VERSION" 2>/dev/null || echo 'unknown')"
    echo ""

    # Test file requirements
    echo "📁 File Requirements Testing:"
    if ensure_required_files "$MANIFEST_CLI_PROJECT_ROOT"; then
        echo "   ✅ All required files are present or created"
    else
        echo "   ❌ Failed to ensure required files"
    fi
    echo ""
    
    # Test version increment logic
    echo "📋 Version Testing:"
    echo "   Current version: $current_version"
    
    # Delegates to the one implementation. This block used to hold a third copy
    # of the arithmetic, in awk, and it was the least correct of the three: for
    # `patch` it incremented the LAST field rather than the patch field, so from
    # 20.1.0.3 the run offered to cut 20.1.0.4 — a revision bump — while the plan
    # said 20.1.1.3 and the file would have become 20.1.1. `revision` appended a
    # fifth segment (20.1.0.3.1). This is the surface labelled "recommended" in
    # the interactive menu, so it was the copy a cautious user was most likely
    # to read before consenting.
    next_version="$(get_next_version "$increment_type" 2>/dev/null)" || next_version=""

    if [ -n "$next_version" ]; then
        echo "   Next version: $next_version"
    else
        echo "   Next version: unavailable (could not compute from '$current_version')"
    fi
    echo "   Increment type: $increment_type"
    echo ""
    
    # Test Git status
    echo "🔍 Git Status Check:"
    if git rev-parse --git-dir >/dev/null 2>&1; then
        echo "   ✅ In Git repository"
        echo "   📍 Current branch: $(git branch --show-current)"
        echo "   📡 Remote: $(manifest_redact "$(git remote get-url origin 2>/dev/null || echo 'none')")"
        
        # Check for uncommitted changes
        if [ -n "$(git status --porcelain)" ]; then
            echo "   ⚠️  Uncommitted changes detected"
        else
            echo "   ✅ Working directory clean"
        fi
    else
        echo "   ❌ Not in a Git repository"
    fi
    echo ""
    
    # Test timestamp functionality
    echo "🕐 Timestamp Testing:"
    if command -v curl >/dev/null 2>&1; then
        echo "   ✅ curl command available (HTTPS timestamps)"
    else
        echo "   ⚠️  curl not available (will use system time)"
    fi
    echo ""
    
    # Test documentation generation
    echo "📚 Documentation Testing:"
    if [ -f "README.md" ]; then
        echo "   ✅ README.md exists"
    else
        echo "   ❌ README.md missing"
    fi
    
    local docs_dir=$(get_docs_folder)
    if [ -d "$docs_dir" ]; then
        echo "   ✅ Documentation directory exists: $(basename "$docs_dir")/"
    else
        echo "   ❌ Documentation directory missing: $(basename "$docs_dir")/"
    fi
    echo ""
    
    # Test configuration
    echo "⚙️  Configuration Testing:"
    if [ -f "env.example" ]; then
        echo "   ✅ env.example exists"
    else
        echo "   ❌ env.example missing"
    fi
    
    if [ -f "manifest.config" ]; then
        echo "   ✅ manifest.config exists"
    else
        echo "   ❌ manifest.config missing"
    fi
    echo ""
    
    # Test security
    echo "🔒 Security Testing:"
    if manifest security --check >/dev/null 2>&1; then
        echo "   ✅ Security audit passed"
    else
        echo "   ⚠️  Security audit had issues (check with 'manifest security --check')"
    fi
    echo ""
    
    echo "✅ Test/dry-run completed successfully!"
    echo "   All systems appear ready for version bump."
}

# Main function for command-line usage
main() {
    case "${1:-help}" in
        "ship"|"prep")
            local increment_type="${2:-patch}"
            local interactive="${3:-false}"
            manifest_ship_workflow "$increment_type" "$interactive" "false"
            ;;
        "test")
            local increment_type="${2:-patch}"
            manifest_test_dry_run "$increment_type"
            ;;
        "help"|"--help")
            echo "Manifest Orchestrator Module"
            echo "==========================="
            echo ""
            echo "Usage: $0 [command] [options]"
            echo ""
            echo "Commands:"
            echo "  ship [type] [interactive]  - Complete ship workflow (local-only)"
            echo "  test [type]              - Test/dry-run mode"
            echo "  help                     - Show this help"
            echo ""
            echo "Options:"
            echo "  type: patch, minor, major, revision (default: patch)"
            echo "  interactive: --interactive for interactive mode"
            echo ""
            echo "Examples:"
            echo "  $0 ship minor"
            echo "  $0 ship patch --interactive"
            echo "  $0 test major"
            ;;
        *)
            show_usage_error "$1"
            ;;
    esac
}

# Back-compat: old name forwards to the renamed function. Remove once external
# callers (if any) have migrated.
# If script is being executed directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
