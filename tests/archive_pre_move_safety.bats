#!/usr/bin/env bats

load 'helpers/setup'

setup() {
    load_modules "core/manifest-config.sh" "docs/manifest-documentation.sh" "docs/manifest-cleanup-docs.sh"
    set_default_configuration
    SCRATCH="$(mk_scratch)"
    cd "$SCRATCH"
    git init -q
    git config user.email "test@example.com"
    git config user.name "Test"
    mkdir -p docs zArchive/docs
    echo "46.12.2" > VERSION
    git add VERSION && git commit -q -m "init repo"
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH"
    export MANIFEST_CLI_PROJECT_ROOT
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

# Phase A only archives point-in-time audit artifacts now —
# SECURITY_ANALYSIS_REPORT_v* — since per-version RELEASE/CHANGELOG files
# are no longer generated. The safety check still applies to anything
# the sweep does pick up.
seed_audit_file() {
    local version="$1"
    local content="${2:-Initial}"
    local file="docs/SECURITY_ANALYSIS_REPORT_v${version}.md"
    echo "# Security audit v${version}" > "$file"
    echo "$content" >> "$file"
}

@test "archive sweep moves clean (committed) audit files" {
    seed_audit_file "46.0.0" "real content"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md && git commit -q -m "seed"

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -f "docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md" ]
    [ -f "zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md" ]
}

@test "archive sweep moves an audit file stamped with a revision version" {
    # The report filename interpolates the live VERSION verbatim, so a repo that
    # has shipped a revision generates SECURITY_ANALYSIS_REPORT_v<X.Y.Z.R>.md.
    # While the archivable pattern required exactly three segments those reports
    # matched nothing and accumulated in docs/ forever.
    seed_audit_file "46.0.0.3" "real content"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.3.md && git commit -q -m "seed"

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -f "docs/SECURITY_ANALYSIS_REPORT_v46.0.0.3.md" ]
    [ -f "zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.3.md" ]
}

@test "archive sweep aborts on uncommitted edit to a sweepable file" {
    seed_audit_file "46.0.0" "original"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md && git commit -q -m "seed"
    echo "hand edit" >> docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 1 ]
    grep -q "Refusing to archive SECURITY_ANALYSIS_REPORT_v46.0.0.md" <<<"$output"
    grep -q "uncommitted changes" <<<"$output"
    grep -q "MANIFEST_CLI_DOCS_ARCHIVE_FORCE=1" <<<"$output"
    [ -f "docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md" ]
    [ ! -f "zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md" ]
}

@test "archive sweep aborts on untracked sweepable file" {
    seed_audit_file "46.0.0"

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 1 ]
    grep -q "Refusing to archive SECURITY_ANALYSIS_REPORT_v46.0.0.md" <<<"$output"
    [ -f "docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md" ]
}

@test "MANIFEST_CLI_DOCS_ARCHIVE_FORCE=1 bypasses dirty-file abort" {
    seed_audit_file "46.0.0" "original"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md && git commit -q -m "seed"
    echo "hand edit" >> docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md

    MANIFEST_CLI_DOCS_ARCHIVE_FORCE=1 run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -f "docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md" ]
    [ -f "zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md" ]
}

@test "non-sweepable filenames in active docs are left alone" {
    # RELEASE/CHANGELOG per-version files are no longer generated; if a
    # straggler exists, the sweep should NOT pick it up.
    echo "stray" > docs/RELEASE_v46.0.0.md
    git add docs/RELEASE_v46.0.0.md && git commit -q -m "seed stray"

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ -f "docs/RELEASE_v46.0.0.md" ]
    [ ! -f "zArchive/docs/RELEASE_v46.0.0.md" ]
}

# TRACKER §3(f). The module states that zArchive/docs/ is a read-only memory:
# files enter by move only and nothing inside it is modified. The move had no
# test for a name already there, so a second report with the same name (the
# stamp is optional in the archivable pattern, so the names can repeat) replaced
# the archived one.
@test "§3(f): an archived report is never overwritten by a second report of the same name" {
    seed_audit_file "46.0.0" "the NEW report"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md && git commit -q -m "seed"
    printf '# Security audit v46.0.0\nthe ARCHIVED report\n' > zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md
    local archived_before
    archived_before="$(sha256_of zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md)"

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    # The archive copy is byte-identical, and the new report was not lost: it
    # is still where it was.
    [ "$(sha256_of zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md)" = "$archived_before" ]
    grep -q "the NEW report" docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md
    # The run says which file it left and why.
    grep -q "SECURITY_ANALYSIS_REPORT_v46.0.0.md" <<<"$output"
    grep -q "already" <<<"$output"
    # Nothing was moved, so the move log records no move for it.
    refute grep -q "SECURITY_ANALYSIS_REPORT_v46.0.0.md" zArchive/docs/.archive-log.md
}

@test "§3(f): positive control - beside a refused name, a report with a free name is still archived and logged" {
    seed_audit_file "46.0.0" "the NEW report"
    seed_audit_file "46.1.0" "another report"
    git add docs && git commit -q -m "seed"
    printf 'the ARCHIVED report\n' > zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -f "docs/SECURITY_ANALYSIS_REPORT_v46.1.0.md" ]
    [ -f "zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.1.0.md" ]
    grep -q "SECURITY_ANALYSIS_REPORT_v46.1.0.md" zArchive/docs/.archive-log.md
    [ "$(cat zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md)" = "the ARCHIVED report" ]
}

@test "§3(f): a dangling symlink at the archive name is left alone, and the report stays in docs/" {
    # `-e` is false for a dangling link, so the destination test needs `-L` too:
    # without it `mv` replaces the link.
    seed_audit_file "46.0.0" "the NEW report"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md && git commit -q -m "seed"
    ln -s /nonexistent/elsewhere.md zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ -L zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md ]
    [ "$(readlink zArchive/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md)" = "/nonexistent/elsewhere.md" ]
    grep -q "the NEW report" docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md
}

# TRACKER §3: the same escape on the release sweep. With zArchive a symlink to a
# folder outside the project, `mkdir -p` and `mv` put the report at the link
# target: it left the repository, and the move log was written there too. The
# report now stays in docs/ and the run says why; the ship is not failed.
@test "§3: an archive root linked outside the project receives nothing, and the report stays in docs/" {
    local outside
    outside="$(mk_scratch)"
    rmdir zArchive/docs zArchive
    ln -s "$outside" zArchive
    seed_audit_file "46.0.0" "real content"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md && git commit -q -m "seed"

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ -f docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md ]
    [ -z "$(ls -A "$outside")" ]
    grep -q "outside the project" <<<"$output"

    # A configured archive folder that climbs out with .. is the same escape.
    rm zArchive
    MANIFEST_CLI_DOCS_ARCHIVE_FOLDER="../$(basename "$outside")/docs" run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ -f docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md ]
    [ -z "$(ls -A "$outside")" ]
    grep -q "outside the project" <<<"$output"

    # The same, with the climb inside a part that does not exist yet, which no
    # resolved prefix can vouch for.
    MANIFEST_CLI_DOCS_ARCHIVE_FOLDER="new/../../$(basename "$outside")/docs" run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ -f docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md ]
    [ -z "$(ls -A "$outside")" ]
    grep -q "cannot be shown to stay inside the project" <<<"$output"
}

@test "§3: positive control - an archive root linked inside the project still receives the report" {
    rmdir zArchive/docs zArchive
    mkdir -p store/docs
    ln -s store zArchive
    seed_audit_file "46.0.0" "real content"
    git add docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md && git commit -q -m "seed"

    run main_cleanup "46.12.2" "2026-05-05 22:00:00 UTC"
    [ "$status" -eq 0 ]
    [ ! -f docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md ]
    [ -f store/docs/SECURITY_ANALYSIS_REPORT_v46.0.0.md ]
}
