#!/usr/bin/env bats
#
# §7.2: opt-in package/version version-sync. On a bump, VERSION stays canonical
# and each JSON/TOML/YAML file listed in `version.sync` has its top-level
# "version" value mirrored via a surgical single-line edit (no reserialize →
# minimal diff, existing formatting preserved). Fail-closed: missing file or
# missing field is skipped, never created.

load 'helpers/setup'

setup() {
    load_modules "git/manifest-git.sh"
    SCRATCH="$(mk_scratch)"
    export MANIFEST_CLI_PROJECT_ROOT="$SCRATCH"
    cd "$SCRATCH"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

write_version() { echo "$1" > VERSION; }

# --- splitter ----------------------------------------------------------------

@test "version-sync: splitter parses a comma-separated string and trims" {
    export MANIFEST_CLI_VERSION_SYNC="package.json , sub/app.json"
    run _manifest_version_sync_targets
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "package.json" ]
    [ "${lines[1]}" = "sub/app.json" ]
}

@test "version-sync: splitter emits nothing when unset (opt-in)" {
    unset MANIFEST_CLI_VERSION_SYNC
    run _manifest_version_sync_targets
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "version-sync: splitter accepts a bash array" {
    MANIFEST_CLI_VERSION_SYNC=("package.json" "app/package.json")
    run _manifest_version_sync_targets
    [ "${lines[0]}" = "package.json" ]
    [ "${lines[1]}" = "app/package.json" ]
}

# --- TRACKER §2(c): a list that cannot be read is refused, not narrowed ---------
#
# A value exported into the process never passes the YAML loader. Written as a
# YAML list it reached this splitter whole, and a bare comma split took its
# first line: `- package.json`, a name that matches no file, so the target was
# skipped behind one "not found" warning line and the release went out with
# package.json a version behind.

@test "version-sync: splitter refuses a block list, naming the shape, and emits no target (§2(c))" {
    export MANIFEST_CLI_VERSION_SYNC=$'- package.json\n- app/package.json'
    local out rc=0
    out="$(_manifest_version_sync_targets 2>/dev/null)" || rc=$?
    [ "$rc" -ne 0 ]
    [ -z "$out" ]
    run _manifest_version_sync_targets
    grep -q "version.sync" <<<"$output"
    grep -q "multiple lines" <<<"$output"
}

@test "version-sync: splitter refuses a flow list and emits no target (§2(c))" {
    export MANIFEST_CLI_VERSION_SYNC='[package.json, app/package.json]'
    local out rc=0
    out="$(_manifest_version_sync_targets 2>/dev/null)" || rc=$?
    [ "$rc" -ne 0 ]
    [ -z "$out" ]
}

@test "version-sync: a bump with an unreadable list writes nothing: VERSION and the target stay (§2(c))" {
    write_version "1.2.3"
    printf '{\n  "name": "demo",\n  "version": "1.2.3"\n}\n' > package.json
    export MANIFEST_CLI_VERSION_SYNC=$'- package.json\n- app/package.json'

    run bump_version patch
    [ "$status" -ne 0 ]
    grep -q "version.sync" <<<"$output"
    grep -q "multiple lines" <<<"$output"
    # The check is ahead of the VERSION write: before the fix VERSION became
    # 1.2.4 and package.json stayed at 1.2.3, with a "not found — skipped" line
    # for a file named "- package.json".
    [ "$(cat VERSION)" = "1.2.3" ]
    grep -q '"version": "1.2.3"' package.json
}

@test "version-sync: control: the comma form and the unset key are not reported as unusable" {
    export MANIFEST_CLI_VERSION_SYNC="package.json, app/package.json"
    run manifest_version_sync_report_unusable
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    unset MANIFEST_CLI_VERSION_SYNC
    run manifest_version_sync_report_unusable
    [ "$status" -ne 0 ]
    [ -z "$output" ]

    # And the comma form still bumps and syncs.
    write_version "1.2.3"
    printf '{\n  "name": "demo",\n  "version": "1.2.3"\n}\n' > package.json
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run bump_version patch
    [ "$status" -eq 0 ]
    [ "$(cat VERSION)" = "1.2.4" ]
    grep -q '"version": "1.2.4"' package.json
}

# --- surgical apply via bump_version -----------------------------------------

@test "version-sync: bump mirrors the version into package.json, surgically" {
    write_version "1.2.3"
    cat > package.json <<'JSON'
{
  "name": "demo",
  "version": "1.2.3",
  "scripts": {
    "build": "tsc"
  }
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run bump_version "minor"
    [ "$status" -eq 0 ]
    [ "$(cat VERSION)" = "1.3.0" ]

    # Version mirrored; sibling data preserved.
    [ "$(jq -r '.version' package.json)" = "1.3.0" ]
    [ "$(jq -r '.name' package.json)" = "demo" ]
    [ "$(jq -r '.scripts.build' package.json)" = "tsc" ]

    # Surgical, not reserialized: original 2-space indentation and trailing
    # commas are intact (jq would have reflowed the whole file).
    grep -q '^  "version": "1.3.0",$' package.json
    grep -q '^  "name": "demo",$' package.json
}

@test "version-sync: only the first (top-level) version value is rewritten" {
    write_version "1.0.0"
    cat > package.json <<'JSON'
{
  "version": "1.0.0",
  "bundledDep": {
    "version": "9.9.9"
  }
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.version' package.json)" = "1.0.1" ]
    [ "$(jq -r '.bundledDep.version' package.json)" = "9.9.9" ]
}

@test "version-sync: missing targets are skipped, not created (fail-closed, all types)" {
    write_version "1.0.0"
    export MANIFEST_CLI_VERSION_SYNC="package.json, package.toml, package.yaml"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    [ ! -f package.json ]
    [ ! -f package.toml ]
    [ ! -f package.yaml ]
}

@test "version-sync: a JSON file with no version field is left untouched (fail-closed)" {
    write_version "1.0.0"
    printf '{"name":"x"}' > config.json
    export MANIFEST_CLI_VERSION_SYNC="config.json"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    [ "$(cat config.json)" = '{"name":"x"}' ]
}

@test "version-sync: bump mirrors the version into TOML, surgically" {
    write_version "1.0.0"
    cat > package.toml <<'TOML'
name = "demo"
version = "1.0.0" # release package

[tool.demo]
version = "9.9.9"
TOML
    export MANIFEST_CLI_VERSION_SYNC="package.toml"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    [ "$(cat VERSION)" = "1.0.1" ]

    grep -q '^version = "1.0.1" # release package$' package.toml
    grep -q '^version = "9.9.9"$' package.toml
}

@test "version-sync: TOML without a top-level version field is left untouched (fail-closed)" {
    write_version "1.0.0"
    cat > package.toml <<'TOML'
[project]
version = "1.0.0"
TOML
    export MANIFEST_CLI_VERSION_SYNC="package.toml"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    grep -q "no top-level" <<<"$output"
    [ "$(cat package.toml)" = $'[project]\nversion = "1.0.0"' ]
}

@test "version-sync: bump mirrors the version into YAML, surgically" {
    write_version "1.0.0"
cat > package.yaml <<'YAML'
name: demo
version: 1.0.0 # release package
package:
  version: '9.9.9'
YAML
    export MANIFEST_CLI_VERSION_SYNC="package.yaml"
    run bump_version "minor"
    [ "$status" -eq 0 ]
    [ "$(cat VERSION)" = "1.1.0" ]

    grep -q "^version: 1.1.0 # release package$" package.yaml
    grep -q "^  version: '9.9.9'$" package.yaml
}

@test "version-sync: YAML without a top-level version field is left untouched (fail-closed)" {
    write_version "1.0.0"
    cat > package.yml <<'YAML'
package:
  version: 1.0.0
YAML
    export MANIFEST_CLI_VERSION_SYNC="package.yml"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    grep -q "no top-level" <<<"$output"
    [ "$(cat package.yml)" = $'package:\n  version: 1.0.0' ]
}

@test "version-sync: TOML/YAML files with no version field are left untouched (fail-closed)" {
    write_version "1.0.0"
    printf 'name = "demo"\n' > package.toml
    printf 'name: demo\n' > package.yaml
    export MANIFEST_CLI_VERSION_SYNC="package.toml, package.yaml"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    [ "$(cat package.toml)" = 'name = "demo"' ]
    [ "$(cat package.yaml)" = 'name: demo' ]
}

@test "version-sync: an unsupported target is recognized but skipped" {
    write_version "1.0.0"
    printf 'version = "1.0.0"\n' > package.txt
    export MANIFEST_CLI_VERSION_SYNC="package.txt"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    grep -q "type not supported" <<<"$output"
    [ "$(cat package.txt)" = 'version = "1.0.0"' ]
}

@test "version-sync: no sync targets leaves a stray package.json alone" {
    write_version "1.0.0"
    cat > package.json <<'JSON'
{
  "version": "0.0.0"
}
JSON
    cat > package-lock.json <<'JSON'
{
  "version": "0.0.0",
  "lockfileVersion": 3
}
JSON
    unset MANIFEST_CLI_VERSION_SYNC
    run bump_version "patch"
    [ "$status" -eq 0 ]
    # Opt-in: untouched because version.sync was not set.
    [ "$(jq -r '.version' package.json)" = "0.0.0" ]
    [ "$(jq -r '.version' package-lock.json)" = "0.0.0" ]
}

# --- §7.7: depth-aware targeting + semver guard ------------------------------

@test "version-sync: a nested 'version' that sorts BEFORE the top-level one is not mistaken for it (§7.7)" {
    write_version "1.0.0"
    # The corruption case: the FIRST "version": line is the nested one. The old
    # 1,/"version":/ range rewrote it; depth-aware targeting must skip it.
    cat > package.json <<'JSON'
{
  "bundledDep": {
    "version": "9.9.9"
  },
  "version": "1.0.0"
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.version' package.json)" = "1.0.1" ]
    [ "$(jq -r '.bundledDep.version' package.json)" = "9.9.9" ]
}

@test "version-sync: braces inside a string value don't skew depth detection (§7.7)" {
    write_version "2.0.0"
    cat > package.json <<'JSON'
{
  "description": "uses {curly} and [square] brackets and a : colon",
  "nested": { "version": "9.9.9" },
  "version": "2.0.0"
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.version' package.json)" = "2.0.1" ]
    [ "$(jq -r '.nested.version' package.json)" = "9.9.9" ]
    [ "$(jq -r '.description' package.json)" = "uses {curly} and [square] brackets and a : colon" ]
}

@test "version-sync: a JSON file with only a nested version (no top-level) is left untouched (§7.7)" {
    write_version "1.0.0"
    cat > package.json <<'JSON'
{
  "bundledDep": {
    "version": "9.9.9"
  }
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run bump_version "patch"
    [ "$status" -eq 0 ]
    grep -q "no top-level" <<<"$output"
    [ "$(jq -r '.bundledDep.version' package.json)" = "9.9.9" ]
}

@test "version-sync: a revision version (X.Y.Z.R) mirrors like any other" {
    # `manifest ship repo revision` produces a four-segment version. The safety
    # gate used to require exactly three, so every revision ship was refused and
    # the sync targets silently stayed a full version behind the canonical VERSION.
    cat > package.json <<'JSON'
{
  "version": "20.1.0"
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run manifest_version_sync_apply '20.1.0.1'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.version' package.json)" = "20.1.0.1" ]
}

@test "version-sync: a further-segmented version still mirrors (syntax stays open-ended)" {
    cat > package.json <<'JSON'
{
  "version": "20.1.0"
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run manifest_version_sync_apply '20.1.0.1.7'
    [ "$status" -eq 0 ]
    [ "$(jq -r '.version' package.json)" = "20.1.0.1.7" ]
}

@test "version-sync: a two-segment version is still refused (sed-safety shape is not loosened)" {
    cat > package.json <<'JSON'
{
  "version": "1.0.0"
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    run manifest_version_sync_apply '20.1'
    [ "$status" -ne 0 ]
    grep -qi "unsafe" <<<"$output"
    [ "$(jq -r '.version' package.json)" = "1.0.0" ]
}

@test "version-sync: refuses an unsafe (non-semver) version string, leaving the file untouched (§7.7)" {
    cat > package.json <<'JSON'
{
  "version": "1.0.0"
}
JSON
    export MANIFEST_CLI_VERSION_SYNC="package.json"
    # A "/" in the value would corrupt the sed substitution; the guard refuses it.
    run manifest_version_sync_apply 'a/b&c'
    [ "$status" -ne 0 ]
    grep -qi "unsafe" <<<"$output"
    [ "$(jq -r '.version' package.json)" = "1.0.0" ]
}

# ---------------------------------------------------------------------------
# TRACKER §3. The three rewrites staged their output in a temp with a FIXED
# name beside the target (`<target>.manifest-sync.tmp`) and renamed it over the
# target. Two things were lost: the target's permission bits, because a rename
# carries the temp's bits, and any file that already had that name.
# ---------------------------------------------------------------------------

_mode_of() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

@test "version-sync: a synced file keeps its permission bits (JSON, TOML and YAML)" {
    printf '{\n  "name": "x",\n  "version": "1.0.0"\n}\n' > package.json
    printf '[package]\nname = "x"\n' > unrelated.toml
    printf 'version = "1.0.0"\nname = "x"\n' > app.toml
    printf 'version: 1.0.0\nname: x\n' > chart.yaml
    chmod 600 package.json
    chmod 640 app.toml
    chmod 755 chart.yaml
    export MANIFEST_CLI_VERSION_SYNC="package.json,app.toml,chart.yaml"
    run manifest_version_sync_apply "1.0.1"
    [ "$status" -eq 0 ]
    # Presence control: all three really were rewritten.
    grep -q '"version": "1.0.1"' package.json
    grep -q 'version = "1.0.1"' app.toml
    grep -q 'version: 1.0.1' chart.yaml
    [ "$(_mode_of package.json)" = "600" ]
    [ "$(_mode_of app.toml)" = "640" ]
    [ "$(_mode_of chart.yaml)" = "755" ]
}

@test "version-sync: a file already named <target>.manifest-sync.tmp is left alone" {
    printf '{\n  "name": "x",\n  "version": "1.0.0"\n}\n' > package.json
    printf 'version = "1.0.0"\n' > app.toml
    echo "mine, json" > package.json.manifest-sync.tmp
    echo "mine, toml" > app.toml.manifest-sync.tmp
    export MANIFEST_CLI_VERSION_SYNC="package.json,app.toml"
    run manifest_version_sync_apply "1.0.1"
    [ "$status" -eq 0 ]
    grep -q '"version": "1.0.1"' package.json
    grep -q 'version = "1.0.1"' app.toml
    [ "$(cat package.json.manifest-sync.tmp)" = "mine, json" ]
    [ "$(cat app.toml.manifest-sync.tmp)" = "mine, toml" ]
}

@test "version-sync: nothing is left beside the target after a sync" {
    printf '{\n  "version": "1.0.0"\n}\n' > package.json
    printf 'version: 1.0.0\n' > chart.yaml
    export MANIFEST_CLI_VERSION_SYNC="package.json,chart.yaml"
    run manifest_version_sync_apply "1.0.1"
    [ "$status" -eq 0 ]
    [ "$(ls -A | sort | tr '\n' ' ')" = "chart.yaml package.json " ]
}
