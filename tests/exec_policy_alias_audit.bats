#!/usr/bin/env bats
# §2.3 smoke tier (safety-contract suite)
# bats file_tags=smoke
#
# Execution-policy edge audit (TRACKER §2.3).
#
# The canonical command surface (ship/refresh/prep/pr/docs subcommands) is
# covered by preview_no_write.bats. This file guards the *deprecated alias*
# surface: a hidden legacy alias that mutates must still route through the
# safe-by-default contract — preview on default invocation, mutate only on -y.
#
# Regression anchor: `manifest cleanup` (deprecated plumbing for the archive
# move) previously called main_cleanup() unconditionally, mutating the doc
# tree with no preview and no consent. Each test below would have caught that.

load 'helpers/setup'
load 'helpers/preview_no_write'

setup() {
    SCRATCH="$(mk_scratch)"
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/work"
    export HOME
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
    unset MANIFEST_CLI_AUTO_CONFIRM
}

run_manifest() {
    cd "$SCRATCH/work"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" "$@"
}

# A committed repo carrying an archivable historical doc, so that an
# unguarded cleanup has something concrete it could move/prune.
setup_repo_with_archivable_docs() {
    git -C "$SCRATCH/work" init -q
    git -C "$SCRATCH/work" config user.email "t@t.co"
    git -C "$SCRATCH/work" config user.name "t"
    echo "1.2.3" > "$SCRATCH/work/VERSION"
    mkdir -p "$SCRATCH/work/docs"
    printf '# old\n' > "$SCRATCH/work/docs/RELEASE_NOTES_v1.0.0.md"
    git -C "$SCRATCH/work" add -A
    git -C "$SCRATCH/work" commit -qm init
}

setup_repo_with_remote() {
    git -C "$SCRATCH/work" init -q
    echo "1.2.3" > "$SCRATCH/work/VERSION"
    git -C "$SCRATCH/work" remote add origin https://example.invalid/example.git
}

# Snapshot-and-diff wrapper: assert the invocation left the sandbox identical.
assert_preview_clean() {
    local before after
    before="$(preview_snapshot)"
    run_manifest "$@"
    after="$(preview_snapshot)"
    assert_no_writes "$before" "$after"
    [ "$status" -eq 0 ]
}

# -----------------------------------------------------------------------------
# manifest cleanup
#
# This is the §2.3 regression: cleanup must not mutate without consent, and must
# still apply when -y is given.
#
# `cleanup` was a hidden, DEPRECATED alias for the documentation archiving that
# `refresh repo` absorbed. It is now a current command with its own job —
# removing Manifest's own leftovers (retired scaffold sidecars, temp files,
# stale worktree records). The safe-by-default property these tests guard is
# unchanged and is the reason they stay; only the mutation they provoke is
# different, so the apply test now asserts FILE STATE rather than a log line,
# per the §12b ratchet.
# -----------------------------------------------------------------------------

@test "cleanup: default invocation previews and makes no writes" {
    setup_repo_with_archivable_docs
    assert_preview_clean cleanup
    [ ! -e "$SCRATCH/work/docs/zArchive" ]
}

@test "cleanup: --dry-run previews and makes no writes" {
    setup_repo_with_archivable_docs
    assert_preview_clean cleanup --dry-run
    [ ! -e "$SCRATCH/work/docs/zArchive" ]
}

@test "cleanup: AUTO_CONFIRM=1 default still previews and makes no writes" {
    setup_repo_with_archivable_docs
    export MANIFEST_CLI_AUTO_CONFIRM=1
    assert_preview_clean cleanup
    [ ! -e "$SCRATCH/work/docs/zArchive" ]
}

# The inverse of the test this replaces. `cleanup` is no longer deprecated, and
# advertising a replacement for a command that is now the replacement would send
# users to `refresh repo` for a job it does not do.
@test "cleanup: no longer emits a deprecation warning" {
    setup_repo_with_archivable_docs
    run_manifest cleanup
    [ "$status" -eq 0 ]
    ! grep -qi "deprecated" <<<"$output"
}

@test "cleanup: a preview names the leftovers and still writes nothing" {
    setup_repo_with_archivable_docs
    echo stale > "$SCRATCH/work/.gitignore.manifest"

    run_manifest cleanup
    [ "$status" -eq 0 ]
    grep -q ".gitignore.manifest" <<<"$output"
    grep -q "No changes written" <<<"$output"
    # Named, not removed.
    [ -f "$SCRATCH/work/.gitignore.manifest" ]
}

@test "cleanup: -y applies and removes an untracked retired sidecar" {
    setup_repo_with_archivable_docs
    echo stale > "$SCRATCH/work/.gitignore.manifest"

    run_manifest cleanup -y
    [ "$status" -eq 0 ]
    grep -q "Applying because -y/--yes was provided." <<<"$output"
    [ ! -f "$SCRATCH/work/.gitignore.manifest" ]
}

# The `-y` contract is "no prompt, TTY or not". A prompt would block or fail on
# closed stdin, so this is the only assertion that actually proves its absence
# rather than restating the intent.
@test "cleanup: -y completes with stdin closed and no controlling TTY" {
    setup_repo_with_archivable_docs
    echo stale > "$SCRATCH/work/.gitignore.manifest"

    cd "$SCRATCH/work"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" cleanup repo -y < /dev/null
    [ "$status" -eq 0 ]
    [ ! -f "$SCRATCH/work/.gitignore.manifest" ]
}

# -----------------------------------------------------------------------------
# Deprecated alias: manifest prep <type> (-> manifest ship repo <type> --local)
#
# The old "prep-as-local-release" syntax must reach ship's preview, not apply.
# -----------------------------------------------------------------------------

@test "removed prep <type> refuses and makes no writes" {
    setup_repo_with_remote
    local before; before="$(preview_snapshot)"
    run_manifest prep patch
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unknown command: prep"* ]]
    assert_no_writes "$before" "$(preview_snapshot)"
}

@test "removed prep <type> stays refused with AUTO_CONFIRM=1" {
    setup_repo_with_remote
    export MANIFEST_CLI_AUTO_CONFIRM=1
    local before; before="$(preview_snapshot)"
    run_manifest prep patch
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unknown command: prep"* ]]
    assert_no_writes "$before" "$(preview_snapshot)"
}

# TRACKER §3(e). The directory sweep had no preview at all; `manifest docs
# cleanup` is the plan that names what it would remove. Through the real
# entrypoint, because the line is printed by the dispatcher, not the sweep.
@test "docs cleanup: the preview names the empty directories it would remove, and removes none" {
    setup_repo_with_archivable_docs
    mkdir -p "$SCRATCH/work/docs/stale-empty" "$SCRATCH/work/output"

    run_manifest docs cleanup
    [ "$status" -eq 0 ]
    grep -q "Would remove these empty directories under the docs folder:" <<<"$output"
    grep -q "docs/stale-empty/" <<<"$output"
    refute grep -q "output/" <<<"$output"
    [ -d "$SCRATCH/work/docs/stale-empty" ]
    [ -d "$SCRATCH/work/output" ]
}

# TRACKER §2(c). The parser asks whether a word is an increment and discards
# the answer's output, so a refused version.components reached the user as
# "Unknown option: minor" under a usage line that lists `minor`.
@test "ship repo: an unreadable version.components is the reason on the screen, and nothing is written" {
    setup_repo_with_archivable_docs
    MANIFEST_CLI_VERSION_COMPONENTS=$'major,minor\npatch,revision' run_manifest ship repo minor
    [ "$status" -ne 0 ]
    grep -q "version.components" <<<"$output"
    grep -q "multiple lines" <<<"$output"
    refute grep -q "Unknown option" <<<"$output"

    # Nothing is written, asked of the APPLY route: a preview writes nothing
    # whatever the list says, so asserting VERSION after one could not fail.
    # Before the fix this run used the first line's names and wrote 1.3.0.
    local commits_before
    commits_before="$(git -C "$SCRATCH/work" rev-list --count HEAD)"
    MANIFEST_CLI_VERSION_COMPONENTS=$'major,minor\npatch,revision' run_manifest ship repo minor -y --local
    [ "$status" -ne 0 ]
    grep -q "multiple lines" <<<"$output"
    [ "$(cat "$SCRATCH/work/VERSION")" = "1.2.3" ]
    [ "$(git -C "$SCRATCH/work" rev-list --count HEAD)" = "$commits_before" ]
    [ -z "$(git -C "$SCRATCH/work" tag)" ]

    # Help is still help. A first cut stopped before the argument loop, and
    # `ship repo --help` printed the refusal and exited 1.
    MANIFEST_CLI_VERSION_COMPONENTS=$'major,minor\npatch,revision' run_manifest ship repo --help
    [ "$status" -eq 0 ]
    refute grep -q "cannot be read" <<<"$output"

    # Positive control: the same command with a readable list gets as far as a plan.
    MANIFEST_CLI_VERSION_COMPONENTS="major,minor,patch,revision" run_manifest ship repo minor
    refute grep -q "cannot be read" <<<"$output"
    grep -q "1.3.0" <<<"$output"
}

# TRACKER §2(c), the fleet parser. It passes a word that did not resolve on as
# a fleet argument and then finds no release type, so the user who typed one
# was told "ship fleet requires a release type".
@test "ship fleet: an unreadable version.components is the reason on the screen, and nothing is written" {
    setup_repo_with_archivable_docs
    MANIFEST_CLI_VERSION_COMPONENTS=$'major,minor\npatch,revision' run_manifest ship fleet minor -y --local
    [ "$status" -ne 0 ]
    grep -q "version.components" <<<"$output"
    grep -q "multiple lines" <<<"$output"
    refute grep -q "requires a release type" <<<"$output"
    [ "$(cat "$SCRATCH/work/VERSION")" = "1.2.3" ]
    [ -z "$(git -C "$SCRATCH/work" tag)" ]

    # Control: a readable list and no release type is still the usage error.
    MANIFEST_CLI_VERSION_COMPONENTS="major,minor,patch,revision" run_manifest ship fleet
    [ "$status" -ne 0 ]
    grep -q "requires a release type" <<<"$output"
    refute grep -q "cannot be read" <<<"$output"
}
