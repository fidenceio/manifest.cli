#!/usr/bin/env bats

# TRACKER §3 — the temporary-file sweep must not run wider than the caller
# asked for. It executes as the `archive_sweep` ship step, so anything it
# deletes is deleted on every release; before 2026-08-23 it walked the whole
# project root and removed every pattern hit, which took out git-tracked user
# files and files inside `.git/`.
#
# These assert file state (created / provably not created), not log lines, per
# the §12b test-policy ratchet.

load 'helpers/setup'

setup() {
    load_modules "core/manifest-config.sh" "docs/manifest-documentation.sh" "docs/manifest-cleanup-docs.sh"
    set_default_configuration
    SCRATCH="$(mk_scratch)"
    cd "$SCRATCH"
    git init -q
    git config user.email "test@example.com"
    git config user.name "Test"
    mkdir -p docs src
    echo "1.0.0" > VERSION
    git add VERSION && git commit -q -m "init repo"
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH"
    export MANIFEST_CLI_PROJECT_ROOT
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

# POSITIVE CONTROL. Every "survived" assertion below is only meaningful if the
# sweep provably runs and deletes something in this fixture. Without this, a
# sweep that silently did nothing at all would pass the whole file.
@test "POSITIVE CONTROL: an untracked temp file inside docs/ is swept" {
    echo throwaway > docs/generated.tmp

    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ ! -f "docs/generated.tmp" ]
}

@test "an untracked .DS_Store is swept anywhere in the tree" {
    # OS droppings are never user content, so these stay tree-wide.
    echo junk > .DS_Store
    echo junk > src/.DS_Store

    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ ! -f ".DS_Store" ]
    [ ! -f "src/.DS_Store" ]
}

@test "a git-tracked file matching a sweep pattern is never deleted" {
    echo "hand-written notes" > notes.bak
    echo "kept backup" > src/keep.bak
    git add notes.bak src/keep.bak && git commit -q -m "tracked user backups"

    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ -f "notes.bak" ]
    [ -f "src/keep.bak" ]
    # Nothing was destroyed, so git sees no deletion to commit.
    run git status --porcelain
    [ -z "$output" ]
}

@test "a tracked file is spared even inside the in-scope docs tree" {
    # Tracked beats scope: docs/ is swept, but committed content is not a temp.
    echo "committed on purpose" > docs/committed.bak
    git add docs/committed.bak && git commit -q -m "tracked backup in docs"

    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ -f "docs/committed.bak" ]
}

@test "a staged-but-uncommitted file counts as tracked" {
    # The guard reads the index, so content the user has staged — and is about
    # to commit — is protected too.
    echo "about to commit this" > docs/staged.bak
    git add docs/staged.bak

    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ -f "docs/staged.bak" ]
}

@test "editor-backup patterns are not swept outside the generated docs tree" {
    # *.tmp/*.bak/*~ are plausibly hand-authored, so they are scoped to where
    # this module's own generators write.
    echo scratch > stray.tmp
    echo scratch > src/work.bak
    echo scratch > src/draft.txt~

    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ -f "stray.tmp" ]
    [ -f "src/work.bak" ]
    [ -f "src/draft.txt~" ]
}

@test "nothing inside .git is swept" {
    echo internal > .git/objects/decoy.tmp
    mkdir -p .git/manifest-probe
    echo internal > .git/manifest-probe/thing.bak

    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ -f ".git/objects/decoy.tmp" ]
    [ -f ".git/manifest-probe/thing.bak" ]
}

@test "the empty-directory sweep leaves git's own store alone" {
    # The old guard was an exact match on \$root/.git, so `.git/refs/tags` and
    # its empty siblings were removed while `.git` itself was skipped.
    local -a git_empty_dirs=()
    local d
    while IFS= read -r d; do
        git_empty_dirs+=("$d")
    done < <(find .git -type d -empty | sort)
    # Positive control for this test's own fixture: a fresh repo has some.
    [ "${#git_empty_dirs[@]}" -gt 0 ]

    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    for d in "${git_empty_dirs[@]}"; do
        [ -d "$d" ]
    done
}

@test "the empty-directory sweep leaves a git store nested under the docs tree alone" {
    # The sweep walks the docs tree only (TRACKER §3(e)), so the root's own
    # .git is out of reach by scope. A repository nested under docs/ is not:
    # its store is protected by the `.git` prune and by nothing else.
    git init -q docs/nested
    local -a nested_empty=()
    local d
    while IFS= read -r d; do
        nested_empty+=("$d")
    done < <(find docs/nested/.git -type d -empty | sort)
    [ "${#nested_empty[@]}" -gt 0 ]
    mkdir -p docs/control-empty

    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ ! -d docs/control-empty ]        # positive control: the sweep ran
    for d in "${nested_empty[@]}"; do
        [ -d "$d" ]
    done
}

@test "preview mode names what it would remove and deletes nothing" {
    echo throwaway > docs/generated.tmp
    echo junk > .DS_Store

    run cleanup_temp_files preview
    [ "$status" -eq 0 ]
    # The contract of a preview is that it names the files.
    [[ "$output" == *"docs/generated.tmp"* ]]
    [[ "$output" == *".DS_Store"* ]]
    # And changes nothing.
    [ -f "docs/generated.tmp" ]
    [ -f ".DS_Store" ]
}

@test "the sweep refuses entirely when git cannot answer what is tracked" {
    # An unreadable index must mean "refuse to delete", not "nothing is
    # tracked" — the absent-input-read-as-a-value shape of §6.
    local nogit
    nogit="$(mk_scratch)"
    mkdir -p "$nogit/docs"
    echo throwaway > "$nogit/docs/generated.tmp"

    MANIFEST_CLI_PROJECT_ROOT="$nogit" run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ -f "$nogit/docs/generated.tmp" ]
    rm -rf "$nogit"
}

@test "a docs.folder pointing outside the repo is not swept" {
    # docs.folder is user-settable and gets no path validation at load, so it
    # can resolve outside the project root. Scoping the sweep to the docs tree
    # must not turn that config value into a steering wheel for rm -f.
    local outside="${SCRATCH}-outside"
    mkdir -p "$outside"
    echo "a file that is none of Manifest's business" > "$outside/precious.tmp"

    MANIFEST_CLI_DOCS_FOLDER="../$(basename "$outside")" run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ -f "$outside/precious.tmp" ]
    rm -rf "$outside"
}

@test "an escaping docs.folder does not disable the tree-wide sweep" {
    # Refusing the docs tree must not silently take the rest of the sweep with
    # it — otherwise the refusal is indistinguishable from a no-op.
    local outside="${SCRATCH}-outside2"
    mkdir -p "$outside"
    echo junk > .DS_Store

    MANIFEST_CLI_DOCS_FOLDER="../$(basename "$outside")" run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ ! -f ".DS_Store" ]
    rm -rf "$outside"
}

@test "main_cleanup runs the sweep with the same guards" {
    # The ship step calls main_cleanup, not cleanup_temp_files directly, so the
    # guards must hold through that path too.
    mkdir -p docs/zArchive
    echo "notes" > notes.bak
    git add notes.bak && git commit -q -m "tracked backup"
    echo throwaway > docs/generated.tmp
    echo internal > .git/objects/decoy.tmp

    run main_cleanup "1.0.0" "2026-08-23 12:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -f "docs/generated.tmp" ]      # positive control: the sweep ran
    [ -f "notes.bak" ]
    [ -f ".git/objects/decoy.tmp" ]
}

# ---------------------------------------------------------------------------
# TRACKER §3(e). The empty-directory sweep ran over the whole work tree on every
# ship and had no preview, so a deliberate `output/` or `logs/` placeholder
# vanished without a line in any plan. It now follows the file sweep's rule 3:
# it is scoped to the docs tree this module moves files out of, and it has a
# preview mode.
# ---------------------------------------------------------------------------

@test "§3(e): an empty directory outside the docs tree is left alone" {
    mkdir -p output logs/archive src/generated
    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ -d output ]
    [ -d logs/archive ]
    [ -d src/generated ]
}

@test "§3(e): POSITIVE CONTROL - an empty directory inside the docs tree is removed, and named" {
    mkdir -p docs/old-reports/2024
    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ ! -d docs/old-reports ]
    grep -q "docs/old-reports" <<<"$output"
}

@test "§3(e): preview names the directories it would remove and removes none" {
    mkdir -p docs/old-reports output
    run cleanup_empty_dirs preview
    [ "$status" -eq 0 ]
    grep -q "docs/old-reports" <<<"$output"
    refute grep -q "output" <<<"$output"
    [ -d docs/old-reports ]
    [ -d output ]
}

@test "§3(e): main_cleanup, the ship step, leaves a placeholder outside the docs tree alone" {
    mkdir -p docs/zArchive output docs/stale-empty
    echo keep > docs/zArchive/.keep
    run main_cleanup "1.0.0" "2026-08-23 12:00:00 UTC"
    [ "$status" -eq 0 ]
    [ -d output ]
    [ ! -d docs/stale-empty ]          # positive control: the sweep ran
}

@test "§3(e): a docs.folder pointing outside the repo: no empty directory out there is removed" {
    # Scoping the sweep to the docs tree makes it follow docs.folder, which is
    # user-settable and unvalidated at load - the same hazard the file sweep
    # closed. The value must not steer rmdir at a directory outside the root.
    local outside="${SCRATCH}-outside"
    mkdir -p "$outside/empty-child"
    MANIFEST_CLI_DOCS_FOLDER="../$(basename "$outside")" run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ -d "$outside/empty-child" ]
    rm -rf "$outside"
}

# --- found by the review of §3(e), each by running the first cut ---------------

@test "§3(e): the docs folder itself is never removed, even when it is empty" {
    [ -z "$(ls -A docs)" ]
    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ -d docs ]
}

@test "§3(e): preview and apply name the same directories, parents included" {
    mkdir -p docs/a/b/c docs/keep
    echo x > docs/keep/file.md
    run cleanup_empty_dirs preview
    [ "$status" -eq 0 ]
    local previewed
    previewed="$(grep -oE 'docs/a[a-z/]*/' <<<"$output" | sort -u)"
    [ "$previewed" = "$(printf 'docs/a/\ndocs/a/b/\ndocs/a/b/c/')" ]
    [ -d docs/a/b/c ]                  # preview removed nothing

    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    local removed
    removed="$(grep -oE 'docs/a[a-z/]*/' <<<"$output" | sort -u)"
    [ "$removed" = "$previewed" ]
    [ ! -d docs/a ]
    [ -d docs/keep ]
}

@test "§3(e): a bare repository kept under the docs tree still works after the sweep" {
    git init -q --bare docs/mirror.git
    mkdir -p docs/control-empty
    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ ! -d docs/control-empty ]        # positive control: the sweep ran
    [ -d docs/mirror.git/refs ]
    run git --git-dir docs/mirror.git rev-parse --git-dir
    [ "$status" -eq 0 ]
}

@test "§3(e): a docs.folder inside .git is not swept, set directly or through a symlink" {
    local -a before=()
    local d
    while IFS= read -r d; do before+=("$d"); done < <(find .git -type d -empty | sort)
    [ "${#before[@]}" -gt 0 ]

    MANIFEST_CLI_DOCS_FOLDER=".git/refs" run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    for d in "${before[@]}"; do [ -d "$d" ]; done

    rmdir docs && ln -s .git/refs docs
    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    for d in "${before[@]}"; do [ -d "$d" ]; done
}

@test "§3(e): with docs.folder set to the project root, no directory is swept" {
    mkdir -p output logs/archive
    MANIFEST_CLI_DOCS_FOLDER="." run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ -d output ]
    [ -d logs/archive ]
    grep -q "project root itself" <<<"$output"
}

@test "§3(e): nothing inside the archive is removed, and neither is the archive" {
    mkdir -p docs/zArchive/v45 docs/control-empty
    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ ! -d docs/control-empty ]        # positive control: the sweep ran
    [ -d docs/zArchive/v45 ]
    rmdir docs/zArchive/v45
    run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    [ -d docs/zArchive ]
}

# --- found by the second review pass ------------------------------------------

@test "§3(e): a docs.folder spelled .GIT/refs is not swept on a filesystem that folds case" {
    # On macOS `.GIT/refs` is `.git/refs`. On a case-sensitive filesystem the
    # path does not exist and there is nothing to sweep, so this asserts the
    # same thing on both: git's empty directories are all still there.
    local -a before=()
    local d
    while IFS= read -r d; do before+=("$d"); done < <(find .git -type d -empty | sort)
    [ "${#before[@]}" -gt 0 ]
    MANIFEST_CLI_DOCS_FOLDER=".GIT/refs" run cleanup_empty_dirs
    [ "$status" -eq 0 ]
    for d in "${before[@]}"; do [ -d "$d" ]; done
    # Held on every filesystem: the predicate itself folds case.
    run _manifest_cleanup_path_is_in_dot_git "/.GIT/refs"
    [ "$status" -eq 0 ]
    run _manifest_cleanup_path_is_in_dot_git "/docs/git-notes"
    [ "$status" -ne 0 ]
}

@test "§3(e): the preview names a directory the same run's file sweep is about to empty" {
    # The ship step deletes temporary files first and removes empty
    # directories second, so a directory holding only a .DS_Store goes.
    mkdir -p docs/assets docs/sub docs/plain-empty docs/kept
    : > docs/assets/.DS_Store
    echo x > docs/sub/draft.tmp
    echo real > docs/kept/page.md
    run cleanup_empty_dirs preview
    [ "$status" -eq 0 ]
    local previewed
    previewed="$(grep -oE 'docs/[a-z-]+/' <<<"$output" | sort -u)"
    [ "$previewed" = "$(printf 'docs/assets/\ndocs/plain-empty/\ndocs/sub/')" ]
    [ -f docs/assets/.DS_Store ]       # preview deleted nothing

    run main_cleanup "1.0.0" "2026-08-23 12:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -d docs/assets ]
    [ ! -d docs/sub ]
    [ ! -d docs/plain-empty ]
    [ -d docs/kept ]
}

@test "§3(e): a run with nothing to archive does not leave an empty archive folder behind" {
    [ ! -e docs/zArchive ]
    run main_cleanup "1.0.0" "2026-08-23 12:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -e docs/zArchive ]
}

# --- §3(f): the temporary-file sweep and the archive -------------------------
# The archive is a read-only memory that files enter by move only. The empty-
# directory sweep already kept it out; the file sweep did not. Reproduced
# 2026-12-21 through `manifest cleanup repo -y`: with docs.archive_folder under
# docs/, an untracked notes.bak in the archive was deleted, exit 0.

@test "§3(f): nothing in a docs archive under docs/ is swept, and the docs tree still is" {
    export MANIFEST_CLI_DOCS_ARCHIVE_FOLDER="docs/archive"
    mkdir -p docs/archive/v1
    echo keep > docs/archive/notes.bak
    echo keep > docs/archive/v1/draft.tmp
    : > docs/archive/.DS_Store
    echo throwaway > docs/ctl.bak
    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ ! -f docs/ctl.bak ]              # positive control: the scoped sweep ran
    [ -f docs/archive/notes.bak ]
    [ -f docs/archive/v1/draft.tmp ]
    [ -f docs/archive/.DS_Store ]
}

@test "§3(f): the preview and the list the directory sweep reads leave the archive out too" {
    export MANIFEST_CLI_DOCS_ARCHIVE_FOLDER="docs/archive"
    mkdir -p docs/archive
    echo keep > docs/archive/notes.bak
    echo throwaway > docs/ctl.bak
    run cleanup_temp_files preview
    [ "$status" -eq 0 ]
    [[ "$output" == *"docs/ctl.bak"* ]]
    [[ "$output" != *"archive/notes.bak"* ]]
    run cleanup_temp_files list0
    [ "$status" -eq 0 ]
    [[ "$output" == *"docs/ctl.bak"* ]]
    [[ "$output" != *"archive/notes.bak"* ]]
}

@test "§3(f): a docs/zArchive/ left in place by a custom archive keeps its files" {
    export MANIFEST_CLI_DOCS_ARCHIVE_FOLDER="docs/archive"
    mkdir -p docs/zArchive
    echo keep > docs/zArchive/notes.bak
    : > docs/zArchive/.DS_Store
    echo throwaway > docs/ctl.bak
    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ ! -f docs/ctl.bak ]
    [ -f docs/zArchive/notes.bak ]
    [ -f docs/zArchive/.DS_Store ]
}

@test "§3(f): retired files under the archive root keep their .DS_Store" {
    mkdir -p zArchive/scripts zArchive/docs
    : > zArchive/scripts/.DS_Store
    : > zArchive/docs/.DS_Store
    : > .DS_Store
    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ ! -f .DS_Store ]                 # positive control: the tree-wide sweep ran
    [ -f zArchive/scripts/.DS_Store ]
    [ -f zArchive/docs/.DS_Store ]
}

@test "§3(f): an archive root set to the project root does not switch the sweep off" {
    # With the root at ".", the documentation archive is ./docs, so the docs
    # tree is kept out as configured; the tree-wide half must still run.
    export MANIFEST_CLI_DOCUMENTATION_ARCHIVE_DIR="."
    : > .DS_Store
    : > src/.DS_Store
    run cleanup_temp_files
    [ "$status" -eq 0 ]
    [ ! -f .DS_Store ]
    [ ! -f src/.DS_Store ]
}
