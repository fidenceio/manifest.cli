#!/usr/bin/env bats

load 'helpers/setup'

setup() {
    SCRATCH="$(mk_scratch)"
    FLEET_DIR="$SCRATCH/fleet"
    GROUP_DIR="$FLEET_DIR/teams/payments"
    mkdir -p "$GROUP_DIR/api" "$FLEET_DIR/web"
    unset MANIFEST_CLI_FLEET_ROOT MANIFEST_CLI_FLEET_CONFIG_FILENAME
    load_modules core/manifest-config.sh fleet/manifest-fleet.sh core/manifest-init.sh
    printf 'fleet:\n  name: platform\n' > "$FLEET_DIR/manifest.fleet.config.yaml"
    printf 'fleet:\n  name: payments\n' > "$GROUP_DIR/manifest.fleet.config.yaml"
    git -C "$GROUP_DIR" init -q
    git -C "$GROUP_DIR/api" init -q
    git -C "$FLEET_DIR/web" init -q
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

@test "fleet root lookup skips a legacy member override and resolves the same group in both readers" {
    printf 'team: payments\n' > "$GROUP_DIR/api/manifest.fleet.config.yaml"

    run find_fleet_root "$GROUP_DIR/api"
    [ "$status" -eq 0 ]
    [ "$output" = "$(cd "$GROUP_DIR" && pwd -P)" ]

    run _manifest_config_find_fleet_root "$GROUP_DIR/api"
    [ "$status" -eq 0 ]
    [ "$output" = "$(cd "$GROUP_DIR" && pwd -P)" ]
}

@test "fleet discovery omits group roots and their repos but discovers the same repos from the group" {
    run discover_fleet_repos "$FLEET_DIR" 5
    [ "$status" -eq 0 ]
    [[ "$output" == *$'web\tweb\t'* ]]
    refute grep -E $'\tteams/payments(/api)?\t' <<< "$output"

    run discover_all_directories "$FLEET_DIR" 5
    [ "$status" -eq 0 ]
    [[ "$output" == *$'web\tweb\t'* ]]
    refute grep -E $'\tteams/payments(/api)?\t' <<< "$output"

    run discover_fleet_repos "$GROUP_DIR" 5
    [ "$status" -eq 0 ]
    [[ "$output" == *$'api\tapi\t'* ]]
}

@test "fleet root lookup refuses to cross a malformed group definition" {
    printf 'fleet: [\n' > "$GROUP_DIR/manifest.fleet.config.yaml"

    run _manifest_config_find_fleet_root "$GROUP_DIR/api"
    [ "$status" -eq 2 ]
    [[ "$output" == *'Cannot read fleet definition'* ]]
    [[ "$output" == *'/teams/payments/manifest.fleet.config.yaml'* ]]
    [[ "$output" == *'YAML error:'* ]]
}

@test "forced fleet mode below an unreadable group definition stays off and names that file, not a missing one" {
    printf 'fleet: [\n' > "$GROUP_DIR/manifest.fleet.config.yaml"
    cd "$GROUP_DIR/api"
    MANIFEST_CLI_FLEET_MODE=true
    run is_fleet_mode_enabled
    [ "$status" -ne 0 ]
    [[ "$output" == *'Cannot read fleet definition'* ]]
    [[ "$output" != *'no manifest.fleet.config.yaml found'* ]]
}

@test "a fleet definition with no content, or a bare fleet key, is still a root; a scalar fleet value is refused" {
    local group shape
    group="$(cd "$GROUP_DIR" && pwd -P)"
    for shape in '' '\n\n' '# a fleet root\n' 'fleet:\n'; do
        printf "$shape" > "$GROUP_DIR/manifest.fleet.config.yaml"
        run _manifest_config_find_fleet_root "$GROUP_DIR/api"
        [ "$status" -eq 0 ]
        [ "$output" = "$group" ]
    done

    local reason
    for shape in 'fleet: payments\n' 'fleet: [a, b]\n' 'fleet: {}\n---\nfleet: {}\n' '[fleet]\n'; do
        printf "$shape" > "$GROUP_DIR/manifest.fleet.config.yaml"
        run _manifest_config_find_fleet_root "$GROUP_DIR/api"
        [ "$status" -eq 2 ]
        [[ "$output" == *'Cannot read fleet definition'* ]]
        case "$shape" in
            *---*)       reason='more than one YAML document' ;;
            *'[a, b]'*) reason='fleet key is a list' ;;
            fleet:*)     reason='fleet key is a single value' ;;
            *)           reason='not a map of keys' ;;
        esac
        [[ "$output" == *"$reason"* ]] || { echo "shape $shape: $output" >&2; return 1; }
        [[ "$output" == *'Fix: give it a top-level map'* ]]
    done
}

@test "a legacy roster cannot list a group manager or a group repo as its own member" {
    local path want
    for path in teams/payments teams/payments/api; do
        printf '# SELECT\tNAME\tPATH\tHAS_GIT\tBRANCH\ntrue\tmember\t%s\ttrue\tmain\n' "$path" > "$FLEET_DIR/manifest.fleet.tsv"
        run load_fleet_config "$FLEET_DIR"
        [ "$status" -ne 0 ]
        want='is inside group'
        [[ "$path" == */api ]] || want='is itself a group root'
        [[ "$output" == *"$want"* ]]
    done

    printf '# SELECT\tNAME\tPATH\tHAS_GIT\tBRANCH\ntrue\tweb\tweb\ttrue\tmain\n' > "$FLEET_DIR/manifest.fleet.tsv"
    run load_fleet_config "$FLEET_DIR"
    [ "$status" -eq 0 ]
}

@test "a member whose fleet definition is empty or comments-only is refused with that cause and its remedy" {
    printf '# SELECT\tNAME\tPATH\tHAS_GIT\tBRANCH\ntrue\tweb\tweb\ttrue\tmain\n' > "$FLEET_DIR/manifest.fleet.tsv"
    local body
    for body in '' '# left over from an old init\n\n'; do
        printf "$body" > "$FLEET_DIR/web/manifest.fleet.config.yaml"
        run load_fleet_config "$FLEET_DIR"
        [ "$status" -ne 0 ]
        [[ "$output" == *"/web' is itself a group root"* ]] || { echo "body '$body': $output" >&2; return 1; }
        [[ "$output" == *'empty or holds only comments'* ]] || { echo "body '$body': $output" >&2; return 1; }
        [[ "$output" == *'delete'*'manifest.fleet.config.yaml'* ]] || { echo "body '$body': $output" >&2; return 1; }
        # Only the commands that load the members stop; plan fleet runs and leaves it out.
        [[ "$output" == *"Commands that load this fleet's members"*"stop until it is resolved"* ]] || { echo "body '$body': $output" >&2; return 1; }
        [[ "$output" == *"'manifest plan fleet' leaves it out"* ]] || { echo "body '$body': $output" >&2; return 1; }
        [[ "$output" != *'Every command'* ]] || { echo "body '$body': $output" >&2; return 1; }
    done

    # A definition with content keeps the general message, without the empty-file cause.
    printf 'fleet:\n  name: web\n' > "$FLEET_DIR/web/manifest.fleet.config.yaml"
    run load_fleet_config "$FLEET_DIR"
    [ "$status" -ne 0 ]
    [[ "$output" == *'is itself a group root'* ]]
    [[ "$output" != *'empty or holds only comments'* ]]
}

@test "a refused roster cannot leave the fleet marked ready for the next action" {
    cd "$FLEET_DIR"
    printf '# SELECT\tNAME\tPATH\tHAS_GIT\tBRANCH\ntrue\tapi\tteams/payments/api\ttrue\tmain\n' > manifest.fleet.tsv
    refute load_fleet_config "$FLEET_DIR"
    run _fleet_require_initialized ship
    [ "$status" -ne 0 ]
    [[ "$output" == *'is inside group'* ]]
    # The user is standing in the fleet, so no advice to go and find one.
    [[ "$output" == *"Command 'ship' stopped: resolve the problem above"* ]]
    [[ "$output" != *'requires fleet mode'* ]]
    [[ "$output" != *'Run from a directory containing'* ]]
}

@test "the requires-fleet-mode advice is given outside a fleet, and not below an unreadable definition" {
    local outside="$SCRATCH/outside"
    mkdir -p "$outside"
    cd "$outside"
    unset MANIFEST_CLI_FLEET_ACTIVE
    run _fleet_require_initialized validate
    [ "$status" -ne 0 ]
    [[ "$output" == *"Command 'validate' requires fleet mode"* ]]
    [[ "$output" == *'Run from a directory containing'* ]]

    printf 'fleet: [\n' > "$GROUP_DIR/manifest.fleet.config.yaml"
    cd "$GROUP_DIR/api"
    run _fleet_require_initialized validate
    [ "$status" -ne 0 ]
    [[ "$output" == *'Cannot read fleet definition'* ]]
    [[ "$output" == *"Command 'validate' stopped: resolve the problem above"* ]]
    [[ "$output" != *'requires fleet mode'* ]]
}

@test "fleet init refuses a stale roster before creating manager or group files" {
    cd "$FLEET_DIR"
    printf '# SELECT\tNAME\tPATH\tHAS_GIT\tBRANCH\ntrue\tapi\tteams/payments/api\ttrue\tmain\n' > manifest.fleet.tsv

    run _fleet_init --template --name platform
    [ "$status" -ne 0 ]
    [[ "$output" == *'is inside group'* ]]
    [ ! -e "$FLEET_DIR/.git" ]
    [ ! -e "$FLEET_DIR/manifest.config.local.yaml" ]
    [ ! -e "$GROUP_DIR/api/VERSION" ]
}

@test "fleet init refuses to create another fleet inside an existing fleet" {
    mkdir -p "$FLEET_DIR/loose/new-repo"
    git -C "$FLEET_DIR/loose/new-repo" init -q
    cd "$FLEET_DIR/loose"
    local mode
    for mode in --dry-run -y; do
        run manifest_init_fleet "$mode"
        [ "$status" -ne 0 ]
        [[ "$output" == *'already inside fleet'* ]]
        [ ! -e manifest.fleet.tsv ]
    done

    cd "$GROUP_DIR"
    run manifest_init_fleet --dry-run
    [ "$status" -eq 0 ]
}

@test "fleet add refuses a local path in a group before editing fleet config" {
    cd "$FLEET_DIR"
    local before
    before="$(cat manifest.fleet.config.yaml)"
    run fleet_add ./teams/payments/api -y
    [ "$status" -ne 0 ]
    [[ "$output" == *'is inside group'* ]]
    [ "$(cat manifest.fleet.config.yaml)" = "$before" ]
}

@test "fleet add records a path typed through a symlink relative to the root, and refuses one outside it" {
    ln -s "$FLEET_DIR" "$SCRATCH/link"
    mkdir -p "$SCRATCH/elsewhere"
    cd "$SCRATCH/link"
    local physical arg
    physical="$(cd "$FLEET_DIR" && pwd -P)"
    # The root resolves to its physical path; the argument may be either form.
    for arg in "$SCRATCH/link/web" "$physical/web" ./web; do
        run fleet_add "$arg"
        [ "$status" -eq 0 ] || { echo "arg $arg: $output" >&2; return 1; }
        [[ "$output" == *'path: "./web"'* ]] || { echo "arg $arg: $output" >&2; return 1; }
    done

    # Outside the root, by absolute path, by '..', or as the root itself.
    for arg in "$SCRATCH/elsewhere" ../elsewhere . .. ./web/.. "$SCRATCH/link/.."; do
        run fleet_add "$arg" --name x
        [ "$status" -ne 0 ] || { echo "arg $arg: $output" >&2; return 1; }
        [[ "$output" == *'is not inside the fleet root'* ]] || { echo "arg $arg: $output" >&2; return 1; }
        [[ "$output" != *'Would add under services'* ]]
    done
}

@test "reconcile rejects a stale group source and a new destination inside a group" {
    cd "$FLEET_DIR"
    local source target action
    for action in track move; do
        if [[ "$action" == track ]]; then
            source=teams/payments/api
            target="$source"
        else
            source=web
            target=teams/payments/missing/new-api
        fi
        cat > manifest.fleet.plan.yaml <<EOF
entries:
  - name: test-api
    kind: git_repo
    source_path: $source
    target_path: $target
    action: $action
EOF
        run fleet_reconcile --dry-run
        [ "$status" -ne 0 ]
        [[ "$output" == *'is inside group'* ]]
    done
}

@test "adoption planning ignores group submodules while preserving fleet submodule entries" {
    git -C "$FLEET_DIR" init -q
    cat > "$FLEET_DIR/.gitmodules" <<'EOF'
[submodule "shared"]
    path = shared
    url = ../shared.git
EOF
    cat > "$GROUP_DIR/.gitmodules" <<'EOF'
[submodule "group-lib"]
    path = lib
    url = ../lib.git
EOF

    run generate_fleet_plan_yaml "$FLEET_DIR" 5
    [ "$status" -eq 0 ]
    [[ "$output" == *'source_path: "shared"'* ]]
    [[ "$output" != *'source_path: "teams/payments/lib"'* ]]
}
