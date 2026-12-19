#!/usr/bin/env bats

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    HOME="$SCRATCH/home"
    mkdir -p "$HOME" "$SCRATCH/work"
    export HOME
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

run_manifest() {
    cd "$SCRATCH/work"
    run "$TEST_REPO_ROOT/scripts/manifest-cli.sh" "$@"
}

write_plan() {
    cat > "$SCRATCH/work/manifest.fleet.plan.yaml" <<'YAML'
plan:
  schema_version: "1"
  root: "/tmp/example"
fleet:
  name: "test-fleet"
entries:
  - name: "plain"
    kind: "plain_dir"
    source_path: "plain"
    target_path: "plain"
    action: "init"
    type: "service"
    has_git: false
    remote_url: ""
    branch: "main"
    version: "0.0.0"
    submodule: false
YAML
}

@test "plan fleet defaults to dry-run and writes no plan file" {
    mkdir -p "$SCRATCH/work/services/api"
    git -C "$SCRATCH/work/services/api" init -q

    run_manifest plan fleet

    [ "$status" -eq 0 ]
    [[ "$output" == *"Dry run - manifest plan fleet"* ]]
    [[ "$output" == *"Would write:"*"manifest.fleet.plan.yaml"* ]]
    [[ "$output" == *"No changes written. Re-run with -y or --yes to apply."* ]]
    [ ! -f "$SCRATCH/work/manifest.fleet.plan.yaml" ]
}

@test "plan fleet --yes writes manifest.fleet.plan.yaml" {
    mkdir -p "$SCRATCH/work/services/api"
    git -C "$SCRATCH/work/services/api" init -q

    run_manifest plan fleet --yes --name test-fleet

    [ "$status" -eq 0 ]
    [ -f "$SCRATCH/work/manifest.fleet.plan.yaml" ]
    grep -q 'name: "test-fleet"' "$SCRATCH/work/manifest.fleet.plan.yaml"
    grep -q 'action: "track"' "$SCRATCH/work/manifest.fleet.plan.yaml"
}

@test "plan fleet -y and --yes are compatible aliases" {
    mkdir -p "$SCRATCH/work/services/api"
    git -C "$SCRATCH/work/services/api" init -q

    run_manifest plan fleet -y --yes --name test-fleet

    [ "$status" -eq 0 ]
    [ -f "$SCRATCH/work/manifest.fleet.plan.yaml" ]
}

@test "plan and reconcile accept the standard apply spellings" {
    local flag
    for flag in -y --yes; do
        run_manifest plan fleet "$flag" --force --name test-fleet
        [ "$status" -eq 0 ]
        [ -f "$SCRATCH/work/manifest.fleet.plan.yaml" ]
        mkdir -p "$SCRATCH/work/plain"
        write_plan
        run_manifest reconcile fleet "$flag"
        [ "$status" -eq 0 ]
        [ -d "$SCRATCH/work/plain/.git" ]
        rm -rf "$SCRATCH/work/plain" "$SCRATCH/work/manifest.fleet.config.yaml"
    done
}

@test "adoption commands reject preview combined with every apply spelling in either order" {
    local command flag
    for command in plan reconcile; do
        for flag in -y --yes; do
            run_manifest "$command" fleet --dry-run "$flag"
            [ "$status" -eq 1 ]
            [[ "$output" == *"Cannot combine --dry-run"* ]]
            run_manifest "$command" fleet "$flag" --dry-run
            [ "$status" -eq 1 ]
        done
    done
    [ ! -f "$SCRATCH/work/manifest.fleet.plan.yaml" ]
    [ ! -f "$SCRATCH/work/manifest.fleet.config.yaml" ]
}

@test "reconcile fleet defaults to dry-run and does not initialize plain dirs" {
    mkdir -p "$SCRATCH/work/plain"
    write_plan

    run_manifest reconcile fleet

    [ "$status" -eq 0 ]
    [[ "$output" == *"Dry run - manifest reconcile fleet"* ]]
    [[ "$output" == *"init repos:"*"1"* ]]
    [[ "$output" == *"Validation: passed"* ]]
    [[ "$output" == *"No changes written. Re-run with -y or --yes to apply."* ]]
    [ ! -d "$SCRATCH/work/plain/.git" ]
    [ ! -f "$SCRATCH/work/manifest.fleet.config.yaml" ]
}

@test "reconcile fleet -y initializes plain dir and tracks it" {
    mkdir -p "$SCRATCH/work/plain"
    write_plan

    run_manifest reconcile fleet -y

    [ "$status" -eq 0 ]
    [ -d "$SCRATCH/work/plain/.git" ]
    [ -f "$SCRATCH/work/manifest.fleet.config.yaml" ]
    grep -q '^  plain:' "$SCRATCH/work/manifest.fleet.config.yaml"
}

@test "reconcile fleet -y --commit succeeds when --push was not requested" {
    # Regression: the push step was written `[[ "$push" == "true" ]] && git push || return 1`.
    # In that shape the `||` arm fires when the CONDITION is false, so committing
    # WITHOUT --push returned 1 — reporting failure for a run that did everything
    # asked of it. --commit requires -y; --push is deliberately omitted here,
    # which is precisely the path that used to fail.
    mkdir -p "$SCRATCH/work/plain"
    git -C "$SCRATCH/work" init -q
    git -C "$SCRATCH/work" config user.email "test@example.com"
    git -C "$SCRATCH/work" config user.name "Test"
    write_plan

    run_manifest reconcile fleet -y --commit

    [ "$status" -eq 0 ]
    [ -f "$SCRATCH/work/manifest.fleet.config.yaml" ]
    # The commit was actually made, so a green exit is not a no-op.
    local subjects
    subjects="$(git -C "$SCRATCH/work" log --pretty=%s)"
    grep -q 'Reconcile fleet adoption plan' <<<"$subjects"
}

@test "reconcile fleet --yes behaves like -y" {
    mkdir -p "$SCRATCH/work/plain"
    write_plan

    run_manifest reconcile fleet --yes

    [ "$status" -eq 0 ]
    [ -d "$SCRATCH/work/plain/.git" ]
    grep -q '^  plain:' "$SCRATCH/work/manifest.fleet.config.yaml"
}

@test "mutation ladder rejects commit push and force without prerequisites" {
    mkdir -p "$SCRATCH/work/plain"
    write_plan

    run_manifest reconcile fleet --commit
    [ "$status" -ne 0 ]
    [[ "$output" == *"--commit requires -y/--yes"* ]]

    run_manifest reconcile fleet -y --push
    [ "$status" -ne 0 ]
    [[ "$output" == *"--push requires --commit"* ]]

    run_manifest reconcile fleet --force
    [ "$status" -ne 0 ]
    [[ "$output" == *"--force requires -y/--yes"* ]]
}

@test "reconcile fleet blocks target collisions" {
    mkdir -p "$SCRATCH/work/plain" "$SCRATCH/work/existing"
    write_plan
    yq e '.entries[0].target_path = "existing"' -i "$SCRATCH/work/manifest.fleet.plan.yaml"

    run_manifest reconcile fleet

    [ "$status" -ne 0 ]
    [[ "$output" == *"target already exists: existing"* ]]
    [[ "$output" == *"Validation: failed"* ]]
}

@test "reconcile fleet blocks nested active target paths" {
    mkdir -p "$SCRATCH/work/a" "$SCRATCH/work/a/b"
    cat > "$SCRATCH/work/manifest.fleet.plan.yaml" <<'YAML'
fleet:
  name: "test-fleet"
entries:
  - name: "a"
    kind: "plain_dir"
    source_path: "a"
    target_path: "a"
    action: "init"
  - name: "b"
    kind: "plain_dir"
    source_path: "a/b"
    target_path: "a/b"
    action: "init"
YAML

    run_manifest reconcile fleet

    [ "$status" -ne 0 ]
    [[ "$output" == *"Plan selects nested target paths"* ]]
}

@test "plan fleet detects gitmodules as adopt_submodule entries" {
    mkdir -p "$SCRATCH/work/shell/infra"
    git -C "$SCRATCH/work/shell" init -q
    cat > "$SCRATCH/work/shell/.gitmodules" <<'GITMODULES'
[submodule "infra"]
	path = infra
	url = https://example.invalid/infra.git
GITMODULES

    run_manifest plan fleet -y

    [ "$status" -eq 0 ]
    grep -q 'kind: "submodule"' "$SCRATCH/work/manifest.fleet.plan.yaml"
    grep -q 'action: "adopt_submodule"' "$SCRATCH/work/manifest.fleet.plan.yaml"
}

@test "reconcile fleet blocks adopt_submodule unless explicitly opted in" {
    mkdir -p "$SCRATCH/work/shell/infra"
    git -C "$SCRATCH/work/shell" init -q
    git -C "$SCRATCH/work/shell" config user.email test@example.invalid
    git -C "$SCRATCH/work/shell" config user.name Test
    cat > "$SCRATCH/work/shell/.gitmodules" <<'GITMODULES'
[submodule "infra"]
	path = infra
	url = https://example.invalid/infra.git
GITMODULES
    git -C "$SCRATCH/work/shell" add .gitmodules
    git -C "$SCRATCH/work/shell" commit -m "add gitmodules" >/dev/null
    cat > "$SCRATCH/work/manifest.fleet.plan.yaml" <<'YAML'
fleet:
  name: "test-fleet"
entries:
  - name: "infra"
    kind: "submodule"
    source_path: "shell/infra"
    target_path: "infra"
    action: "adopt_submodule"
    remote_url: "https://example.invalid/infra.git"
    parent_path: "shell"
    submodule_name: "infra"
YAML

    run_manifest reconcile fleet

    [ "$status" -ne 0 ]
    [[ "$output" == *"uses adopt_submodule; pass --adopt-submodules"* ]]
}

@test "reconcile fleet adopts nested submodule using parent-relative git rm path" {
    git init -q "$SCRATCH/infra-src"
    git -C "$SCRATCH/infra-src" config user.email test@example.invalid
    git -C "$SCRATCH/infra-src" config user.name Test
    echo "infra" > "$SCRATCH/infra-src/README.md"
    git -C "$SCRATCH/infra-src" add README.md
    git -C "$SCRATCH/infra-src" commit -m "seed infra" >/dev/null
    git clone --bare "$SCRATCH/infra-src" "$SCRATCH/infra.git" >/dev/null 2>&1

    mkdir -p "$SCRATCH/work/shell"
    git -C "$SCRATCH/work/shell" init -q
    git -C "$SCRATCH/work/shell" config user.email test@example.invalid
    git -C "$SCRATCH/work/shell" config user.name Test
    git -C "$SCRATCH/work/shell" -c protocol.file.allow=always submodule add "$SCRATCH/infra.git" infra >/dev/null
    git -C "$SCRATCH/work/shell" commit -m "add infra submodule" >/dev/null

    cat > "$SCRATCH/work/manifest.fleet.plan.yaml" <<YAML
fleet:
  name: "test-fleet"
entries:
  - name: "infra"
    kind: "submodule"
    source_path: "shell/infra"
    target_path: "standalone/infra"
    action: "adopt_submodule"
    type: "service"
    remote_url: "$SCRATCH/infra.git"
    branch: "main"
    submodule: true
    parent_path: "shell"
    submodule_name: "infra"
YAML

    run_manifest reconcile fleet -y --adopt-submodules

    [ "$status" -eq 0 ]
    [ -d "$SCRATCH/work/standalone/infra/.git" ]
    [ -f "$SCRATCH/work/manifest.fleet.config.yaml" ]
    grep -q '^  infra:' "$SCRATCH/work/manifest.fleet.config.yaml"
    local porcelain
    porcelain="$(git -C "$SCRATCH/work/shell" status --porcelain)"
    grep -q 'infra' <<<"$porcelain"
    [ ! -e "$SCRATCH/work/shell/infra" ]
}

# TRACKER §2, found by the review of 2026-12-18. A member whose origin carries a
# password had it written into manifest.fleet.plan.yaml by `plan fleet -y`, and
# from there into manifest.fleet.config.yaml by `reconcile fleet -y`. Both
# files sit at the fleet root, and a root release commits them. The password
# is assembled at runtime, so no credentialed URL is committed here.
_cred_member() {
    local member="$SCRATCH/work/services/api"
    mkdir -p "$member"
    git -C "$member" init -q
    git -C "$member" remote add origin "$1"
}

_fleet_cred_url()   { printf 'https://%s:%s@git.example.invalid/acme/api.git' "deploy" "s3cretvalue42"; }
_fleet_plain_url()  { printf 'https://git.example.invalid/acme/api.git'; }

@test "plan and reconcile write a member origin without its password (§2)" {
    _cred_member "$(_fleet_cred_url)"
    # Control: the member's origin does carry the password.
    local stored; stored="$(git -C "$SCRATCH/work/services/api" remote get-url origin)"
    grep -Fq 's3cretvalue42' <<<"$stored"

    run_manifest plan fleet --yes --name test-fleet
    [ "$status" -eq 0 ]
    refute grep -Fq 's3cretvalue42' "$SCRATCH/work/manifest.fleet.plan.yaml"
    grep -Fq "remote_url: \"$(_fleet_plain_url)\"" "$SCRATCH/work/manifest.fleet.plan.yaml"

    run_manifest reconcile fleet -y
    [ "$status" -eq 0 ]
    [ -f "$SCRATCH/work/manifest.fleet.config.yaml" ]
    refute grep -Fq 's3cretvalue42' "$SCRATCH/work/manifest.fleet.config.yaml"
    grep -Fq "url: \"$(_fleet_plain_url)\"" "$SCRATCH/work/manifest.fleet.config.yaml"
}

@test "plan and reconcile keep a plain member origin as it is (positive control)" {
    _cred_member "$(_fleet_plain_url)"

    run_manifest plan fleet --yes --name test-fleet
    [ "$status" -eq 0 ]
    grep -Fq "remote_url: \"$(_fleet_plain_url)\"" "$SCRATCH/work/manifest.fleet.plan.yaml"

    run_manifest reconcile fleet -y
    [ "$status" -eq 0 ]
    grep -Fq "url: \"$(_fleet_plain_url)\"" "$SCRATCH/work/manifest.fleet.config.yaml"
}

@test "reconcile strips a password that a plan file already holds (§2)" {
    # A plan written by an earlier version still carries it; reconcile is the
    # writer of the committed config, so it strips on its own account.
    _cred_member "$(_fleet_cred_url)"
    cat > "$SCRATCH/work/manifest.fleet.plan.yaml" <<YAML
plan:
  schema_version: "1"
  root: "$SCRATCH/work"
fleet:
  name: "test-fleet"
entries:
  - name: "api"
    kind: "git_repo"
    source_path: "services/api"
    target_path: "services/api"
    action: "track"
    type: "service"
    has_git: true
    remote_url: "$(_fleet_cred_url)"
    branch: "main"
    version: "0.0.0"
    submodule: false
YAML
    # Control: the plan carries the password.
    grep -Fq 's3cretvalue42' "$SCRATCH/work/manifest.fleet.plan.yaml"

    run_manifest reconcile fleet -y
    [ "$status" -eq 0 ]
    [ -f "$SCRATCH/work/manifest.fleet.config.yaml" ]
    grep -q '^  api:' "$SCRATCH/work/manifest.fleet.config.yaml"
    refute grep -Fq 's3cretvalue42' "$SCRATCH/work/manifest.fleet.config.yaml"
    grep -Fq "url: \"$(_fleet_plain_url)\"" "$SCRATCH/work/manifest.fleet.config.yaml"
}
