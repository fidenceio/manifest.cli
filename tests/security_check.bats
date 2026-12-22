#!/usr/bin/env bats

load 'helpers/setup'

setup() {
    load_modules "system/manifest-security.sh"
    SCRATCH="$(mk_scratch)"
    export MANIFEST_CLI_PROJECT_ROOT="$SCRATCH/repo"
    mkdir -p "$MANIFEST_CLI_PROJECT_ROOT/docs"
    cd "$MANIFEST_CLI_PROJECT_ROOT"
    git init -q .
    git config user.email "test@example.com"
    git config user.name "Test"
    printf '46.10.0\n' > VERSION
    printf '.env\n.env.*.local\nmanifest.config.local.yaml\n' > .gitignore
    git add VERSION .gitignore
    git commit -q -m "initial"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

@test "security --check is read-only and does not write reports" {
    run manifest_security --check

    [ "$status" -eq 0 ]
    [[ "$output" == *"Security audit passed with no issues."* ]]
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/docs/SECURITY_ANALYSIS_REPORT.md" ]
    [ ! -d "$MANIFEST_CLI_PROJECT_ROOT/docs/zArchive" ]
}

@test "security with no flags is read-only — writing needs --write" {
    # The default used to write two files and copy one over the tracked
    # docs/SECURITY_ANALYSIS_REPORT.md, with --check as the only opt-out. A
    # diagnostic verb must not mutate tracked content unless asked.
    run manifest_security

    [ "$status" -eq 0 ]
    [[ "$output" == *"Security audit passed with no issues."* ]]
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/docs/SECURITY_ANALYSIS_REPORT.md" ]
    [ ! -d "$MANIFEST_CLI_PROJECT_ROOT/docs/zArchive" ]
}

@test "security --write archives a report and never touches the curated doc" {
    run manifest_security --write

    [ "$status" -eq 0 ]
    # The timestamped archive copy is the run's output…
    # `find … | grep -q .` exits on the first byte, so the producer reliably takes
    # SIGPIPE under pipefail. The assertion is only "at least one match", so test
    # for non-empty output directly instead of piping.
    local archived
    archived="$(find "$MANIFEST_CLI_PROJECT_ROOT/docs/zArchive" -name 'SECURITY_ANALYSIS_REPORT_v46.10.0_*.md')"
    [ -n "$archived" ]
    # …and the curated, tracked posture doc is left alone even on an explicit write.
    [ ! -e "$MANIFEST_CLI_PROJECT_ROOT/docs/SECURITY_ANALYSIS_REPORT.md" ]
}

@test "security --write does not overwrite an existing curated report" {
    mkdir -p "$MANIFEST_CLI_PROJECT_ROOT/docs"
    printf 'CURATED CONTENT — hand maintained\n' \
        > "$MANIFEST_CLI_PROJECT_ROOT/docs/SECURITY_ANALYSIS_REPORT.md"

    run manifest_security --write

    [ "$status" -eq 0 ]
    local after
    after="$(cat "$MANIFEST_CLI_PROJECT_ROOT/docs/SECURITY_ANALYSIS_REPORT.md")"
    [ "$after" = "CURATED CONTENT — hand maintained" ]
}

@test "security: ignored private files are not reported as tracked" {
    touch .env

    run check_git_tracking "$MANIFEST_CLI_PROJECT_ROOT"

    [ "$status" -eq 0 ]
    [[ "$output" != *".env is tracked by Git"* ]]
}

@test "security rejects unknown options" {
    run manifest_security --wat

    [ "$status" -ne 0 ]
    [[ "$output" == *"Unknown security option: --wat"* ]]
}

@test "pre-commit hook uses explicit read-only security mode" {
    local skip_var="MANIFEST_CLI_SKIP_SECURITY""_REPORT"

    grep -q 'manifest security --check' "$TEST_REPO_ROOT/.git-hooks/pre-commit"
    grep -q 'security_output=' "$TEST_REPO_ROOT/.git-hooks/pre-commit"
    grep -q 'env -u MANIFEST_CLI_BASH_REEXEC' "$TEST_REPO_ROOT/.git-hooks/pre-commit"
    refute grep -q "$skip_var" "$TEST_REPO_ROOT/.git-hooks/pre-commit"
    refute grep -q "$skip_var" "$TEST_REPO_ROOT/modules/system/manifest-security.sh"
}

@test "pre-commit hook clears inherited bash re-exec sentinel for repo-local CLI" {
    mkdir -p "$MANIFEST_CLI_PROJECT_ROOT/.git-hooks" "$MANIFEST_CLI_PROJECT_ROOT/scripts" "$MANIFEST_CLI_PROJECT_ROOT/modules/core"
    cp "$TEST_REPO_ROOT/.git-hooks/pre-commit" "$MANIFEST_CLI_PROJECT_ROOT/.git-hooks/pre-commit"
    chmod +x "$MANIFEST_CLI_PROJECT_ROOT/.git-hooks/pre-commit"
    touch "$MANIFEST_CLI_PROJECT_ROOT/modules/core/manifest-core.sh"
    cat > "$MANIFEST_CLI_PROJECT_ROOT/scripts/manifest-cli.sh" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
if [ "${MANIFEST_CLI_BASH_REEXEC:-0}" = "1" ]; then
    echo "leaked MANIFEST_CLI_BASH_REEXEC"
    exit 12
fi
if [ "$1" != "security" ] || [ "$2" != "--check" ]; then
    echo "unexpected args: $*"
    exit 13
fi
echo "fake security check passed"
SCRIPT
    chmod +x "$MANIFEST_CLI_PROJECT_ROOT/scripts/manifest-cli.sh"

    run env MANIFEST_CLI_BASH_REEXEC=1 "$MANIFEST_CLI_PROJECT_ROOT/.git-hooks/pre-commit"

    [ "$status" -eq 0 ]
    [[ "$output" == *"Manifest CLI security audit passed"* ]]
    [[ "$output" != *"leaked MANIFEST_CLI_BASH_REEXEC"* ]]
}

@test "§3: every function the security report template names is defined in modules/" {
    # The report credited safe_write_file() and validate_file_path(), which
    # nothing called; deleting them must not leave the report naming them.
    local name seen=0 missing=0
    while IFS= read -r name; do
        seen=$((seen + 1))
        grep -rqE "^(function )?${name}\(\)" "$TEST_REPO_ROOT/modules" \
            || { echo "named in the report, defined nowhere: $name" >&2; missing=$((missing + 1)); }
    done < <(grep -oE '\\`[a-z_]+\(\)\\`' "$TEST_REPO_ROOT/modules/system/manifest-security.sh" \
             | tr -d '\\`()' | sort -u)
    [ "$seen" -gt 3 ]     # control: the scan read the template
    [ "$missing" -eq 0 ]
}
