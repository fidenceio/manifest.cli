#!/usr/bin/env bats
# §5.10 smoke tier (safety-contract suite)
# bats file_tags=smoke

# Pins the shared no-clobber contract for Manifest scaffold writers:
#   missing real file  → create the real file (no .manifest extension)
#   real file exists   → write/refresh <name>.manifest with latest Manifest defaults
#   never touch the real file once it exists
# Sole documented exception: a blank .gitignore (no text at all) may be filled
# once (ensure_gitignore_smart) — covered here, with the comments-only file that
# is NOT covered by it.

load 'helpers/setup'

setup() {
    load_modules
    SCRATCH="$(mk_scratch)"
    PROJ="$SCRATCH/proj"
    mkdir -p "$PROJ"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-init.sh"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

# --- shared helper -------------------------------------------------------------

_writer_marker() {
    printf 'MARKER_CONTENT\n' > "$1"
}

@test "no-clobber helper: missing dest creates the real file" {
    run write_scaffold_no_clobber "$PROJ/sample.txt" _writer_marker
    [ "$status" -eq 0 ]
    [ "$output" = "sample.txt" ]
    [ -f "$PROJ/sample.txt" ]
    [ ! -e "$PROJ/sample.txt.manifest" ]
    grep -qx 'MARKER_CONTENT' "$PROJ/sample.txt"
}

@test "no-clobber helper: existing dest is preserved and NOTHING is written beside it" {
    printf 'ORIGINAL\n' > "$PROJ/sample.txt"
    run write_scaffold_no_clobber "$PROJ/sample.txt" _writer_marker
    [ "$status" -eq 0 ]
    [ "$output" = "sample.txt:preserved" ]
    grep -qx 'ORIGINAL' "$PROJ/sample.txt"
    # The sidecar mechanism is gone — no second file may appear.
    [ ! -e "$PROJ/sample.txt.manifest" ]
}

@test "no-clobber helper: preserving adds no file to the directory at all" {
    printf 'ORIGINAL\n' > "$PROJ/sample.txt"
    local before after
    before="$(ls -A "$PROJ" | sort)"
    run write_scaffold_no_clobber "$PROJ/sample.txt" _writer_marker
    [ "$status" -eq 0 ]
    after="$(ls -A "$PROJ" | sort)"
    [ "$before" = "$after" ]
}

# --- ensure_required_files identity pins --------------------------------------

@test "no-clobber: VERSION/README/CHANGELOG are never overwritten" {
    printf '9.9.9\n' > "$PROJ/VERSION"
    printf '# mine readme\n' > "$PROJ/README.md"
    printf '# mine changelog\n' > "$PROJ/CHANGELOG.md"
    mkdir -p "$PROJ/docs"

    run ensure_required_files "$PROJ"
    [ "$status" -eq 0 ]
    grep -qx '9.9.9' "$PROJ/VERSION"
    grep -q 'mine readme' "$PROJ/README.md"
    grep -q 'mine changelog' "$PROJ/CHANGELOG.md"
    # These single-source files do not get .manifest sidecars.
    [ ! -e "$PROJ/VERSION.manifest" ]
    [ ! -e "$PROJ/README.md.manifest" ]
    [ ! -e "$PROJ/CHANGELOG.md.manifest" ]
}

@test "no-clobber: non-empty .gitignore is preserved with no sidecar" {
    printf 'node_modules/\n' > "$PROJ/.gitignore"
    run ensure_gitignore_smart "$PROJ"
    [ "$status" -eq 0 ]
    grep -qx '.gitignore:preserved' <<<"$output"
    grep -qx 'node_modules/' "$PROJ/.gitignore"
    refute grep -q 'Manifest CLI' "$PROJ/.gitignore"
    [ ! -e "$PROJ/.gitignore.manifest" ]
}

@test "no-clobber: missing advised rules are reported, not written to a file" {
    printf 'node_modules/\n' > "$PROJ/.gitignore"
    run manifest_gitignore_missing_rules "$PROJ/.gitignore"
    [ "$status" -eq 0 ]
    # A minimal .gitignore lacks most advice — the agent rules among them.
    grep -qx '.claude/\*' <<<"$output"
    # A rule it DOES carry is not reported as missing.
    refute grep -qx 'node_modules/' <<<"$output"
    [ ! -e "$PROJ/.gitignore.manifest" ]
}

@test "no-clobber: a .gitignore carrying every advised rule reports nothing missing" {
    create_default_gitignore "$PROJ/.gitignore"
    run manifest_gitignore_missing_rules "$PROJ/.gitignore"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "no-clobber exception: a blank .gitignore (no text at all) may be filled once" {
    # Zero bytes, and whitespace only: nothing a person wrote, so nothing lost.
    local shape
    for shape in '' '\n\n' '  \n\t\n'; do
        printf "$shape" > "$PROJ/.gitignore"
        run ensure_gitignore_smart "$PROJ"
        [ "$status" -eq 0 ]
        grep -qx '.gitignore:empty-overwrite' <<<"$output"
        grep -q 'Manifest CLI' "$PROJ/.gitignore"
        [ ! -e "$PROJ/.gitignore.manifest" ]
    done
}

# TRACKER §3(b). A .gitignore that holds comments and no rule is text somebody
# wrote - the documented placeholder is the case that was reported - and the
# default (report) mode promises the ship and fleet callers that it writes
# nothing. It used to be counted as "empty" and replaced with ~200 lines.
@test "no-clobber: a comments-only .gitignore is left byte-identical in report mode" {
    printf '# intentionally empty - we use .git/info/exclude\n\n' > "$PROJ/.gitignore"
    local before
    before="$(sha256_of "$PROJ/.gitignore")"
    run ensure_gitignore_smart "$PROJ"
    [ "$status" -eq 0 ]
    grep -qx '.gitignore:preserved' <<<"$output"
    refute grep -q 'empty-overwrite' <<<"$output"
    [ "$(sha256_of "$PROJ/.gitignore")" = "$before" ]
}

@test "no-clobber: the ship-time scaffold check leaves a comments-only .gitignore byte-identical" {
    # ensure_required_files is what `manifest ship` reaches; it passes no mode,
    # so this is the default the contract is about.
    printf '1.0.0\n' > "$PROJ/VERSION"
    printf '# intentionally empty - we use .git/info/exclude\n' > "$PROJ/.gitignore"
    local before
    before="$(sha256_of "$PROJ/.gitignore")"
    run ensure_required_files "$PROJ"
    [ "$status" -eq 0 ]
    [ "$(sha256_of "$PROJ/.gitignore")" = "$before" ]
    # The warning a fill prints. (This line once named the pre-fix wording,
    # which no longer exists anywhere and so could not fail.)
    refute grep -q 'filled with Manifest defaults' <<<"$output"
}

@test "no-clobber: a .gitignore in a legacy 8-bit encoding is text, not a blank file" {
    # A CP1251 rule: every non-whitespace byte is invalid UTF-8. In a UTF-8
    # locale grep's character class does not match such a byte, so the file
    # read as blank and was replaced. Found in review, on macOS.
    printf '\342\360\345\354\345\355\355\373\345\n' > "$PROJ/.gitignore"
    local before
    before="$(sha256_of "$PROJ/.gitignore")"
    LC_ALL=en_US.UTF-8 run manifest_file_is_blank "$PROJ/.gitignore"
    [ "$status" -ne 0 ]
    LC_ALL=en_US.UTF-8 run ensure_gitignore_smart "$PROJ"
    [ "$status" -eq 0 ]
    grep -qx '.gitignore:preserved' <<<"$output"
    [ "$(sha256_of "$PROJ/.gitignore")" = "$before" ]
}

@test "no-clobber: a file grep cannot read is never judged blank" {
    # Blank means grep ran and found nothing. A grep that fails exits 2, and a
    # bare `! grep -q` would call that blank and let the file be replaced.
    # Stubbed so the test holds for root too, where every file is readable.
    : > "$PROJ/.gitignore"
    run manifest_file_is_blank "$PROJ/.gitignore"
    [ "$status" -eq 0 ]                # positive control: a truly blank file
    grep() { return 2; }
    run manifest_file_is_blank "$PROJ/.gitignore"
    unset -f grep
    [ "$status" -ne 0 ]
}

@test "no-clobber: upgrade mode appends beneath a comments-only .gitignore and keeps every line of it" {
    printf '# intentionally empty - we use .git/info/exclude\n# second line\n' > "$PROJ/.gitignore"
    run ensure_gitignore_smart "$PROJ" upgrade
    [ "$status" -eq 0 ]
    grep -qE '^\.gitignore:upgraded:[0-9]+$' <<<"$output"
    # The original text is still the head of the file, in order.
    [ "$(head -n 2 "$PROJ/.gitignore")" = "$(printf '# intentionally empty - we use .git/info/exclude\n# second line')" ]
    # Presence control: rules really were appended.
    grep -q 'Added by Manifest' "$PROJ/.gitignore"
}

@test "no-clobber: dry-run --force never claims scaffold overwrite" {
    printf '1.0.0\n' > "$PROJ/VERSION"
    printf '# r\n' > "$PROJ/README.md"
    printf '# c\n' > "$PROJ/CHANGELOG.md"
    printf 'x\n' > "$PROJ/.gitignore"
    mkdir -p "$PROJ/docs" "$PROJ/scripts"
    printf '#!/bin/sh\n' > "$PROJ/scripts/run-tests.sh"
    printf 'mine\n' > "$PROJ/.env.example"
    printf 'User-agent: *\nDisallow: /\n' > "$PROJ/robots.txt"
    printf 'Allow: none\n' > "$PROJ/ai.txt"
    touch "$PROJ/manifest.config.local.yaml"

    cd "$PROJ"
    export MANIFEST_CLI_PROJECT_ROOT="$PROJ"
    run manifest_init_repo --dry-run --force
    [ "$status" -eq 0 ]
    refute grep -q 'would overwrite: VERSION' <<<"$output"
    refute grep -q 'would overwrite: README.md' <<<"$output"
    refute grep -q 'would overwrite: CHANGELOG.md' <<<"$output"
    refute grep -q 'would overwrite: .gitignore' <<<"$output"
    refute grep -q 'would overwrite: robots.txt' <<<"$output"
    grep -q 'would recreate:  manifest.config.local.yaml' <<<"$output"
}
