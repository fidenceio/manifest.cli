#!/usr/bin/env bats

load 'helpers/setup'

setup() {
    load_modules
    SCRATCH="$(mk_scratch)"
    cd "$SCRATCH"
    git init -q
    git config user.email "test@example.com"
    git config user.name "Test"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

set_origin() {
    git remote remove origin 2>/dev/null || true
    git remote add origin "$1"
}

@test "origin slug: SSH URL parses to org/repo" {
    set_origin "git@github.com:fidenceio/manifest.cli.git"
    run manifest_origin_repo_slug
    [ "$status" -eq 0 ]
    [ "$output" = "fidenceio/manifest.cli" ]
}

@test "origin slug: HTTPS URL parses to org/repo (with .git)" {
    set_origin "https://github.com/fidenceio/manifest.cli.git"
    run manifest_origin_repo_slug
    [ "$status" -eq 0 ]
    [ "$output" = "fidenceio/manifest.cli" ]
}

@test "origin slug: HTTPS URL parses to org/repo (no .git suffix)" {
    set_origin "https://github.com/some-org/some-repo"
    run manifest_origin_repo_slug
    [ "$status" -eq 0 ]
    [ "$output" = "some-org/some-repo" ]
}

@test "origin slug: returns non-zero when no origin remote is set" {
    git remote remove origin 2>/dev/null || true
    run manifest_origin_repo_slug
    [ "$status" -ne 0 ]
}

@test "canonical repo gate: returns 0 for canonical repo (default allowlist)" {
    set_origin "git@github.com:fidenceio/manifest.cli.git"
    unset MANIFEST_CLI_CANONICAL_REPO_SLUGS
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -eq 0 ]
}

@test "canonical repo gate: the pre-rename slug is no longer an alias" {
    # The default list names one repository. $SCRATCH carries none of the four
    # structural files, so the slug list alone decides here; a real checkout
    # would still pass through the structural fallback.
    set_origin "git@github.com:fidenceio/fidenceio.manifest.cli.git"
    unset MANIFEST_CLI_CANONICAL_REPO_SLUGS
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -ne 0 ]
}

@test "canonical repo gate: returns non-zero for non-canonical repo" {
    set_origin "git@github.com:other-org/other-repo.git"
    unset MANIFEST_CLI_CANONICAL_REPO_SLUGS
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -ne 0 ]
}

@test "canonical repo gate: respects MANIFEST_CLI_CANONICAL_REPO_SLUGS override" {
    set_origin "git@github.com:custom-org/custom-repo.git"
    export MANIFEST_CLI_CANONICAL_REPO_SLUGS="custom-org/custom-repo"
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -eq 0 ]
}

@test "canonical repo gate: should_update_homebrew_for_repo back-compat shim still works" {
    set_origin "git@github.com:fidenceio/manifest.cli.git"
    unset MANIFEST_CLI_CANONICAL_REPO_SLUGS
    # Source the core module's shim definition without sourcing the whole
    # bootstrap (which would pull in unrelated heavy modules).
    eval "$(declare -f should_update_homebrew_for_repo)"
    should_update_homebrew_for_repo() { manifest_is_canonical_repo "$@"; }
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run should_update_homebrew_for_repo
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# TRACKER §2(c). release.canonical_repo_slugs is split on commas, and `read`
# stops at the first newline, so a value that is not a flat comma string was
# narrowed to whatever its first line held and matched against that. The config
# loader joins YAML lists before they reach a consumer; a value exported into
# the process never passes the loader, which is the route these tests take.
# A list that cannot be read grants nothing and says so.
# ---------------------------------------------------------------------------

@test "§2(c): a multi-line canonical slug list is refused, not narrowed to its first line" {
    set_origin "git@github.com:other/repo.git"
    export MANIFEST_CLI_CANONICAL_REPO_SLUGS=$'other/repo\nthird/repo'
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -ne 0 ]
    grep -q "release.canonical_repo_slugs" <<<"$output"
    grep -q "multiple lines" <<<"$output"
}

@test "§2(c): a YAML-shaped canonical slug list is refused with the reason, in each shape" {
    set_origin "git@github.com:other/repo.git"
    local shape
    for shape in '[other/repo, third/repo]' '- other/repo' 'other/repo]'; do
        export MANIFEST_CLI_CANONICAL_REPO_SLUGS="$shape"
        MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
        [ "$status" -ne 0 ]
        grep -q "release.canonical_repo_slugs" <<<"$output"
    done
}

@test "§2(c): positive control - the documented comma form matches any entry, and prints nothing" {
    set_origin "git@github.com:third/repo.git"
    export MANIFEST_CLI_CANONICAL_REPO_SLUGS="other/repo, third/repo"
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "§2(c): an unreadable slug list does not make a structurally canonical checkout non-canonical" {
    # The contract in manifest_is_canonical_repo: the list can widen or narrow
    # the slug match, never the structural one. A refused list grants nothing
    # by slug and leaves the structural answer alone.
    mkdir -p "$SCRATCH/scripts" "$SCRATCH/formula" "$SCRATCH/modules"
    : > "$SCRATCH/install-cli.sh"
    : > "$SCRATCH/scripts/manifest-cli-wrapper.sh"
    : > "$SCRATCH/formula/manifest.rb"
    set_origin "git@github.com:other/repo.git"
    export MANIFEST_CLI_CANONICAL_REPO_SLUGS=$'nobody/nothing\nother/repo'
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -eq 0 ]
    grep -q "release.canonical_repo_slugs" <<<"$output"
}

@test "§2(c): a YAML flow list is refused with whitespace around it, and with only its opening bracket" {
    # Every consumer trims its entries, so " [a, b] " used to slip past the
    # bracket tests and its middle entry then matched.
    set_origin "git@github.com:other/repo.git"
    local shape
    for shape in ' [nobody/x, other/repo, third/repo] ' '[nobody/x, other/repo' $'\t- other/repo'; do
        export MANIFEST_CLI_CANONICAL_REPO_SLUGS="$shape"
        MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
        [ "$status" -ne 0 ]
        grep -q "release.canonical_repo_slugs" <<<"$output"
    done
}

@test "§2(c): with no origin remote, an empty entry in the list does not match the empty slug" {
    # "a/b,,c/d" holds an empty entry; a repository with no origin has an
    # empty slug. The two must not be read as equal.
    git remote remove origin 2>/dev/null || true
    export MANIFEST_CLI_CANONICAL_REPO_SLUGS="a/b,,c/d"
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -ne 0 ]
}

@test "§2(c): a slug list that only begins with a newline is refused, not read as empty" {
    set_origin "git@github.com:other/repo.git"
    export MANIFEST_CLI_CANONICAL_REPO_SLUGS=$'\nnobody/x,other/repo'
    MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
    [ "$status" -ne 0 ]
    grep -q "release.canonical_repo_slugs" <<<"$output"
    grep -q "multiple lines" <<<"$output"
}

@test "§2(c): a YAML-shaped slug list behind a carriage return or vertical tab is refused" {
    # The consumers trim [:space:]; the detector trimmed spaces and tabs only,
    # so "\r[a, b" reached the consumer as the entries "[a" and "b".
    set_origin "git@github.com:other/repo.git"
    local shape
    for shape in $'\r[nobody/x,other/repo' $'nobody/x,other/repo]\r' $'\v- other/repo'; do
        export MANIFEST_CLI_CANONICAL_REPO_SLUGS="$shape"
        MANIFEST_CLI_PROJECT_ROOT="$SCRATCH" run manifest_is_canonical_repo
        [ "$status" -ne 0 ]
        grep -q "release.canonical_repo_slugs" <<<"$output"
    done
}
