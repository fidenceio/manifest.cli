#!/usr/bin/env bats
# One archive root (TRACKER §142): an existing docs/zArchive/ moves into
# zArchive/docs/, keeping history; a second run changes nothing; a name that
# already exists is never overwritten; a custom docs.archive_folder is kept.

load 'helpers/setup'

setup() {
    load_modules "core/manifest-config.sh" "docs/manifest-cleanup-docs.sh"
    SCRATCH="$(mk_scratch)"
    export MANIFEST_CLI_PROJECT_ROOT="$SCRATCH"
    unset MANIFEST_CLI_DOCS_ARCHIVE_FOLDER MANIFEST_CLI_DOCUMENTATION_ARCHIVE_DIR
    cd "$SCRATCH"
    git init -q .
    git config user.email t@example.com
    git config user.name T
    mkdir -p docs/zArchive/v1
    echo "old report" > docs/zArchive/OLD.md
    echo "old v1 note" > docs/zArchive/v1/NOTE.md
    git add -A
    git commit -q -m "archive"
    echo "untracked" > docs/zArchive/LOCAL.md
}

teardown() {
    cd /tmp || true
    rm -rf "$SCRATCH"
}

@test "archive migrate: docs/zArchive moves to zArchive/docs, tracked entries keep their history" {
    run manifest_docs_archive_migrate "$SCRATCH" apply
    [ "$status" -eq 0 ]
    [ ! -e docs/zArchive ]
    [ -f zArchive/docs/OLD.md ]
    [ -f zArchive/docs/v1/NOTE.md ]
    [ -f zArchive/docs/LOCAL.md ]
    git commit -q -m "move"
    # git follows the move: the file's history reaches the original commit.
    [ "$(git log --follow --format=%s -- zArchive/docs/OLD.md | tail -1)" = "archive" ]
}

@test "archive migrate: a second run changes nothing" {
    manifest_docs_archive_migrate "$SCRATCH" apply >/dev/null
    local before
    before="$(git status --porcelain; find zArchive | sort)"
    run manifest_docs_archive_migrate "$SCRATCH" apply
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(git status --porcelain; find zArchive | sort)" = "$before" ]
}

@test "archive migrate: a name already in zArchive/docs is never overwritten" {
    mkdir -p zArchive/docs
    echo "already archived" > zArchive/docs/OLD.md
    run manifest_docs_archive_migrate "$SCRATCH" apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"kept: docs/zArchive/OLD.md"* ]]
    [ "$(cat zArchive/docs/OLD.md)" = "already archived" ]
    [ "$(cat docs/zArchive/OLD.md)" = "old report" ]
    # Everything else still moved.
    [ -f zArchive/docs/v1/NOTE.md ]
}

@test "archive migrate: a custom docs.archive_folder is left alone" {
    export MANIFEST_CLI_DOCS_ARCHIVE_FOLDER="history/docs"
    run manifest_docs_archive_migrate "$SCRATCH" apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"left in place"* ]]
    [ -f docs/zArchive/OLD.md ]
    [ ! -e zArchive ]
}

@test "archive migrate: the old default written by the installer still means zArchive/docs" {
    export MANIFEST_CLI_DOCS_ARCHIVE_FOLDER="docs/zArchive"
    [ "$(manifest_docs_archive_folder_rel)" = "zArchive/docs" ]
    run manifest_docs_archive_migrate "$SCRATCH" apply
    [ "$status" -eq 0 ]
    [ -f zArchive/docs/OLD.md ]
}
