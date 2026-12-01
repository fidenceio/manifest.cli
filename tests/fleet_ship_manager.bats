#!/usr/bin/env bats
# §5.10 smoke tier (safety-contract suite)
# bats file_tags=smoke
#
# `manifest ship fleet manager` — the root-only scope (TRACKER §77(b)).
#
# The fleet root is a git repo carrying the coordination files. `ship fleet`
# reaches it only as the tail step of a member release, so a change to the
# coordination files THEMSELVES had no way to land short of a full fleet ship in
# which every member was a no-op. This verb commits and pushes the root alone.
#
# What these tests hold the verb to, in order of consequence:
#   1. It stages by allowlist NAME through the same writer the fleet release
#      uses — a secret or member source at the root is never committed, and a
#      non-coordination file the user staged makes it refuse before any commit.
#   2. Preview writes nothing and names exactly what apply will do.
#   3. The root gets no release treatment: no tag, and a fleet version stamp
#      only when the fleet has a scheme (never speculatively).
#   4. The push is the point, so it happens on apply and is skipped on --local.
# Every "X was not committed" assertion sits beside a positive control proving
# the commit happened at all, so a broken verb cannot pass by doing nothing.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    export SCRATCH
    HOME="$SCRATCH/home"
    mkdir -p "$HOME"
    export HOME
    # The shared helper supplies a private Git identity for every test,
    # including fixtures that this verb itself git-inits.

    # Full module graph, as scripts/manifest-cli.sh wires it, so the dispatch
    # tests run the real manifest_ship_fleet -> fleet_ship_manager path.
    export MANIFEST_CLI_CORE_MODULES_DIR="$TEST_REPO_ROOT/modules"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-core.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/fleet/manifest-fleet.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/system/manifest-os.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/system/manifest-time.sh"

    # Hermetic trusted time for the date scheme: no NTP/HTTPS, deterministic.
    get_time_timestamp() { MANIFEST_CLI_TIME_TIMESTAMP=1700000000; return 0; }

    FLEET="$SCRATCH/fleet"
    REMOTE="$SCRATCH/remote.git"
    export FLEET REMOTE
    unset MANIFEST_CLI_FLEET_ACTIVE MANIFEST_CLI_FLEET_ROOT
}

teardown() {
    cd /tmp || true
    [ -n "$SCRATCH" ] && [ -d "$SCRATCH" ] && rm -rf "$SCRATCH"
    unset MANIFEST_CLI_FLEET_ROOT MANIFEST_CLI_FLEET_ACTIVE MANIFEST_CLI_FLEET_CONFIG_FILE
}

# A loadable fleet root: config + roster with one member.
#   $1 fleet.versioning scheme (default none)
#   $2 shape: remote  = git repo, allowlist, committed, pushed to a bare origin (default)
#             local   = git repo, allowlist, committed, no origin
#             plain   = files only — not a git repo yet
mk_fleet() {
    local scheme="${1:-none}" shape="${2:-remote}"
    mkdir -p "$FLEET/svc-a"
    git -C "$FLEET/svc-a" init -q -b main
    cat > "$FLEET/manifest.fleet.config.yaml" <<YAML
fleet:
  name: "test-fleet"
  versioning: "$scheme"
  version_file: "FLEET_VERSION"
YAML
    printf '# SELECT\tNAME\tPATH\tHAS_GIT\tBRANCH\n' > "$FLEET/manifest.fleet.tsv"
    printf 'true\tsvca\t./svc-a\ttrue\tmain\n' >> "$FLEET/manifest.fleet.tsv"
    export MANIFEST_CLI_FLEET_ROOT="$FLEET"
    [[ "$shape" == "plain" ]] && return 0

    git -C "$FLEET" init -q -b main
    create_fleet_gitignore "$FLEET" >/dev/null
    git -C "$FLEET" add -- .gitignore manifest.fleet.config.yaml manifest.fleet.tsv
    git -C "$FLEET" commit -q -m "fleet root"
    if [[ "$shape" == "remote" ]]; then
        git init -q --bare "$REMOTE"
        git -C "$FLEET" remote add origin "$REMOTE"
        git -C "$FLEET" push -q -u origin main
    fi
}

edit_config() { echo "  description: edited" >> "$FLEET/manifest.fleet.config.yaml"; }
remote_head() { git -C "$REMOTE" rev-parse refs/heads/main 2>/dev/null; }
root_head()   { git -C "$FLEET" rev-parse HEAD 2>/dev/null; }

# --- preview -----------------------------------------------------------------

@test "manager preview: a clean, pushed root has nothing to do and writes nothing" {
    mk_fleet none remote
    local before; before="$(root_head)"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to commit or push"* ]]
    [[ "$output" == *"No changes written."* ]]
    # Nothing to apply, so no replay hint — a hint here would invite a no-op -y.
    refute grep -q "Re-run with -y" <<<"$output"
    [ "$(root_head)" = "$before" ]
}

@test "manager preview: names the changed coordination file and the push, and writes nothing" {
    mk_fleet none remote
    edit_config
    local before; before="$(root_head)"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"fleet manager"* ]]
    [[ "$output" == *"members are not touched"* ]]
    [[ "$output" == *"would commit manifest.fleet.config.yaml"* ]]
    [[ "$output" == *"would push main to origin"* ]]
    [[ "$output" == *"manifest ship fleet manager -y"* ]]
    # Preview is read-only: no commit, nothing staged, no stamp.
    [ "$(root_head)" = "$before" ]
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]
    [ ! -f "$FLEET/FLEET_VERSION" ]
}

# --- apply: the security property ---------------------------------------------

@test "manager apply: commits ONLY coordination files and pushes — never a secret or member source" {
    mk_fleet none remote
    edit_config
    mkdir -p "$FLEET/secure"
    echo 'Password=hunter2' > "$FLEET/secure/appsettings.production.json"
    echo 'src' > "$FLEET/svc-a/code.cs"
    echo 'stray' > "$FLEET/notes.txt"          # root-level, outside the allowlist

    run fleet_ship_manager -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"committed manifest.fleet.config.yaml"* ]]
    [[ "$output" == *"pushed main"* ]]

    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): update manifest.fleet.config.yaml" ]

    run git -C "$FLEET" ls-tree -r --name-only HEAD
    [[ "$output" == *"manifest.fleet.config.yaml"* ]]   # positive control: the commit carries the file
    [[ "$output" != *"secure/"* ]]                       # SECURITY: secret never committed
    [[ "$output" != *"svc-a"* ]]                         # member source never committed
    [[ "$output" != *"notes.txt"* ]]                     # outside the allowlist, even at the root
    [ "$(root_head)" = "$(remote_head)" ]                # pushed
    [ ! -f "$FLEET/FLEET_VERSION" ]                      # versioning none: no stamp, no tag
    [ -z "$(git -C "$FLEET" tag -l)" ]
}

@test "manager apply: REFUSES when a non-coordination file is staged, leaving the user's staging intact" {
    mk_fleet none remote
    edit_config
    echo 'Password=x' > "$FLEET/leak.json"
    git -C "$FLEET" add -f -- leak.json
    local before; before="$(root_head)"

    run fleet_ship_manager -y
    [ "$status" -ne 0 ]
    [[ "$output" == *"REFUSED"* ]]
    [[ "$output" == *"leak.json"* ]]
    [ "$(root_head)" = "$before" ]                       # no commit
    run git -C "$FLEET" diff --cached --name-only
    [[ "$output" == *"leak.json"* ]]                     # the user's own staging is untouched

    # And the preview says so before -y is ever typed.
    run fleet_ship_manager --dry-run
    [[ "$output" == *"would REFUSE"* ]]
}

@test "manager apply: REFUSES on a detached HEAD before writing anything" {
    mk_fleet none remote
    edit_config
    git -C "$FLEET" checkout -q --detach
    local before; before="$(root_head)"

    run fleet_ship_manager -y
    [ "$status" -ne 0 ]
    [[ "$output" == *"detached HEAD"* ]]
    [ "$(root_head)" = "$before" ]
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]
}

@test "manager preview: on a detached HEAD it says -y would REFUSE, and offers no replay hint" {
    # The preview and the apply must read the same root the same way. The first
    # cut of the preview printed "would push HEAD" and the replay hint on a
    # detached root, then -y refused — found by the commit steward, not a test.
    mk_fleet none remote
    edit_config
    git -C "$FLEET" checkout -q --detach

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would REFUSE"* ]]
    [[ "$output" == *"detached HEAD"* ]]
    refute grep -q "Re-run with -y" <<<"$output"
    # Same for the other refusal: staged junk is named and the hint withheld.
    git -C "$FLEET" checkout -q main
    echo 'x' > "$FLEET/leak.json"
    git -C "$FLEET" add -f -- leak.json
    run fleet_ship_manager --dry-run
    [[ "$output" == *"would REFUSE"* ]]
    [[ "$output" == *"leak.json"* ]]
    refute grep -q "Re-run with -y" <<<"$output"
}

# --- apply: the stamp -----------------------------------------------------------

@test "manager apply: with fleet.versioning=date the commit also stamps the fleet version" {
    mk_fleet date remote
    edit_config

    run fleet_ship_manager -y
    [ "$status" -eq 0 ]
    local expected; expected="$(format_timestamp 1700000000 '+%Y.%m.%d.%H%M%S')"
    [ "$(cat "$FLEET/FLEET_VERSION")" = "$expected" ]
    [[ "$output" == *"stamped fleet version (unset) → $expected"* ]]
    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): bump fleet version to $expected (updates: manifest.fleet.config.yaml)" ]
    run git -C "$FLEET" ls-tree -r --name-only HEAD
    [[ "$output" == *"FLEET_VERSION"* ]]
    [ "$(root_head)" = "$(remote_head)" ]
}

@test "manager apply: an explicit bump word stamps a semver fleet even when nothing else changed" {
    mk_fleet semver remote
    echo "1.2.3" > "$FLEET/FLEET_VERSION"
    git -C "$FLEET" add -- FLEET_VERSION
    git -C "$FLEET" commit -q -m "v1.2.3"
    git -C "$FLEET" push -q origin main

    # No bump word, clean root: nothing to do — a stamp is never speculative.
    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to commit or push"* ]]

    # With one, the stamp IS the change.
    run fleet_ship_manager minor -y
    [ "$status" -eq 0 ]
    [ "$(cat "$FLEET/FLEET_VERSION")" = "1.3.0" ]
    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): bump fleet version to 1.3.0" ]
    [ "$(root_head)" = "$(remote_head)" ]
}

# --- apply: the push ------------------------------------------------------------

@test "manager apply --local: commits but does not push" {
    mk_fleet none remote
    edit_config
    local remote_before; remote_before="$(remote_head)"

    run fleet_ship_manager -y --local
    [ "$status" -eq 0 ]
    [[ "$output" == *"committed manifest.fleet.config.yaml"* ]]
    [[ "$output" == *"--local: nothing pushed"* ]]
    [ "$(remote_head)" = "$remote_before" ]              # remote received nothing
    [ "$(root_head)" != "$remote_before" ]               # ...while the local commit exists
}

@test "manager apply: a clean root with unpushed commits is pushed without a new commit" {
    mk_fleet none remote
    git -C "$FLEET" commit -q --allow-empty -m "root-only change"   # ahead by 1
    local before; before="$(root_head)"

    run fleet_ship_manager -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"pushed main"* ]]
    refute grep -q "committed" <<<"$output"
    [ "$(root_head)" = "$before" ]
    [ "$(remote_head)" = "$before" ]
}

@test "manager apply: a fresh root that is not a git repo yet is initialised, allowlisted and committed; no origin is reported" {
    mk_fleet none plain

    run fleet_ship_manager -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"wrote the allowlist .gitignore"* ]]
    [[ "$output" == *"no origin remote"* ]]
    grep -qxF '/*' "$FLEET/.gitignore"
    run git -C "$FLEET" ls-tree -r --name-only HEAD
    [[ "$output" == *".gitignore"* ]]
    [[ "$output" == *"manifest.fleet.config.yaml"* ]]
    [[ "$output" == *"manifest.fleet.tsv"* ]]
    [[ "$output" != *"svc-a"* ]]
}

# --- dispatch: the command as typed ----------------------------------------------

@test "manager dispatch: 'manifest ship fleet manager' previews, and -y applies through the same path" {
    mk_fleet none remote
    edit_config

    run manifest_ship_dispatch fleet manager
    [ "$status" -eq 0 ]
    [[ "$output" == *"Ship fleet manager preview — no changes written"* ]]
    [[ "$output" == *"would commit manifest.fleet.config.yaml"* ]]

    # The execution contract still applies: --dry-run and -y cannot be combined.
    run manifest_ship_dispatch fleet manager --dry-run -y
    [ "$status" -ne 0 ]

    run manifest_ship_dispatch fleet manager -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"Applying because -y/--yes was provided."* ]]
    [[ "$output" == *"Fleet manager complete"* ]]
    [ "$(root_head)" = "$(remote_head)" ]
}

@test "manager dispatch: --explain shows the manager recipe and runs nothing" {
    mk_fleet none remote
    edit_config
    local before; before="$(root_head)"

    run manifest_ship_dispatch fleet manager --explain
    [ "$status" -eq 0 ]
    [[ "$output" == *"manifest.builtin.ship.fleet.manager"* ]]
    [[ "$output" == *"commit-coordination-root"* ]]
    [ "$(root_head)" = "$before" ]
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]
}

@test "manager: --help describes the scope and its limits" {
    run fleet_ship_manager --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"coordination root ONLY"* ]]
    [[ "$output" == *"no VERSION bump"* ]]
}

@test "manager: an unknown option is refused by name" {
    mk_fleet none remote
    run fleet_ship_manager --noprep
    [ "$status" -ne 0 ]
    [[ "$output" == *"--noprep"* ]]
}

# --- what the root is NOT carrying (TRACKER §134(a)) ---------------------------
#
# "nothing to commit or push" used to be the manager's whole report at a root
# holding a hand-written document, a file tracked by hand and then edited, a
# folder un-ignored by hand, or a DECLARED file a hand-written .gitignore hides.
# Four shapes, and in none of them did any line name a path. Each source below
# has the clean-root control beside it: a report that fires on a clean root, or
# never fires at all, would pass half of these and none of both halves.

@test "report CONTROL: a clean root says nothing is left behind" {
    mk_fleet none local
    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to commit or push"* ]]
    refute grep -qF "NOT carried" <<<"$output"
}

@test "report source 1: a file tracked by hand and then edited is named" {
    mk_fleet none local
    mkdir -p "$FLEET/notes"
    echo a > "$FLEET/notes/plan.csv"
    git -C "$FLEET" add -f notes/plan.csv
    git -C "$FLEET" commit -q -m "by hand"
    echo b >> "$FLEET/notes/plan.csv"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to commit or push"* ]]
    [[ "$output" == *"1 path(s) here are NOT carried by this root"* ]]
    [[ "$output" == *"notes/plan.csv — tracked here and changed"* ]]
}

@test "report source 2: a folder un-ignored by hand is named as git reports it" {
    mk_fleet none local
    mkdir -p "$FLEET/extra"
    echo x > "$FLEET/extra/a.csv"
    printf '!/extra/\n' >> "$FLEET/.gitignore"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    # POSITIVE CONTROL: the .gitignore edit itself was committed.
    [[ "$output" == *"committed .gitignore"* ]]
    [[ "$output" == *"extra/ — untracked and not ignored"* ]]
    run git -C "$FLEET" ls-files
    refute grep -q '^extra/' <<<"$output"
}

@test "report source 3: a document in the fleet docs folder names the key that would carry it" {
    mk_fleet none local
    mkdir -p "$FLEET/docs/platform"
    echo "# Platform" > "$FLEET/docs/platform/PLATFORM.md"
    echo "kind: Kustomization" > "$FLEET/docs/platform/kustomization.yaml"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"docs/platform/PLATFORM.md — a document in the fleet docs folder, in no commit; set fleet.carry_docs: true"* ]]
    # Not a document, so the key would not carry it and the report does not
    # promise that it would.
    refute grep -qF "kustomization.yaml" <<<"$output"
}

@test "report source 4: a DECLARED file hidden by a hand-written .gitignore is named with the rule that hides it" {
    mk_fleet none plain
    printf '  coordination_files:\n    - RUNBOOK.md\n' >> "$FLEET/manifest.fleet.config.yaml"
    git -C "$FLEET" init -q -b main
    printf '# ours\nsvc-a/\n*.md\n' > "$FLEET/.gitignore"
    echo "# Runbook" > "$FLEET/RUNBOOK.md"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    # POSITIVE CONTROL: the run committed, so silence could not explain a pass.
    # The outcome line is matched WHOLE: as a prefix it also matched a line
    # that went on to name RUNBOOK.md, which the commit does not hold.
    grep -qxF "  - fleet root: committed .gitignore,manifest.fleet.config.yaml,manifest.fleet.tsv" <<<"$output"
    [[ "$output" == *"RUNBOOK.md — set to be carried, but ignored by .gitignore:3 (rule '*.md')"* ]]
    run git -C "$FLEET" show --name-only --format= HEAD
    refute grep -qxF "RUNBOOK.md" <<<"$output"
}

@test "report source 4 CONTROL: a carried file its own re-include line matches is NOT read as hidden" {
    # `git check-ignore -v` also answers for a path whose LAST matching rule is
    # a re-include — a file git will add. Asked alone, it read a declared file
    # as hidden by the very line that carries it. The shape that shows it: the
    # name is declared and the .gitignore converged BEFORE the file exists, so
    # the file arrives untracked under a .gitignore that is already current.
    mk_fleet none local
    printf '  coordination_files:\n    - RUNBOOK.md\n' >> "$FLEET/manifest.fleet.config.yaml"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF '!/RUNBOOK.md' "$FLEET/.gitignore"
    [ "$(_fleet_gitignore_decision "$FLEET")" = "current" ]

    echo "# Runbook" > "$FLEET/RUNBOOK.md"
    run fleet_ship_manager --dry-run
    # POSITIVE CONTROL: the file is seen, and is about to be committed.
    [[ "$output" == *"would commit RUNBOOK.md"* ]]
    refute grep -qF "but ignored by" <<<"$output"
}

@test "report source 5: an ignored top-level file gets the step that works, a secret-shaped one its refusal" {
    mk_fleet none local
    echo "# Runbook" > "$FLEET/RUNBOOK.md"
    echo "key" > "$FLEET/server.pem"
    echo "TOKEN=x" > "$FLEET/.env"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"RUNBOOK.md — ignored here; add it to fleet.coordination_files"* ]]
    [[ "$output" == *"server.pem — ignored here, and cannot be declared: the name is key-material shaped"* ]]
    # A dotfile at a root is tool state far more often than a document.
    refute grep -qF "      .env" <<<"$output"
}

@test "the report never lists a member or a nested repository, even where git shows them" {
    # Under the allowlist .gitignore git hides every directory, so this has to
    # be asked at a root with a HAND-WRITTEN .gitignore — there git reports the
    # member and the stray clone as untracked, and only the report's own rule
    # keeps them out.
    mk_fleet none plain
    git -C "$FLEET" init -q -b main
    printf '*.log\n' > "$FLEET/.gitignore"
    git -C "$FLEET" add -- .gitignore manifest.fleet.config.yaml manifest.fleet.tsv
    git -C "$FLEET" commit -q -m "fleet root"
    mkdir -p "$FLEET/other-repo" "$FLEET/plain-member"
    git -C "$FLEET/other-repo" init -q -b main
    echo x > "$FLEET/plain-member/a.txt"
    printf 'true\tplain\t./plain-member\tfalse\tmain\n' >> "$FLEET/manifest.fleet.tsv"
    git -C "$FLEET" commit -q -am "roster"
    echo "# Notes" > "$FLEET/NOTES.md"

    # Pre-state: git itself DOES show all three directories.
    run git -C "$FLEET" ls-files --others --exclude-standard --directory
    [[ "$output" == *"svc-a/"* && "$output" == *"other-repo/"* && "$output" == *"plain-member/"* ]]

    run fleet_ship_manager --dry-run
    # POSITIVE CONTROL: the report ran and names the stray file.
    [[ "$output" == *"NOTES.md — untracked and not ignored"* ]]
    refute grep -qF "svc-a" <<<"$(sed -n '/NOT carried/,$p' <<<"$output")"
    refute grep -qF "other-repo" <<<"$output"
    refute grep -qF "plain-member" <<<"$output"
}

@test "the report does not list a plain ignored directory at an allowlist root" {
    mk_fleet none local
    mkdir -p "$FLEET/scratch-dir"
    echo x > "$FLEET/scratch-dir/a.txt"
    echo "# Runbook" > "$FLEET/RUNBOOK.md"
    run fleet_ship_manager --dry-run
    # POSITIVE CONTROL: the report did run.
    [[ "$output" == *"RUNBOOK.md — ignored here"* ]]
    refute grep -qF "scratch-dir" <<<"$output"
}

@test "the report is capped per source, and says how many it left out" {
    mk_fleet none local
    local n
    for n in 01 02 03 04 05 06 07 08 09 10 11 12; do echo x > "$FLEET/note-$n.txt"; done
    run fleet_ship_manager --dry-run
    [[ "$output" == *"note-10.txt — ignored here"* ]]
    refute grep -qF "note-11.txt" <<<"$output"
    [[ "$output" == *"(and 2 more ignored files at the root)"* ]]
    # The header counts paths, not printed rows: ten named and two more.
    [[ "$output" == *"12 path(s) here are NOT carried by this root"* ]]
}

@test "the cap holds for the docs folder too, where a real root has the most files" {
    mk_fleet none local
    local n
    mkdir -p "$FLEET/docs"
    for n in 01 02 03 04 05 06 07 08 09 10 11 12 13; do echo x > "$FLEET/docs/page-$n.md"; done
    run fleet_ship_manager --dry-run
    [[ "$output" == *"docs/page-10.md — a document in the fleet docs folder"* ]]
    refute grep -qF "docs/page-11.md" <<<"$output"
    [[ "$output" == *"(and 3 more files under docs/)"* ]]
    [[ "$output" == *"13 path(s) here are NOT carried by this root"* ]]
}

@test "the apply ends on the same report, and a stray file does not change the exit status" {
    mk_fleet none local
    edit_config
    echo "# Runbook" > "$FLEET/RUNBOOK.md"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"committed manifest.fleet.config.yaml"* ]]
    [[ "$output" == *"RUNBOOK.md — ignored here"* ]]
    [[ "$output" == *"Fleet manager complete."* ]]
}

@test "the apply's own nothing-to-do line carries the report too" {
    mk_fleet none local
    echo "# Runbook" > "$FLEET/RUNBOOK.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"Fleet root: nothing to commit or push."* ]]
    [[ "$output" == *"RUNBOOK.md — ignored here"* ]]
}

@test "the fleet release's own preview names what the bump commit would carry, and what it leaves" {
    mk_fleet semver local
    echo "1.2.3" > "$FLEET/FLEET_VERSION"
    git -C "$FLEET" add -f -- FLEET_VERSION
    git -C "$FLEET" commit -q -m "v1.2.3"
    export MANIFEST_CLI_FLEET_VERSION="1.2.3" MANIFEST_CLI_FLEET_VERSIONING="semver"
    edit_config
    echo "# Runbook" > "$FLEET/RUNBOOK.md"

    run _fleet_root_release patch preview true 1
    [ "$status" -eq 0 ]
    [[ "$output" == *"would bump fleet version 1.2.3 → 1.2.4"* ]]
    [[ "$output" == *"that commit would also carry 1 other file(s):"* ]]
    [[ "$output" == *"      manifest.fleet.config.yaml"* ]]
    [[ "$output" == *"RUNBOOK.md — ignored here"* ]]
    unset MANIFEST_CLI_FLEET_VERSION MANIFEST_CLI_FLEET_VERSIONING
}

# --- the preview and the apply are one answer (TRACKER §134(b)) -----------------

@test "(b1) the preview refuses where the apply refuses: a hand-staged stray file as the only pending change" {
    # The preview's nothing-to-do return sat above the block that prints
    # refusals, so this root previewed as "nothing to commit or push" and then
    # exited 1 on -y.
    mk_fleet none local
    echo x > "$FLEET/stray.txt"
    git -C "$FLEET" add -f stray.txt

    run fleet_ship_manager --dry-run
    [[ "$output" == *"'-y' would REFUSE before any commit"* ]]
    [[ "$output" == *"stray.txt"* ]]
    refute grep -qF "nothing to commit or push" <<<"$output"

    run fleet_ship_manager --local -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"REFUSED"* ]]
}

@test "(b2) a newly declared file is in the preview, the subject, the outcome line and the commit" {
    # The plan asked `git add --dry-run` against the .gitignore ON DISK, which
    # still ignored the file; the apply rewrote the .gitignore first and staged
    # second. So exactly the first commit of each declared file — the one that
    # first publishes it — was announced by nothing.
    mk_fleet none local
    echo "# Runbook" > "$FLEET/RUNBOOK.md"
    printf '  coordination_files:\n    - RUNBOOK.md\n' >> "$FLEET/manifest.fleet.config.yaml"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would commit manifest.fleet.config.yaml,RUNBOOK.md,.gitignore"* ]]
    local previewed="manifest.fleet.config.yaml RUNBOOK.md .gitignore"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"committed manifest.fleet.config.yaml,RUNBOOK.md,.gitignore"* ]]
    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): update manifest.fleet.config.yaml,RUNBOOK.md,.gitignore" ]
    # The preview's list IS the commit's list.
    run git -C "$FLEET" show --name-only --format= HEAD
    [ "$(sort <<<"$output")" = "$(tr ' ' '\n' <<<"$previewed" | sort)" ]
}

@test "(b2) the plan is held to the commit under a hand-written .gitignore too: nothing is forced that the stager cannot add" {
    # The other direction of (b2). A predictor that ALWAYS forced would name a
    # declared file that a hand-written .gitignore hides, in the preview, the
    # subject and the outcome line, while the stager's plain add left it out.
    mk_fleet none plain
    printf '  coordination_files:\n    - RUNBOOK.md\n' >> "$FLEET/manifest.fleet.config.yaml"
    git -C "$FLEET" init -q -b main
    printf '# ours\nsvc-a/\n*.md\n' > "$FLEET/.gitignore"
    echo "# Runbook" > "$FLEET/RUNBOOK.md"

    run fleet_ship_manager --dry-run
    grep -qxF "  - fleet root: would commit .gitignore,manifest.fleet.config.yaml,manifest.fleet.tsv" <<<"$output"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): update .gitignore,manifest.fleet.config.yaml,manifest.fleet.tsv" ]
    run git -C "$FLEET" show --name-only --format= HEAD
    [ "$(sort <<<"$output")" = "$(printf '%s\n' .gitignore manifest.fleet.config.yaml manifest.fleet.tsv | sort)" ]
}

@test "(b2) CONTROL: with the .gitignore already current, an edit to a declared file is previewed without forcing" {
    mk_fleet none local
    echo "# Runbook" > "$FLEET/RUNBOOK.md"
    printf '  coordination_files:\n    - RUNBOOK.md\n' >> "$FLEET/manifest.fleet.config.yaml"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]

    echo more >> "$FLEET/RUNBOOK.md"
    run fleet_ship_manager --dry-run
    [[ "$output" == *"would commit RUNBOOK.md"* ]]
    refute grep -qF ".gitignore" <<<"$(grep 'would commit' <<<"$output")"
}
