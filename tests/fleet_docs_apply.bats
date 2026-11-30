#!/usr/bin/env bats

# APPLY coverage for `manifest docs fleet` (fleet_docs_run) and the
# `docs fleet status` report (fleet_docs_status).
#
# fleet_dry_run.bats proves the preview writes nothing. This file proves the
# apply: with strategy "both", `docs fleet -y` writes the fleet-root docs
# (docs/INDEX.md + root CHANGELOG.md) AND per-service docs (each member's
# CHANGELOG.md + docs/INDEX.md); --fleet-only restricts the writes to the
# fleet root. The status subcommand reports the resolved configuration.
#
# Offline discipline: get_time_timestamp is pointed at a closed localhost
# port with a 1s timeout, so it fails fast and falls back to system time —
# no network egress, no multi-second stalls.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    export SCRATCH
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/work"
    export HOME
    export MANIFEST_CLI_GIT_DEFAULT_BRANCH="main"
    # Trusted-timestamp lookups must not leave the machine: one server, on a
    # closed localhost port, 1s cap → immediate refusal → system-time fallback.
    export MANIFEST_CLI_TIME_SERVER1="https://127.0.0.1:9/"
    export MANIFEST_CLI_TIME_TIMEOUT=1
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
    unset MANIFEST_CLI_TIME_SERVER1 MANIFEST_CLI_TIME_TIMEOUT
}

run_manifest() {
    cd "$SCRATCH/work"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" "$@"
}

# A member repo with VERSION + an initial commit on main.
mk_member_repo() {
    local repo="$1" version="${2:-1.2.3}"
    mkdir -p "$repo"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email t@e.com
    git -C "$repo" config user.name t
    echo "$version" > "$repo/VERSION"
    git -C "$repo" add -A
    git -C "$repo" commit -qm init
}

# One-member fleet with docs strategy "both" (fleet-root + per-service).
write_docs_fleet() {
    git -C "$SCRATCH/work" init -q -b main
    mk_member_repo "$SCRATCH/work/svc" "1.2.3"
    cat > "$SCRATCH/work/manifest.fleet.config.yaml" <<'YAML'
fleet:
  name: "test-fleet"
  versioning: "none"
docs:
  strategy: "both"
  fleet_root:
    folder: "docs"
  per_service:
    folder: "docs"
YAML
    printf 'true\tsvc\t./svc\ttrue\t\tmain\n' > "$SCRATCH/work/manifest.fleet.tsv"
}

@test "docs fleet -y (strategy both) writes fleet-root AND per-service docs" {
    write_docs_fleet

    run_manifest docs fleet -y

    [ "$status" -eq 0 ]
    [[ "$output" == *"Applying because -y/--yes was provided."* ]]
    [[ "$output" == *"Generating fleet-root documentation..."* ]]
    [[ "$output" == *"Generating per-service documentation..."* ]]
    [[ "$output" == *"svc: docs generated (v1.2.3)"* ]]

    # Fleet-root writes: the fleet docs index lists the member and its version.
    [ -f "$SCRATCH/work/docs/INDEX.md" ]
    grep -q '^# Fleet Documentation Index$' "$SCRATCH/work/docs/INDEX.md"
    grep -q '\*\*Fleet:\*\* test-fleet' "$SCRATCH/work/docs/INDEX.md"
    grep -q '| svc | v1.2.3 |' "$SCRATCH/work/docs/INDEX.md"
    # Fleet-root CHANGELOG.md is created with the service summary table.
    [ -f "$SCRATCH/work/CHANGELOG.md" ]
    grep -q '^# Changelog$' "$SCRATCH/work/CHANGELOG.md"
    grep -q '### Service Summary' "$SCRATCH/work/CHANGELOG.md"
    grep -q '| svc | v1.2.3 | patch |' "$SCRATCH/work/CHANGELOG.md"

    # Per-service writes: the member gets its own CHANGELOG entry + docs index.
    [ -f "$SCRATCH/work/svc/CHANGELOG.md" ]
    grep -q '^# Changelog$' "$SCRATCH/work/svc/CHANGELOG.md"
    grep -q '^## \[1.2.3\] - ' "$SCRATCH/work/svc/CHANGELOG.md"
    [ -f "$SCRATCH/work/svc/docs/INDEX.md" ]
}

@test "docs fleet -y --fleet-only writes fleet-root docs and skips members" {
    write_docs_fleet

    run_manifest docs fleet -y --fleet-only

    [ "$status" -eq 0 ]
    [[ "$output" == *"Generating fleet-root documentation..."* ]]
    [[ "$output" != *"Generating per-service documentation..."* ]]

    [ -f "$SCRATCH/work/docs/INDEX.md" ]
    [ -f "$SCRATCH/work/CHANGELOG.md" ]
    # The member was not touched.
    [ ! -f "$SCRATCH/work/svc/CHANGELOG.md" ]
    [ ! -d "$SCRATCH/work/svc/docs" ]
}

@test "docs fleet status reports strategy, folders, and per-service targets" {
    write_docs_fleet

    run_manifest docs fleet status

    [ "$status" -eq 0 ]
    [[ "$output" == *"Fleet Docs Configuration"* ]]
    [[ "$output" == *"Strategy: both"* ]]
    [[ "$output" == *"Fleet-Root Docs:  ENABLED"* ]]
    [[ "$output" == *"Folder:"*"/docs/"* ]]
    [[ "$output" == *"Per-Service Docs: ENABLED"* ]]
    [[ "$output" == *"Folder Name:    docs/"* ]]
    # The member is listed with its resolved version and docs target.
    [[ "$output" == *"- svc (v1.2.3):"*"/svc/docs/"* ]]
    [[ "$output" == *"Document Types:"* ]]
    # status is read-only: nothing was generated.
    [ ! -d "$SCRATCH/work/docs" ]
    [ ! -f "$SCRATCH/work/CHANGELOG.md" ]
}

# --- a fleet-root docs run says what it did, and only that (TRACKER §134(c)) ----
#
# The run used to print "The docs site and Pages workflow are committed" for
# files that no commit of the root would ever hold, and — with an origin and an
# authenticated gh — would switch GitHub Pages on for a workflow that stayed on
# one disk.

# write_docs_fleet with extra lines under `fleet:` ($1) and under `docs:` ($2).
write_docs_fleet_with() {
    git -C "$SCRATCH/work" init -q -b main
    mk_member_repo "$SCRATCH/work/svc" "1.2.3"
    {
        printf 'fleet:\n  name: "test-fleet"\n  versioning: "none"\n'
        printf '%b' "$1"
        printf 'docs:\n  strategy: "fleet-root"\n  fleet_root:\n    folder: "docs"\n'
        printf '%b' "$2"
    } > "$SCRATCH/work/manifest.fleet.config.yaml"
    printf 'true\tsvc\t./svc\ttrue\t\tmain\n' > "$SCRATCH/work/manifest.fleet.tsv"
}

# A gh that records its calls and fails, first on PATH.
stub_gh() {
    mkdir -p "$SCRATCH/bin"
    printf '#!/bin/sh\necho "$*" >> "%s/gh.log"\nexit 1\n' "$SCRATCH" > "$SCRATCH/bin/gh"
    chmod +x "$SCRATCH/bin/gh"
    PATH="$SCRATCH/bin:$PATH"
    export PATH
}

@test "no docs writer says its files are committed: the claim is gone from the source" {
    # All three sites, not only the one a root reaches. The sentence was early
    # in a member repo as well: it printed while the member's new files were
    # still untracked.
    run grep -rn "are committed and will publish" "$TEST_REPO_ROOT/modules"
    [ "$status" -ne 0 ]
    # POSITIVE CONTROL: the replacement wording is there, at all three sites.
    run grep -c "Pages workflow were written" "$TEST_REPO_ROOT/modules/docs/manifest-documentation.sh"
    [ "$output" -eq 3 ]
}

@test "docs fleet at a root lists what it wrote and that the root does not carry it" {
    write_docs_fleet_with "" ""
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"Fleet-root documentation at"* ]]
    [[ "$output" == *"CHANGELOG.md — NOT carried: set fleet.carry_docs: true"* ]]
    [[ "$output" == *"docs/INDEX.md — NOT carried: set fleet.carry_docs: true"* ]]
    [[ "$output" == *"2 of these are in no commit of this root."* ]]
    [[ "$output" != *"committed"* ]]
}

@test "CONTROL: with fleet.carry_docs on, the same run reports its files as carried" {
    write_docs_fleet_with "  carry_docs: true\n" ""
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"CHANGELOG.md — carried by this root"* ]]
    [[ "$output" == *"docs/INDEX.md — carried by this root"* ]]
    [[ "$output" != *"NOT carried"* ]]
}

@test "D3: at a fleet root the docs site and Pages workflow are not written unless the root asks" {
    write_docs_fleet_with "" ""
    run_manifest docs fleet --dry-run
    [[ "$output" == *"Would skip:    the docs site and Pages workflow"* ]]
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    # POSITIVE CONTROL: the run did write the documents.
    [ -f "$SCRATCH/work/docs/INDEX.md" ]
    [ ! -e "$SCRATCH/work/docs-site" ]
    [ ! -e "$SCRATCH/work/.github" ]
}

@test "D3 CONTROL: docs.generate.site: true in the root's config writes them" {
    write_docs_fleet_with "" "  generate:\n    site: true\n"
    run_manifest docs fleet --dry-run
    [[ "$output" == *"Would write:   the docs site and its Pages workflow"* ]]
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    [ -f "$SCRATCH/work/docs-site/index.md" ]
    [ -f "$SCRATCH/work/.github/workflows/manifest-docs-pages.yml" ]
    [[ "$output" == *".github/workflows/manifest-docs-pages.yml — NOT carried: set fleet.carry_docs: true"* ]]
}

@test "D3 does not reach members: in ONE run the root gets no site and the member still gets its own" {
    # Strategy `both`, so the root arm runs first and the member arm after it in
    # the same process. Under `per-service` the root code never runs, and a
    # root setting that leaked into the member arm would not be seen — which is
    # how the first version of this test stayed green with exactly that leak.
    git -C "$SCRATCH/work" init -q -b main
    mk_member_repo "$SCRATCH/work/svc" "1.2.3"
    printf 'fleet:\n  name: "test-fleet"\n  versioning: "none"\ndocs:\n  strategy: "both"\n' \
        > "$SCRATCH/work/manifest.fleet.config.yaml"
    printf 'true\tsvc\t./svc\ttrue\t\tmain\n' > "$SCRATCH/work/manifest.fleet.tsv"
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"Generating fleet-root documentation..."* ]]
    [[ "$output" == *"Generating per-service documentation..."* ]]
    [ -f "$SCRATCH/work/svc/docs-site/index.md" ]
    [ ! -e "$SCRATCH/work/docs-site" ]
}

@test "with the key on and the folder refused, the docs run gives the reason, not advice that is already taken" {
    write_docs_fleet_with "  carry_docs: true\n" ""
    sed -i.bak 's|folder: "docs"|folder: "a/b"|' "$SCRATCH/work/manifest.fleet.config.yaml"
    rm -f "$SCRATCH/work/manifest.fleet.config.yaml.bak"
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"a/b/INDEX.md — NOT carried: fleet.carry_docs is on, but the folder 'a/b' is not a plain directory name"* ]]
    [[ "$output" != *"INDEX.md — NOT carried: set fleet.carry_docs: true"* ]]
    # CONTROL: the changelog beside it IS carried under the same key.
    [[ "$output" == *"CHANGELOG.md — carried by this root"* ]]
}

@test "GitHub Pages is never switched on for a workflow the root does not carry" {
    write_docs_fleet_with "" "  generate:\n    site: true\n"
    git -C "$SCRATCH/work" remote add origin https://github.com/example/fleet-root.git
    stub_gh
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    # POSITIVE CONTROL: the workflow was written, so the call was reachable.
    [ -f "$SCRATCH/work/.github/workflows/manifest-docs-pages.yml" ]
    [ ! -e "$SCRATCH/gh.log" ]
}

@test "CONTROL: a root that carries the workflow does ask GitHub to enable Pages" {
    write_docs_fleet_with "  carry_docs: true\n" "  generate:\n    site: true\n"
    git -C "$SCRATCH/work" remote add origin https://github.com/example/fleet-root.git
    stub_gh
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    grep -q "api --method POST repos/example/fleet-root/pages" "$SCRATCH/gh.log"
    [[ "$output" == *".github/workflows/manifest-docs-pages.yml — carried by this root"* ]]
}

# --- the fleet docs index is never replaced blind (TRACKER §3(a)) ---------------
#
# The writer did a whole-file `cat >` with no provenance test. At a fleet root
# that destroyed a file NO COMMIT HELD: the root's allowlist .gitignore hides
# docs/ from git, so there was nothing to restore from.

@test "a hand-written fleet docs index is kept, and both the preview and the run say so" {
    write_docs_fleet_with "" ""
    mkdir -p "$SCRATCH/work/docs"
    printf '# Our fleet handbook\n\nHand-written.\n' > "$SCRATCH/work/docs/INDEX.md"
    local before; before="$(cat "$SCRATCH/work/docs/INDEX.md")"

    run_manifest docs fleet --dry-run
    [[ "$output" == *"Would keep:    docs/INDEX.md (hand-written; never replaced)"* ]]

    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"is hand-written"* ]]
    [ "$(cat "$SCRATCH/work/docs/INDEX.md")" = "$before" ]
    # POSITIVE CONTROL: the run did write — its CHANGELOG is there.
    [ -f "$SCRATCH/work/CHANGELOG.md" ]
}

@test "CONTROL: an index Manifest generated IS replaced, the preview says so, and no temp file is left" {
    write_docs_fleet_with "" ""
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    grep -q '^# Fleet Documentation Index$' "$SCRATCH/work/docs/INDEX.md"
    # Make the old content distinguishable without touching the two markers.
    sed -i.bak 's/^\*\*Fleet:\*\* test-fleet$/**Fleet:** stale-name/' "$SCRATCH/work/docs/INDEX.md"
    rm -f "$SCRATCH/work/docs/INDEX.md.bak"

    run_manifest docs fleet --dry-run
    [[ "$output" == *"Would replace: docs/INDEX.md (generated by Manifest)"* ]]
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    grep -q '\*\*Fleet:\*\* test-fleet' "$SCRATCH/work/docs/INDEX.md"
    [ "$(ls "$SCRATCH/work/docs")" = "INDEX.md" ]
}

@test "the index state needs BOTH markers: Manifest's title alone does not make a file ours" {
    source "$TEST_REPO_ROOT/modules/docs/manifest-documentation.sh" 2>/dev/null || true
    declare -F _manifest_docs_fleet_index_state >/dev/null
    local f="$SCRATCH/idx.md"
    [ "$(_manifest_docs_fleet_index_state "$f")" = "absent" ]
    : > "$f"
    [ "$(_manifest_docs_fleet_index_state "$f")" = "absent" ]
    printf '# Fleet Documentation Index\n\nmy own notes under the same title\n' > "$f"
    [ "$(_manifest_docs_fleet_index_state "$f")" = "foreign" ]
    printf '# Notes\n\n*Generated by Manifest CLI*\n' > "$f"
    [ "$(_manifest_docs_fleet_index_state "$f")" = "foreign" ]
    printf '# Fleet Documentation Index\n\n---\n*Generated by Manifest CLI*\n' > "$f"
    [ "$(_manifest_docs_fleet_index_state "$f")" = "ours" ]
}

# --- what Manifest writes at a carrying root, the root commits (TRACKER §134(e)) -

@test "at a carrying root, a docs run followed by one manager apply leaves nothing Manifest wrote uncommitted" {
    # The guard that ties the writer to the carrier: a new file the docs run
    # learns to write at a root, and the carrier does not learn to carry, shows
    # up here as an ignored or untracked path.
    write_docs_fleet_with "  carry_docs: true\n" "  generate:\n    site: true\n"
    run_manifest ship fleet manager --local -y
    [ "$status" -eq 0 ]

    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    # Pre-state: the run did leave new files, so the check below is not vacuous.
    [ -f "$SCRATCH/work/CHANGELOG.md" ]
    [ -f "$SCRATCH/work/docs/INDEX.md" ]
    [ -f "$SCRATCH/work/docs-site/index.md" ]
    [ -f "$SCRATCH/work/.github/workflows/manifest-docs-pages.yml" ]

    run_manifest ship fleet manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" != *"NOT carried"* ]]

    # Everything left is the member, which is never the root's to commit.
    run git -C "$SCRATCH/work" status --porcelain --ignored
    [ "$output" = "!! svc/" ]
    run git -C "$SCRATCH/work" ls-files
    [[ "$output" == *"CHANGELOG.md"* && "$output" == *"docs/INDEX.md"* ]]
    [[ "$output" == *"docs-site/index.md"* && "$output" == *".github/workflows/manifest-docs-pages.yml"* ]]
}

@test "CONTROL: with the key off, the same sequence leaves those files in no commit" {
    write_docs_fleet_with "" "  generate:\n    site: true\n"
    run_manifest ship fleet manager --local -y
    [ "$status" -eq 0 ]
    run_manifest docs fleet -y
    [ "$status" -eq 0 ]
    run_manifest ship fleet manager --local -y
    [ "$status" -eq 0 ]
    run git -C "$SCRATCH/work" ls-files
    [[ "$output" != *"CHANGELOG.md"* && "$output" != *"docs/"* && "$output" != *".github/"* ]]
}
