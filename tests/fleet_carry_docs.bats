#!/usr/bin/env bats
# bats file_tags=smoke
#
# `fleet.carry_docs` — the fleet coordination root carries one documentation
# folder, on declaration (TRACKER §134(d), with decisions D1, D2 and D4).
#
# The root is an ALLOWLIST repo: it stages by name and refuses anything else
# staged. Before this key, a fleet's documentation could not ride in it at all —
# `fleet.coordination_files` refuses a path and refuses a directory, both for
# good reason — so a hand-written docs/platform/PLATFORM.md at a root was in no
# commit, hidden from `git status` by the root's own .gitignore, and
# `ship fleet manager` answered "nothing to commit or push".
#
# What these tests hold the key to, in order of consequence:
#   1. It is OFF unless the root's tracked config says otherwise. An upgrade
#      changes neither an existing root's .gitignore nor its next commit.
#   2. The allowlist stays an allowlist. Files are enumerated and staged BY
#      NAME; the staged-set verifier accepts a path under the folder only when
#      it is in the enumeration, never by prefix.
#   3. Documents only. A hidden file, a secret-shaped name, a symlink, a file in
#      a nested repository and any other type are left out, and each is named
#      with its reason.
#   4. The .gitignore block shows git exactly what the stager would add, so the
#      operator's own `git add .` can stage nothing the verifier refuses; the
#      block converges, and switching the key off removes it.
#   5. A commit of documents alone does not stamp a fleet version.
# Every "X was not committed" assertion sits beside a positive control proving a
# commit happened, so a broken verb cannot pass by doing nothing.

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    export SCRATCH
    HOME="$SCRATCH/home"
    mkdir -p "$HOME"
    export HOME

    export MANIFEST_CLI_CORE_MODULES_DIR="$TEST_REPO_ROOT/modules"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-core.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/fleet/manifest-fleet.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/system/manifest-os.sh"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/system/manifest-time.sh"

    get_time_timestamp() { MANIFEST_CLI_TIME_TIMESTAMP=1700000000; return 0; }

    FLEET="$SCRATCH/fleet"
    export FLEET
    unset MANIFEST_CLI_FLEET_ACTIVE MANIFEST_CLI_FLEET_ROOT
}

teardown() {
    cd /tmp || true
    [ -n "$SCRATCH" ] && [ -d "$SCRATCH" ] && rm -rf "$SCRATCH"
    unset MANIFEST_CLI_FLEET_ROOT MANIFEST_CLI_FLEET_ACTIVE MANIFEST_CLI_FLEET_CONFIG_FILE MANIFEST_CLI_FLEET_VERSIONING
}

# A committed fleet root with one member.
#   $1 "on" to declare fleet.carry_docs: true (default off)
#   $2 fleet.versioning scheme (default none)
mk_fleet() {
    local carry="${1:-off}" scheme="${2:-none}"
    mkdir -p "$FLEET/svc-a"
    git -C "$FLEET/svc-a" init -q -b main
    {
        printf 'fleet:\n  name: "test-fleet"\n  versioning: "%s"\n' "$scheme"
        [[ "$carry" == "on" ]] && printf '  carry_docs: true\n'
    } > "$FLEET/manifest.fleet.config.yaml"
    printf '# SELECT\tNAME\tPATH\tHAS_GIT\tBRANCH\n' > "$FLEET/manifest.fleet.tsv"
    printf 'true\tsvca\t./svc-a\ttrue\tmain\n' >> "$FLEET/manifest.fleet.tsv"
    export MANIFEST_CLI_FLEET_ROOT="$FLEET"
    export MANIFEST_CLI_FLEET_VERSIONING="$scheme"
    git -C "$FLEET" init -q -b main
    create_fleet_gitignore "$FLEET" >/dev/null
    git -C "$FLEET" add -- .gitignore manifest.fleet.config.yaml manifest.fleet.tsv
    git -C "$FLEET" commit -q -m "fleet root"
}

doc() { mkdir -p "$FLEET/$(dirname "$1")"; printf '%s\n' "${2:-# doc}" > "$FLEET/$1"; }
edit_config() { echo "  description: edited" >> "$FLEET/manifest.fleet.config.yaml"; }
root_head() { git -C "$FLEET" rev-parse HEAD 2>/dev/null; }
head_files() { git -C "$FLEET" show --name-only --format= HEAD; }
tracked() { git -C "$FLEET" ls-files; }

# --- 1. off by default --------------------------------------------------------

@test "carry_docs is OFF by default: an undeclared docs/ is neither un-ignored nor staged" {
    mk_fleet off
    doc docs/platform/PLATFORM.md
    edit_config

    # Not un-ignored: git still hides it.
    run git -C "$FLEET" check-ignore -q docs/platform/PLATFORM.md
    [ "$status" -eq 0 ]

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    # POSITIVE CONTROL: a commit was made, and it carried the config edit.
    grep -qxF "manifest.fleet.config.yaml" <<<"$(head_files)"
    refute grep -q '^docs/' <<<"$(tracked)"
    refute grep -qF 'manifest carried documentation' "$FLEET/.gitignore"
}

@test "upgrade: an existing root with no key keeps its .gitignore and its next commit" {
    mk_fleet off
    doc docs/a.md
    local before; before="$(cat "$FLEET/.gitignore")"

    [ "$(_fleet_gitignore_decision "$FLEET")" = "current" ]
    edit_config
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(cat "$FLEET/.gitignore")" = "$before" ]
    [ "$(head_files)" = "manifest.fleet.config.yaml" ]
}

# --- 2. on: enumerated, staged by name ----------------------------------------

@test "carry_docs on: a nested document is committed, and the preview names exactly what the apply commits" {
    mk_fleet off
    doc docs/platform/PLATFORM.md
    printf '  carry_docs: true\n' >> "$FLEET/manifest.fleet.config.yaml"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would commit manifest.fleet.config.yaml,docs/platform/PLATFORM.md,.gitignore"* ]]
    # Read-only.
    refute grep -q '^docs/' <<<"$(tracked)"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"committed manifest.fleet.config.yaml,docs/platform/PLATFORM.md,.gitignore"* ]]
    [ "$(head_files | sort)" = "$(printf '%s\n' .gitignore docs/platform/PLATFORM.md manifest.fleet.config.yaml | sort)" ]
}

@test "the enumerator returns documents by name and works at a root that is not a git repository" {
    mkdir -p "$FLEET"
    printf 'fleet:\n  name: "f"\n  carry_docs: true\n' > "$FLEET/manifest.fleet.config.yaml"
    doc docs/a.md
    doc docs/deep/b.TXT
    doc docs/img/c.PNG
    doc docs/notes.yaml
    [ ! -e "$FLEET/.git" ]

    run _fleet_carried_docs "$FLEET"
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '%s\n' docs/a.md docs/deep/b.TXT docs/img/c.PNG)" ]
}

@test "CONTROL: the enumerator returns nothing when the key is off" {
    mkdir -p "$FLEET"
    printf 'fleet:\n  name: "f"\n' > "$FLEET/manifest.fleet.config.yaml"
    doc docs/a.md
    run _fleet_carried_docs "$FLEET"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a deleted document is a change the root carries" {
    mk_fleet on
    doc docs/a.md
    doc docs/b.md
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF "docs/b.md" <<<"$(tracked)"

    rm "$FLEET/docs/b.md"
    run fleet_ship_manager --dry-run
    [[ "$output" == *"would commit docs/b.md"* ]]
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    refute grep -qxF "docs/b.md" <<<"$(tracked)"
    # CONTROL: the sibling is still tracked, so the commit was a deletion and
    # not a wipe.
    grep -qxF "docs/a.md" <<<"$(tracked)"
}

# --- 3. documents only --------------------------------------------------------

@test "ineligible files under the folder are never committed, and each is named with its reason" {
    mk_fleet on
    doc docs/ok.md
    doc docs/platform/kustomization.yaml "kind: Kustomization"
    doc docs/server.pem "not a key: the name is what is under test"
    doc docs/.env.md "TOKEN=x"
    doc docs/.cache/x.md
    ln -s /etc/hosts "$FLEET/docs/link.md"
    mkdir -p "$FLEET/docs/vendored"
    git -C "$FLEET/docs/vendored" init -q -b main
    doc docs/vendored/README.md

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    # POSITIVE CONTROL: the one eligible document was committed.
    [ "$(tracked | grep '^docs/')" = "docs/ok.md" ]
    # The enumeration itself, not only its consequence: git would refuse a file
    # inside a nested repository on its own, which would hide a walker that
    # offered one.
    [ "$(_fleet_carried_docs "$FLEET")" = "docs/ok.md" ]

    [[ "$output" == *"docs/platform/kustomization.yaml — in the carried folder, but is not a document type"* ]]
    [[ "$output" == *"docs/server.pem — in the carried folder, but is key-material shaped"* ]]
    [[ "$output" == *"docs/vendored/ — in the carried folder, but is a nested git repository"* ]]
    [[ "$output" == *"docs/link.md — in the carried folder, but is a symbolic link"* ]]
    # One line for the nested repository, not one per file inside it.
    refute grep -qF 'docs/vendored/.git' <<<"$output"
    refute grep -qF 'docs/vendored/README.md' <<<"$output"
}

@test "per-file rule: each shape is refused for its own reason, and a document is not" {
    local rel
    for rel in docs/a.md docs/deep/B.MD docs/x.markdown docs/y.txt docs/z.pdf docs/i.svg; do
        _fleet_docs_file_check "$rel"
        [ -z "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ] || { echo "refused a document: $rel — $_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" >&2; return 1; }
    done
    _fleet_docs_file_check "docs/k.yaml";      [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is not a document type"* ]]
    _fleet_docs_file_check "docs/noext";       [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is not a document type"* ]]
    _fleet_docs_file_check "docs/.env.md";     [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is hidden"* ]]
    _fleet_docs_file_check "docs/.x/a.md";     [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is hidden"* ]]
    _fleet_docs_file_check "docs/prod.env";    [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is environment-file shaped"* ]]
    _fleet_docs_file_check "docs/id_rsa";      [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is key-material shaped" ]]
    _fleet_docs_file_check $'docs/a\nb.md';    [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "has a line break in its name" ]]
}

@test "the per-file rule reads the type list the .gitignore block renders, not a copy of it" {
    # CONTROL: with the shipped list a schema is refused.
    _fleet_docs_file_check "docs/k.yaml"
    [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is not a document type"* ]]
    # An extension is ONE list entry. Two entries side by side are not a type:
    # a membership test over the joined list accepted these, and a root then
    # committed `values.txt rst`.
    local two
    for two in "docs/x.rst adoc" "docs/dump.png jpg" "docs/a.md markdown" "docs/values.txt rst"; do
        _fleet_docs_file_check "$two"
        [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is not a document type"* ]] || { echo "accepted: $two" >&2; return 1; }
    done
    # One list: change it and the rule follows. The rule used to hold a literal
    # second copy, which kept refusing here.
    _fleet_docs_extensions() { printf '%s\n' md yaml; }
    _MANIFEST_CLI_FLEET_DOCS_EXTENSIONS=""
    _fleet_docs_file_check "docs/k.yaml"
    [ -z "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" ]
    _fleet_docs_file_check "docs/k.json"
    [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is not a document type"* ]]
    # A type taken off the list is taken off the rule too.
    _fleet_docs_file_check "docs/k.txt"
    [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is not a document type"* ]]
}

@test "a file a commit of the root already holds, unchanged, is not reported; edited, it is" {
    mk_fleet on
    doc docs/ok.md
    doc docs/contracts/api.yaml "a: 1"
    doc docs/contracts/new.yaml "b: 2"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    git -C "$FLEET" add -f docs/contracts/api.yaml
    git -C "$FLEET" commit -qm "schema, by hand"

    run fleet_ship_manager --dry-run
    # POSITIVE CONTROL: the report ran, and names the schema no commit holds.
    [[ "$output" == *"docs/contracts/new.yaml — in the carried folder, but is not a document type"* ]]
    [[ "$output" == *"1 path(s) here are NOT carried by this root"* ]]
    refute grep -qF "docs/contracts/api.yaml" <<<"$output"

    echo "a: 2" > "$FLEET/docs/contracts/api.yaml"
    run fleet_ship_manager --dry-run
    [[ "$output" == *"docs/contracts/api.yaml — tracked here and changed"* ]]
    [[ "$output" == *"2 path(s) here are NOT carried by this root"* ]]
}

@test "a staged change under the carried folder is named, though the file is tracked" {
    mk_fleet on
    doc docs/ok.md
    doc docs/contracts/api.yaml "a: 1"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    git -C "$FLEET" add -f docs/contracts/api.yaml
    git -C "$FLEET" commit -qm "schema, by hand"
    # CONTROL: committed and clean, it is not named.
    run _fleet_root_report_uncarried "$FLEET"
    refute grep -qF "docs/contracts/api.yaml" <<<"$output"

    # Staged and not committed: the working copy matches the index, so the
    # tracked-and-changed source does not see it. This one has to.
    echo "a: 2" > "$FLEET/docs/contracts/api.yaml"
    git -C "$FLEET" add -f docs/contracts/api.yaml
    run _fleet_root_report_uncarried "$FLEET"
    [[ "$output" == *"docs/contracts/api.yaml — in the carried folder, but is not a document type"* ]]

    # Added and never committed is the same shape.
    git -C "$FLEET" commit -qm "schema, again"
    doc docs/contracts/added.yaml "c: 3"
    git -C "$FLEET" add -f docs/contracts/added.yaml
    run _fleet_root_report_uncarried "$FLEET"
    [[ "$output" == *"docs/contracts/added.yaml — in the carried folder, but is not a document type"* ]]
}

@test "a file name cannot pass itself off as the report's summary row" {
    mk_fleet on
    doc docs/ok.md
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    # A tab and a line break in a name split it across two rows, the first
    # ending in "+digits" — the shape the summary row uses for its count.
    printf 'x\n' > "$FLEET/$(printf 'top\t+500\nz.txt')"
    printf 'x\n' > "$FLEET/docs/$(printf 'd\t+08\nz.yaml')"
    run _fleet_root_report_uncarried "$FLEET"
    # "+08" used to stop the run: 08 is not an octal number.
    [ "$status" -eq 0 ]
    # Two files, two rows each: four, not five hundred and something.
    [[ "$output" == *"fleet root: 4 path(s) here are NOT carried by this root"* ]]
    # CONTROL: a real summary row is still counted for what it stands for.
    local n
    for n in 01 02 03 04 05 06 07 08 09 10 11 12; do echo x > "$FLEET/note-$n.txt"; done
    run _fleet_root_report_uncarried "$FLEET"
    [ "$status" -eq 0 ]
    # Thirteen files at the top level now: ten named and three more, the odd
    # name among the three and so counted once. Plus the two rows under docs/.
    [[ "$output" == *"(and 3 more ignored files at the root)"* ]]
    [[ "$output" == *"fleet root: 15 path(s) here are NOT carried by this root"* ]]
}

@test "the summary row count is read in base ten, whatever a name puts there" {
    mk_fleet on
    # A name imitating the WHOLE summary row passes the shape test, so its
    # "+08" reaches the arithmetic, and 08 is not an octal number.
    printf 'x\n' > "$FLEET/$(printf '(and 1 more x)\t+08\nz.txt')"
    run _fleet_root_report_uncarried "$FLEET"
    [ "$status" -eq 0 ]
    [[ "$output" == *"fleet root: 9 path(s) here are NOT carried by this root"* ]]
}

@test "folder rule: a member path, git metadata, a path and a link are each refused with a reason" {
    mk_fleet on
    [ -z "$(_fleet_docs_folder_reject_reason "$FLEET" docs)" ]
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" svc-a)" == "is a git repository of its own" ]]
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" .github)" == "is git or CI metadata"* ]]
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" .GIT)" == "is git or CI metadata"* ]]
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" docs/fleet)" == "is not a plain directory name"* ]]
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" ..)" == "is a directory reference"* ]]
    ln -s svc-a "$FLEET/linked"
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" linked)" == "is a symbolic link" ]]
    # A member with no .git of its own is still a member: the roster says so.
    mkdir -p "$FLEET/plain/sub"
    printf 'true\tplain\t./plain/sub\tfalse\tmain\n' >> "$FLEET/manifest.fleet.tsv"
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" plain)" == "is or contains the member path 'plain/sub'" ]]
}

@test "a refused folder carries nothing, and the manager says why" {
    mk_fleet on
    printf 'docs:\n  fleet_root:\n    folder: "svc-a"\n' >> "$FLEET/manifest.fleet.config.yaml"
    doc svc-a/README.md

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"fleet.carry_docs is on, but this folder is a git repository of its own"* ]]
    refute grep -q '^svc-a/' <<<"$(tracked)"
    # POSITIVE CONTROL: the config edit itself was committed.
    grep -qxF "manifest.fleet.config.yaml" <<<"$(head_files)"
}

@test "the staged-set verifier accepts by enumeration, never by prefix: a hand-staged ineligible file is refused" {
    mk_fleet on
    doc docs/ok.md
    doc docs/values.yaml "secret: x"
    git -C "$FLEET" add -f docs/values.yaml
    local before; before="$(root_head)"

    run fleet_ship_manager --local -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"REFUSED"* ]]
    [[ "$output" == *"docs/values.yaml"* ]]
    [ "$(root_head)" = "$before" ]

    # POSITIVE CONTROL: unstage it and the same root commits.
    git -C "$FLEET" reset -q -- docs/values.yaml
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF "docs/ok.md" <<<"$(tracked)"
}

@test "the stager's own verifier refuses a staged path under the folder that is not enumerated" {
    # Defence in depth, asked of the stager directly: the manager's plan
    # refuses first, so a test through the manager alone never reaches this.
    mk_fleet on
    doc docs/ok.md
    doc docs/values.yaml "secret: x"
    git -C "$FLEET" add -f docs/values.yaml
    local before; before="$(root_head)"

    run _fleet_root_commit_coordination "$FLEET" "chore(fleet): test"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ABORTED: non-coordination files staged at the root: docs/values.yaml"* ]]
    [ "$(root_head)" = "$before" ]
    # What the user staged is still staged; what this run staged is undone.
    [ "$(git -C "$FLEET" diff --cached --name-only)" = "docs/values.yaml" ]

    # POSITIVE CONTROL: without the stray file the same call commits.
    git -C "$FLEET" reset -q -- docs/values.yaml
    run _fleet_root_commit_coordination "$FLEET" "chore(fleet): test"
    [ "$status" -eq 0 ]
    grep -qxF "docs/ok.md" <<<"$(tracked)"
}

# --- 4. the .gitignore block ----------------------------------------------------

@test "the block shows git what the stager adds: the operator's own 'git add .' stages nothing the verifier refuses" {
    mk_fleet on
    git -C "$FLEET" config core.ignorecase false   # match as Linux does
    doc docs/ok.md
    doc docs/deep/shot.PNG
    doc docs/values.yaml
    doc docs/.env.md
    doc docs/.cache/x.md
    doc stray.txt

    git -C "$FLEET" add . 2>/dev/null || true
    local staged
    staged="$(git -C "$FLEET" diff --cached --name-only | sort)"
    [ "$staged" = "$(printf '%s\n' docs/deep/shot.PNG docs/ok.md | sort)" ]

    # ...so the manager commits them instead of refusing.
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF "docs/ok.md" <<<"$(tracked)"
}

@test "the block converges: a carrying root reads current on the next run" {
    mk_fleet off
    doc docs/a.md
    printf '  carry_docs: true\n' >> "$FLEET/manifest.fleet.config.yaml"
    [ "$(_fleet_gitignore_decision "$FLEET")" = "stale" ]

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qF 'manifest carried documentation' "$FLEET/.gitignore"
    [ "$(_fleet_gitignore_decision "$FLEET")" = "current" ]

    run fleet_ship_manager --dry-run
    [[ "$output" == *"nothing to commit or push"* ]]
}

@test "switching the key off removes the block and restores the previous .gitignore byte for byte" {
    mk_fleet off
    local before; before="$(cat "$FLEET/.gitignore")"
    doc docs/a.md
    printf '  carry_docs: true\n' >> "$FLEET/manifest.fleet.config.yaml"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(cat "$FLEET/.gitignore")" != "$before" ]

    sed -i.bak '/carry_docs/d' "$FLEET/manifest.fleet.config.yaml"
    rm -f "$FLEET/manifest.fleet.config.yaml.bak"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(cat "$FLEET/.gitignore")" = "$before" ]
    # The subtree is hidden again, which is the point of removing it.
    run git -C "$FLEET" check-ignore -q docs/new.md
    [ "$status" -eq 0 ]
}

@test "an operator's own re-include outside the block survives the block being added and removed" {
    mk_fleet off
    printf '!/RUNBOOK.md\n' >> "$FLEET/.gitignore"
    printf '  carry_docs: true\n' >> "$FLEET/manifest.fleet.config.yaml"
    run create_fleet_gitignore "$FLEET"
    [ "$status" -eq 0 ]
    grep -qxF '!/RUNBOOK.md' "$FLEET/.gitignore"
    grep -qF 'manifest carried documentation' "$FLEET/.gitignore"

    sed -i.bak '/carry_docs/d' "$FLEET/manifest.fleet.config.yaml"
    run create_fleet_gitignore "$FLEET"
    [ "$status" -eq 0 ]
    grep -qxF '!/RUNBOOK.md' "$FLEET/.gitignore"
    refute grep -qF 'manifest carried documentation' "$FLEET/.gitignore"
    # The block's own re-includes were NOT carried forward as operator lines.
    refute grep -qF '!/docs/' "$FLEET/.gitignore"
}

@test "fleet.coordination_files still refuses a directory with the key on" {
    mk_fleet on
    mkdir -p "$FLEET/runbooks"
    printf '  coordination_files:\n    - runbooks\n' >> "$FLEET/manifest.fleet.config.yaml"
    run _fleet_extra_coordination_files "$FLEET"
    [ -z "$(grep -vF WARN <<<"$output")" ]
    [[ "$output" == *"is a directory at the fleet root"* ]]
}

# --- 5. documents alone do not stamp ------------------------------------------

@test "D4: a commit of documents alone does not stamp a fleet version" {
    mk_fleet on semver
    echo "1.2.3" > "$FLEET/FLEET_VERSION"
    git -C "$FLEET" add -f -- FLEET_VERSION
    git -C "$FLEET" commit -q -m "v1.2.3"
    export MANIFEST_CLI_FLEET_VERSION="1.2.3"
    doc docs/a.md

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF "docs/a.md" <<<"$(tracked)"
    [ "$(cat "$FLEET/FLEET_VERSION")" = "1.2.3" ]
    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): update docs/a.md" ]
}

@test "CONTROL for D4: a coordination change beside the documents still stamps" {
    mk_fleet on semver
    echo "1.2.3" > "$FLEET/FLEET_VERSION"
    git -C "$FLEET" add -f -- FLEET_VERSION
    git -C "$FLEET" commit -q -m "v1.2.3"
    export MANIFEST_CLI_FLEET_VERSION="1.2.3"
    doc docs/a.md
    edit_config

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(cat "$FLEET/FLEET_VERSION")" = "1.2.4" ]
}

# --- the commit subject ---------------------------------------------------------

@test "a commit of many documents caps its subject and lists every file in the preview" {
    mk_fleet on
    local n
    for n in 1 2 3 4 5 6; do doc "docs/d$n.md"; done

    run fleet_ship_manager --dry-run
    [[ "$output" == *"would commit 6 files:"* ]]
    for n in 1 2 3 4 5 6; do [[ "$output" == *"      docs/d$n.md"* ]]; done

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): update docs/d1.md,docs/d2.md,docs/d3.md and 3 more" ]
    [ "$(tracked | grep -c '^docs/')" -eq 6 ]
}

@test "CONTROL: four files or fewer keep the plain comma list" {
    [ "$(_fleet_join_capped a b c d)" = "a,b,c,d" ]
    [ "$(_fleet_join_capped a b c d e)" = "a,b,c and 2 more" ]
    [ "$(_fleet_join_capped a)" = "a" ]
}

# --- D1: new fleets ---------------------------------------------------------------

@test "D1: both init skeletons declare carry_docs, so a new fleet carries docs from day one" {
    _generate_minimal_manifest "$SCRATCH/min.yaml" "f"
    _generate_full_manifest "$SCRATCH/full.yaml" "f"
    [ "$(yq e '.fleet.carry_docs' "$SCRATCH/min.yaml")" = "true" ]
    [ "$(yq e '.fleet.carry_docs' "$SCRATCH/full.yaml")" = "true" ]
}

# --- validate fleet -------------------------------------------------------------

@test "validate fleet prints what the root is not carrying, and the report does not fail it" {
    mk_fleet off
    doc docs/a.md
    doc RUNBOOK.md

    run fleet_validate
    [[ "$output" == *"Coordination root"* ]]
    [[ "$output" == *"docs/a.md — a document in the fleet docs folder, in no commit; set fleet.carry_docs: true"* ]]
    [[ "$output" == *"RUNBOOK.md — ignored here"* ]]
    local with_report="$status"

    # CONTROL: the same root without the stray files validates to the same
    # status and prints no such section, so the report neither fails a valid
    # root nor appears on a clean one.
    rm -rf "$FLEET/docs" "$FLEET/RUNBOOK.md"
    run fleet_validate
    [ "$status" -eq "$with_report" ]
    [[ "$output" != *"Coordination root"* ]]
}

# ---------------------------------------------------------------------------
# Found by the pre-commit steward review, 2026-11-29, each reproduced there
# before it was fixed here. Every one is a way for the three parties — the
# .gitignore block, the enumerator and the staged-set verifier — to disagree.
# ---------------------------------------------------------------------------

@test "a document git would QUOTE in line output is committed, not refused by the run that staged it" {
    # In line output git prints café.md as "caf\303\251.md". The verifier read
    # names that way and compared them with the enumerator's raw ones, so this
    # root previewed five files and then aborted its own commit.
    mk_fleet on
    doc "docs/café.md"
    doc 'docs/qu"o te.md'
    doc "docs/back\\slash.md"
    doc "docs/ok.md"

    run fleet_ship_manager --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"docs/café.md"* ]]

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    refute grep -qF "ABORTED" <<<"$output"
    # Compared NUL-separated, for the reason the fix exists.
    local committed
    committed="$(git -C "$FLEET" ls-files -z -- docs | tr '\0' '\n' | sort)"
    [ "$committed" = "$(printf '%s\n' "docs/back\\slash.md" "docs/café.md" "docs/ok.md" 'docs/qu"o te.md' | sort)" ]
}

@test "a secret-shaped name is not carried just because a document extension follows it" {
    mk_fleet on
    doc docs/ok.md
    doc docs/server.pem.md
    doc docs/id_rsa.txt
    doc docs/prod.env.txt
    doc docs/SERVER.KEY.MD
    doc docs/settings.local.yaml.md

    [ "$(_fleet_carried_docs "$FLEET")" = "docs/ok.md" ]
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(tracked | grep '^docs/')" = "docs/ok.md" ]
    [[ "$output" == *"docs/server.pem.md — in the carried folder, but is secret-shaped under its document extension"* ]]
}

@test "the secret shapes are ONE list: every shape is refused by the enumerator AND ignored by git, in both cases" {
    # The per-file rule and the .gitignore block each read
    # _fleet_secret_stem_globs. If either stopped, git would offer a file the
    # verifier refuses, or the root would carry one it should not.
    mk_fleet on
    # Case-sensitive matching, as on Linux. macOS sets core.ignorecase, which
    # would let a lower-case-only rule pass the upper-case half of this test.
    git -C "$FLEET" config core.ignorecase false
    doc docs/ok.md
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]

    local glob sample upper n=0
    while IFS= read -r glob; do
        [ -n "$glob" ] || continue
        sample="docs/${glob/\*/sample}.md"
        # Upper-case STEM, lower-case extension: the document rule matches it
        # outright, so only a case-blind secret rule can hide it again. (With
        # the extension upper-cased too, a lower-case-only document rule would
        # have left the file ignored and this half would prove nothing.)
        upper="docs/$(tr '[:lower:]' '[:upper:]' <<<"${glob/\*/sample}").md"
        for f in "$sample" "$upper"; do
            doc "$f"
            _fleet_docs_file_check "$f"
            [[ "$_MANIFEST_CLI_FLEET_NAME_CHECK_REASON" == "is secret-shaped under its document extension"* ]] \
                || { echo "enumerator accepts $f" >&2; return 1; }
            git -C "$FLEET" check-ignore -q -- "$f" || { echo "git does not ignore $f" >&2; return 1; }
            n=$((n + 1))
        done
    done < <(_fleet_secret_stem_globs)
    # The loop ran: fifteen shapes, two spellings each.
    [ "$n" -eq 30 ]
    # POSITIVE CONTROL: an ordinary document beside them is visible to git.
    doc docs/plain.md
    run git -C "$FLEET" check-ignore -q -- docs/plain.md
    [ "$status" -ne 0 ]
}

@test "a hidden docs folder is refused, and is not un-ignored" {
    mk_fleet on
    printf 'docs:\n  fleet_root:\n    folder: ".docs"\n' >> "$FLEET/manifest.fleet.config.yaml"
    doc .docs/a.md
    [[ "$(_fleet_docs_folder_reject_reason "$FLEET" .docs)" == "is hidden"* ]]

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    refute grep -qF '!/.docs/' "$FLEET/.gitignore"
    run git -C "$FLEET" check-ignore -q -- .docs/a.md
    [ "$status" -eq 0 ]
}

@test "a symlink and a nested clone under the folder are named in the block, so 'git add .' stages neither" {
    mk_fleet on
    doc docs/ok.md
    ln -s ok.md "$FLEET/docs/latest.md"
    mkdir -p "$FLEET/docs/vendor"
    git -C "$FLEET/docs/vendor" init -q -b main
    echo x > "$FLEET/docs/vendor/README.md"
    git -C "$FLEET/docs/vendor" add -A
    git -C "$FLEET/docs/vendor" commit -q -m "a clone"
    doc "docs/we[ir]d *name.md"
    ln -s ok.md "$FLEET/docs/li[n]k *.md"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF '/docs/latest.md' "$FLEET/.gitignore"
    grep -qxF '/docs/vendor/' "$FLEET/.gitignore"

    git -C "$FLEET" add . 2>/dev/null || true
    # Nothing new is staged: the two documents are committed, and git offers
    # neither link nor the clone.
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]
    # POSITIVE CONTROL: the glob-character document was carried, so the escaped
    # link rule beside it did not swallow it.
    local carried_names
    carried_names="$(git -C "$FLEET" ls-files -z -- docs | tr '\0' '\n')"
    grep -qxF "docs/we[ir]d *name.md" <<<"$carried_names"
    [ "$(_fleet_gitignore_decision "$FLEET")" = "current" ]
}

@test "CONTROL for the block: without the per-path lines git WOULD offer a symlink named like a document" {
    # What the lines are for, shown on git itself rather than assumed.
    mk_fleet on
    doc docs/ok.md
    run fleet_ship_manager --local -y
    ln -s ok.md "$FLEET/docs/latest.md"
    # The block on disk predates the link, so git offers it...
    run git -C "$FLEET" check-ignore -q -- docs/latest.md
    [ "$status" -ne 0 ]
    # ...the root reads stale, and the next run names it.
    [ "$(_fleet_gitignore_decision "$FLEET")" = "stale" ]
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    run git -C "$FLEET" check-ignore -q -- docs/latest.md
    [ "$status" -eq 0 ]
}

@test "a rule in a .gitignore further down still hides a document: the preview does not name what the apply cannot add" {
    # The plan forced its dry-run on any run that rewrites the root .gitignore.
    # docs/.gitignore is not that file, so the stager's plain add failed on
    # docs/drafts/wip.md after the preview, the subject and the outcome line had
    # all named it.
    mk_fleet off
    doc docs/a.md
    doc docs/drafts/wip.md
    printf 'drafts/\n' > "$FLEET/docs/.gitignore"
    printf '  carry_docs: true\n' >> "$FLEET/manifest.fleet.config.yaml"

    run fleet_ship_manager --dry-run
    [[ "$output" == *"would commit manifest.fleet.config.yaml,docs/a.md,.gitignore"* ]]
    refute grep -qF "wip.md" <<<"$(grep -A6 'would commit' <<<"$output")"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(head_files | sort)" = "$(printf '%s\n' .gitignore docs/a.md manifest.fleet.config.yaml | sort)" ]
    run git -C "$FLEET" log -1 --pretty=%s
    [ "$output" = "chore(fleet): update manifest.fleet.config.yaml,docs/a.md,.gitignore" ]
    # And the file left behind is named, with the rule that hides it.
    run fleet_ship_manager --dry-run
    [[ "$output" == *"docs/drafts/wip.md — set to be carried, but ignored by docs/.gitignore:1 (rule 'drafts/')"* ]]
}

@test "a document with a quoted name that the OPERATOR staged is accepted by the plan, not refused as a stray" {
    # The plan reads the index too, and read it in line output: a hand-staged
    # café.md arrived quoted, matched nothing on the list, and was refused.
    mk_fleet on
    doc "docs/café.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    echo more >> "$FLEET/docs/café.md"
    git -C "$FLEET" add -- "docs/café.md"

    run fleet_ship_manager --dry-run
    refute grep -qF "would REFUSE" <<<"$output"
    [[ "$output" == *"would commit docs/café.md"* ]]
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ -z "$(git -C "$FLEET" status --porcelain -- docs)" ]
}

# --- content: no private key is committed from a fleet root ----------------------

# A PEM header assembled at runtime, so this file holds no key material of its
# own for the repo's scan to find.
pem_header() { printf -- '-----BEGIN %s KEY-----\n' "PRIVATE"; }

@test "a document holding a private key is refused by the preview and by the apply, and nothing is committed" {
    mk_fleet on
    doc docs/ok.md
    { echo "# Notes"; pem_header; echo "MIIB..."; } > "$FLEET/docs/NOTES.md"
    local before; before="$(root_head)"

    run fleet_ship_manager --dry-run
    [[ "$output" == *"'-y' would REFUSE before any commit: private key material"* ]]
    [[ "$output" == *"docs/NOTES.md"* ]]

    run fleet_ship_manager --local -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"REFUSED: private key material"* ]]
    [ "$(root_head)" = "$before" ]
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]

    # POSITIVE CONTROL: the same root without the header commits both files.
    echo "# Notes" > "$FLEET/docs/NOTES.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF "docs/NOTES.md" <<<"$(tracked)"
}

@test "the stager refuses key material on its own, for every caller, and undoes only its own staging" {
    mk_fleet on
    doc docs/ok.md
    pem_header > "$FLEET/docs/key-notes.md"
    local before; before="$(root_head)"

    run _fleet_root_commit_coordination "$FLEET" "chore(fleet): test"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ABORTED: private key material (a PEM, OpenPGP or PuTTY header) in: docs/key-notes.md"* ]]
    [ "$(root_head)" = "$before" ]
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]
}

@test "a declared coordination file holding a key is refused too: the scan is not a documents-only rule" {
    mk_fleet off
    printf '  coordination_files:\n    - NOTES.md\n' >> "$FLEET/manifest.fleet.config.yaml"
    pem_header > "$FLEET/NOTES.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"private key material"* ]]
    refute grep -qxF "NOTES.md" <<<"$(tracked)"
}

@test "CONTROL: a key HEAD already holds does not block the root — it was pushed long ago" {
    # The repo path's rule, kept: refusing here would freeze every root that
    # committed a fixture key before this check existed.
    mk_fleet on
    mkdir -p "$FLEET/docs"
    pem_header > "$FLEET/docs/old.md"
    git -C "$FLEET" add -f docs/old.md
    git -C "$FLEET" commit -q -m "before the scan"
    echo "more" >> "$FLEET/docs/old.md"
    doc docs/ok.md

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF "docs/ok.md" <<<"$(tracked)"
}

# --- the docs site at a carrying root --------------------------------------------

@test "a carried docs site is its own five files and the workflow, never the folder" {
    # The first cut carried everything under the site folder minus secret-shaped
    # names: .npmrc, credentials.json, a deploy script and node_modules went
    # into the commit.
    mk_fleet on
    printf 'docs:\n  generate:\n    site: true\n' >> "$FLEET/manifest.fleet.config.yaml"
    local f
    for f in _config.yml index.md _layouts/default.html assets/css/manifest.css .gitignore; do
        mkdir -p "$FLEET/docs-site/$(dirname "$f")"; echo x > "$FLEET/docs-site/$f"
    done
    mkdir -p "$FLEET/.github/workflows" "$FLEET/docs-site/node_modules/p" "$FLEET/docs-site/.wrangler"
    echo x > "$FLEET/.github/workflows/manifest-docs-pages.yml"
    echo x > "$FLEET/.github/workflows/other.yml"
    echo x > "$FLEET/docs-site/.npmrc"
    echo x > "$FLEET/docs-site/credentials.json"
    echo x > "$FLEET/docs-site/deploy.sh"
    echo x > "$FLEET/docs-site/node_modules/p/index.js"
    echo x > "$FLEET/docs-site/.wrangler/account.json"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(tracked | grep -E '^(docs-site|\.github)/' | sort)" = "$(printf '%s\n' \
        .github/workflows/manifest-docs-pages.yml docs-site/.gitignore docs-site/_config.yml \
        docs-site/_layouts/default.html docs-site/assets/css/manifest.css docs-site/index.md | sort)" ]

    # ...and git offers the operator none of the rest.
    git -C "$FLEET" add . 2>/dev/null || true
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]
}

# ---------------------------------------------------------------------------
# Found by the steward's SECOND pass, on the corrections to its first.
# ---------------------------------------------------------------------------

# The names on the manager preview's "would commit a,b,c" line, sorted.
previewed_names() { sed -n 's/^  - fleet root: would commit //p' <<<"$1" | tr ',' '\n' | sort; }

@test "a .gitignore the operator edited still gets Manifest's own block, in place, and no other line changes" {
    # `preserved-stale` means the file is never regenerated. But the block
    # between the two markers is Manifest's, and leaving it stale let git offer
    # a new symlink to the operator's own `git add .`.
    mk_fleet off
    printf '\n# my own rule\n*.log\n' >> "$FLEET/.gitignore"
    [ "$(_fleet_gitignore_decision "$FLEET")" = "preserved-stale" ]
    doc docs/a.md
    printf '  carry_docs: true\n' >> "$FLEET/manifest.fleet.config.yaml"
    [ "$(_fleet_gitignore_decision "$FLEET")" = "preserved-block" ]

    run fleet_ship_manager --dry-run
    local previewed; previewed="$(previewed_names "$output")"
    grep -qxF "docs/a.md" <<<"$previewed"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"only Manifest's own carried-documentation block was updated"* ]]
    # The preview's list is the commit's list here too.
    [ "$(head_files | sort)" = "$previewed" ]
    grep -qF 'manifest carried documentation' "$FLEET/.gitignore"
    grep -qxF '# my own rule' "$FLEET/.gitignore"
    grep -qxF '*.log' "$FLEET/.gitignore"
    # Settled: the block is right, and the file is still the operator's.
    [ "$(_fleet_gitignore_decision "$FLEET")" = "preserved-stale" ]

    # A symlink arrives: only the block moves, and git no longer offers the link.
    ln -s a.md "$FLEET/docs/latest.md"
    [ "$(_fleet_gitignore_decision "$FLEET")" = "preserved-block" ]
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF '/docs/latest.md' "$FLEET/.gitignore"
    grep -qxF '*.log' "$FLEET/.gitignore"
    git -C "$FLEET" add . 2>/dev/null || true
    [ -z "$(git -C "$FLEET" diff --cached --name-only)" ]

    # Switching the key off removes the block and leaves the operator's lines.
    sed -i.bak '/carry_docs/d' "$FLEET/manifest.fleet.config.yaml"
    rm -f "$FLEET/manifest.fleet.config.yaml.bak"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    refute grep -qF 'manifest carried documentation' "$FLEET/.gitignore"
    grep -qxF '*.log' "$FLEET/.gitignore"
}

@test "CONTROL: an edited .gitignore with the key off is left exactly as it is" {
    mk_fleet off
    printf '\n# my own rule\n*.log\n' >> "$FLEET/.gitignore"
    local before; before="$(cat "$FLEET/.gitignore")"
    run create_fleet_gitignore "$FLEET"
    [[ "$output" == *".gitignore:preserved-stale"* ]]
    [ "$(cat "$FLEET/.gitignore")" = "$before" ]
}

@test "an operator's rule written AFTER the block can hide a document: the preview does not promise it" {
    mk_fleet on
    doc docs/a.md
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    # The operator appends a rule below Manifest's block; last match wins.
    printf '\n*.md\n' >> "$FLEET/.gitignore"
    doc docs/b.md
    doc docs/c.txt

    run fleet_ship_manager --dry-run
    local previewed; previewed="$(previewed_names "$output")"
    refute grep -qxF "docs/b.md" <<<"$previewed"
    grep -qxF "docs/c.txt" <<<"$previewed"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(head_files | sort)" = "$previewed" ]
    [[ "$output" == *"docs/b.md — set to be carried, but ignored by .gitignore:"* ]]
}

@test "a .gitignore change confined to the block does not stamp a fleet version" {
    # Adding a symlink under docs/ rewrites one line of the block. That is the
    # documents' bookkeeping; on a date fleet it used to bump the version.
    mk_fleet on semver
    echo "1.2.3" > "$FLEET/FLEET_VERSION"
    git -C "$FLEET" add -f -- FLEET_VERSION
    git -C "$FLEET" commit -q -m "v1.2.3"
    export MANIFEST_CLI_FLEET_VERSION="1.2.3"
    doc docs/a.md
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]

    ln -s a.md "$FLEET/docs/latest.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    # POSITIVE CONTROL: the run did commit the .gitignore.
    [ "$(head_files)" = ".gitignore" ]
    [ "$(cat "$FLEET/FLEET_VERSION")" = "1.2.3" ]
}

@test "CONTROL: a .gitignore change OUTSIDE the block still stamps" {
    mk_fleet on semver
    echo "1.2.3" > "$FLEET/FLEET_VERSION"
    git -C "$FLEET" add -f -- FLEET_VERSION
    git -C "$FLEET" commit -q -m "v1.2.3"
    export MANIFEST_CLI_FLEET_VERSION="1.2.3"
    # An operator re-include: carried forward, so it is a real change to the
    # part of the file that is not the block.
    printf '!/NOTES.md\n' >> "$FLEET/.gitignore"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [ "$(cat "$FLEET/FLEET_VERSION")" = "1.2.4" ]
}

@test "the per-file rule is as wide as the block's: a secret shape with MORE after it is not enumerated" {
    # The block renders `<shape>.*`. The rule matched only the name minus its
    # last extension, so id_ed25519.pub.md was enumerated here and hidden
    # there, and the outcome line named a file the commit did not hold.
    mk_fleet on
    git -C "$FLEET" config core.ignorecase false
    doc docs/ok.md
    doc docs/id_ed25519.pub.md
    doc docs/server.pem.backup.txt
    doc docs/prod.env.2024.md

    [ "$(_fleet_carried_docs "$FLEET")" = "docs/ok.md" ]
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    refute grep -qF "id_ed25519" <<<"$(grep 'committed' <<<"$output")"
    [ "$(tracked | grep '^docs/')" = "docs/ok.md" ]
    # And git agrees with the enumerator about each one.
    local f
    for f in docs/id_ed25519.pub.md docs/server.pem.backup.txt docs/prod.env.2024.md; do
        git -C "$FLEET" check-ignore -q -- "$f" || { echo "git offers $f" >&2; return 1; }
    done
}

@test "an OpenPGP private key block is key material too" {
    mk_fleet on
    doc docs/ok.md
    printf -- '-----BEGIN PGP %s KEY BLOCK-----\n\nlQOYBF...\n' "PRIVATE" > "$FLEET/docs/pgp.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"private key material"* ]]
    [[ "$output" == *"docs/pgp.md"* ]]
    refute grep -qxF "docs/pgp.md" <<<"$(tracked)"
}

@test "a SECOND key added to a file that already holds one is refused: the test is a count, not a yes or no" {
    mk_fleet on
    mkdir -p "$FLEET/docs"
    pem_header > "$FLEET/docs/keys.md"
    git -C "$FLEET" add -f docs/keys.md
    git -C "$FLEET" commit -q -m "before the scan"
    # CONTROL first: an edit that adds no key is not refused.
    echo "a note" >> "$FLEET/docs/keys.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]

    pem_header >> "$FLEET/docs/keys.md"
    run fleet_ship_manager --local -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"private key material"* && "$output" == *"docs/keys.md"* ]]
}

@test "CONTROL: renaming a file whose key HEAD already holds is not a new key" {
    mk_fleet on
    mkdir -p "$FLEET/docs"
    pem_header > "$FLEET/docs/old-name.md"
    git -C "$FLEET" add -f docs/old-name.md
    git -C "$FLEET" commit -q -m "before the scan"
    mv "$FLEET/docs/old-name.md" "$FLEET/docs/new-name.md"

    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    grep -qxF "docs/new-name.md" <<<"$(tracked)"
    refute grep -qxF "docs/old-name.md" <<<"$(tracked)"
}

# ---------------------------------------------------------------------------
# Found by the steward's THIRD pass: a block that has lost its closing marker.
# ---------------------------------------------------------------------------

@test "a .gitignore whose documentation block has lost its closing marker is never rewritten, and nothing under it is lost" {
    # Read as a block-to-end-of-file, the operator's own lines below the marker
    # vanished from the comparison, the file compared equal to canonical and was
    # regenerated — deleting an exclusion and committing the file it excluded.
    mk_fleet on
    doc docs/a.md
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    printf '/docs/private/\n' >> "$FLEET/.gitignore"
    sed -i.bak '/^# <<< manifest carried documentation$/d' "$FLEET/.gitignore"
    rm -f "$FLEET/.gitignore.bak"
    git -C "$FLEET" add -- .gitignore
    git -C "$FLEET" commit -q -m "operator edit"
    local before; before="$(cat "$FLEET/.gitignore")"
    doc docs/private/plan.md
    doc docs/b.md

    [ "$(_fleet_gitignore_decision "$FLEET")" = "preserved-stale" ]
    run fleet_ship_manager --local -y
    [ "$status" -eq 0 ]
    [[ "$output" == *"opens Manifest's carried-documentation block and never closes it"* ]]
    [ "$(cat "$FLEET/.gitignore")" = "$before" ]
    refute grep -qxF "docs/private/plan.md" <<<"$(tracked)"
    # POSITIVE CONTROL: the run still commits what the file as written allows.
    grep -qxF "docs/b.md" <<<"$(tracked)"
}

@test "the block helpers treat an unclosed block as the operator's text: nothing replaced, nothing appended, nothing skipped" {
    local f="$SCRATCH/trunc.gitignore" closed="$SCRATCH/closed.gitignore"
    printf '%s\n' '/*' "$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN" '!/docs/' '!/KEEP.md' '/docs/private/' > "$f"
    printf '%s\n' '/*' "$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_BEGIN" '!/docs/' "$_MANIFEST_CLI_FLEET_GITIGNORE_DOCS_END" '!/KEEP.md' > "$closed"

    _fleet_gitignore_block_is_truncated "$f"
    run _fleet_gitignore_block_is_truncated "$closed"
    [ "$status" -ne 0 ]

    [ "$(_fleet_gitignore_with_block "NEW" < "$f")" = "$(cat "$f")" ]
    [ -z "$(_fleet_gitignore_block_of "$f")" ]
    # The lines under the open marker are seen: KEEP.md is carried forward and
    # the exclusion survives normalisation.
    [[ "$(_fleet_gitignore_variable_include_names "$f")" == *"KEEP.md"* ]]
    grep -qxF '/docs/private/' <<<"$(_fleet_gitignore_normalize < "$f")"

    # CONTROL: a closed block IS replaced in place, and its lines are skipped.
    [ "$(_fleet_gitignore_with_block "NEW" < "$closed")" = "$(printf '%s\n' '/*' 'NEW' '!/KEEP.md')" ]
    [ "$(_fleet_gitignore_variable_include_names "$closed")" = "KEEP.md" ]
    refute grep -qF 'docs' <<<"$(_fleet_gitignore_normalize < "$closed")"
}
