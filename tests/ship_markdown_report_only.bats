#!/usr/bin/env bats
# bats file_tags=smoke
# §3 — the ship's markdown step reports and writes nothing.
#
# It ran `validate_project "true"`, which rewrote README.md and every .md under
# docs/ through clean_markdown just before the release commit: trailing
# whitespace stripped (a markdown hard line break is two trailing spaces) and
# runs of blank lines collapsed, in prose and inside fenced code alike. The
# version commit stages the docs tree, so the rewrite went out inside the
# release, named in no preview. Observed on this repo's own 2026-12-12 major
# release, whose release commit carried a one-line docs/TRACKER.md change beside VERSION and
# CHANGELOG.md. Now the step validates the files as written, says what it
# found, and leaves them alone.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    export SCRATCH
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/work" "$SCRATCH/orig"
    export HOME
}

teardown() {
    unset MANIFEST_CLI_AUTO_CONFIRM MANIFEST_CLI_RELEASE_GATE MANIFEST_CLI_GIT_DEFAULT_BRANCH
    unset MANIFEST_CLI_TIME_SERVER1 MANIFEST_CLI_TIME_TIMEOUT MANIFEST_CLI_TIME_RETRIES
    cd /tmp
    rm -rf "$SCRATCH"
}

# Trusted time offline and fast (pattern: ci_verdict.bats).
neutralize_trusted_time() {
    export MANIFEST_CLI_TIME_SERVER1="https://127.0.0.1:9/"
    export MANIFEST_CLI_TIME_TIMEOUT=1
    export MANIFEST_CLI_TIME_RETRIES=1
}

# A repo at 1.2.3 whose committed docs are exactly what clean_markdown changes:
# a hard line break, trailing whitespace inside a fenced block, and a run of
# blank lines. Copies of each file are kept beside it. Prints the repo path.
_mk_repo_with_docs() {
    local repo="$SCRATCH/work/repo"
    mkdir -p "$repo/docs"
    git -C "$repo" init -q
    git -C "$repo" symbolic-ref HEAD refs/heads/main
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name test
    echo "1.2.3" > "$repo/VERSION"
    printf '# Project\n\nFirst line, then a hard break  \nsecond line.\n' > "$repo/README.md"
    printf '# Notes\n\nKept apart on purpose.\n\n\n\nEnd.\n\n```diff\n- old  \n+ new\n```\n' \
        > "$repo/docs/notes.md"
    cp "$repo/README.md" "$SCRATCH/orig/README.md"
    cp "$repo/docs/notes.md" "$SCRATCH/orig/notes.md"
    git -C "$repo" add -A
    git -C "$repo" commit -qm "init 1.2.3"
    echo "$repo"
}

_ship_local() {
    export MANIFEST_CLI_AUTO_CONFIRM=1
    export MANIFEST_CLI_GIT_DEFAULT_BRANCH=main
    # The gate is not what this file is about.
    export MANIFEST_CLI_RELEASE_GATE=none
    neutralize_trusted_time
    cd "$1"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" ship repo patch --local -y
}

@test "CONTROL: clean_markdown does change both fixture files, so an unchanged file below is evidence" {
    load_modules "docs/manifest-markdown-validation.sh"
    local repo; repo="$(_mk_repo_with_docs)"
    [ "$(clean_markdown "$(cat "$repo/README.md")")" != "$(cat "$repo/README.md")" ]
    [ "$(clean_markdown "$(cat "$repo/docs/notes.md")")" != "$(cat "$repo/docs/notes.md")" ]
}

@test "a ship leaves README.md and docs/*.md as written, and its release commit does not carry them" {
    local repo base; repo="$(_mk_repo_with_docs)"
    base="$(git -C "$repo" rev-parse HEAD)"
    _ship_local "$repo"
    [ "$status" -eq 0 ]
    [ "$(cat "$repo/VERSION")" = "1.2.4" ]
    # The ship committed something, so the next check can see a change.
    [ -n "$(git -C "$repo" rev-list "$base..HEAD")" ]
    # Byte for byte: the hard break, the fenced whitespace and the blank run.
    cmp "$SCRATCH/orig/README.md" "$repo/README.md"
    cmp "$SCRATCH/orig/notes.md" "$repo/docs/notes.md"
    # No commit the ship made touches either file.
    [ -z "$(git -C "$repo" log --format= --name-only "$base..HEAD" -- README.md docs/notes.md)" ]
    [ -z "$(git -C "$repo" status --porcelain)" ]
    # The step still reports, and says nothing was changed.
    [[ "$output" == *"Trailing whitespace found"* ]]
    [[ "$output" == *"left as written"* ]]
    [[ "$output" != *"Cleaned:"* ]]
}

@test "CONTROL: a ship whose docs pass validation reports them valid and changes nothing" {
    local repo; repo="$(_mk_repo_with_docs)"
    printf '# Project\n\nPlain text.\n' > "$repo/README.md"
    printf '# Notes\n\nPlain text.\n' > "$repo/docs/notes.md"
    git -C "$repo" commit -qam "plain docs"
    _ship_local "$repo"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Markdown validation completed"* ]]
    [[ "$output" != *"left as written"* ]]
}
