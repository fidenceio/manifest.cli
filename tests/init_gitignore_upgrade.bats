#!/usr/bin/env bats

# Coverage for manifest_gitignore_upgrade — the append-only migration that brings
# a .gitignore written by an older CLI up to the current advised set.
#
# The motivating case: a repo scaffolded before the KEY MATERIAL block existed
# has no rule for *.key / id_rsa / *.p12, and nothing would ever add one. The
# release commit is a bare `git add .` and no gate scans for key material, so
# such a repo ships a private key silently the first time one appears.
#
# The routine must never *reduce* protection or reverse a deliberate choice, so
# most of what is pinned here is what it refuses to do.

bats_require_minimum_version 1.5.0

load 'helpers/setup'

setup() {
    load_modules
    SCRATCH="$(mk_scratch)"
    PROJ="$SCRATCH/proj"
    mkdir -p "$PROJ"
    # shellcheck disable=SC1091
    source "$TEST_REPO_ROOT/modules/core/manifest-init.sh"
    GI="$PROJ/.gitignore"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
}

# --- the migration itself -----------------------------------------------------

@test "upgrade: an old .gitignore gains the key-material rules" {
    printf 'node_modules/\n*.log\n' > "$GI"
    refute grep -qx '\*.key' "$GI"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    [[ "$output" == *":upgraded:"* ]]

    grep -qx '\*.key' "$GI"
    grep -qx 'id_rsa' "$GI"
    grep -qx '\*.p12' "$GI"
}

@test "upgrade: the pre-existing content is preserved verbatim" {
    printf 'node_modules/\n# my comment\n!keep-me.log\n*.log\n' > "$GI"
    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]

    # Original lines still present, still in their original relative order.
    run head -4 "$GI"
    [ "${lines[0]}" = "node_modules/" ]
    [ "${lines[1]}" = "# my comment" ]
    [ "${lines[2]}" = "!keep-me.log" ]
    [ "${lines[3]}" = "*.log" ]
}

@test "upgrade: appended negations still land after their rules (git honors them)" {
    printf 'node_modules/\n' > "$GI"
    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]

    cd "$PROJ"
    git init -q .
    git config core.excludesFile /dev/null
    : > server.key
    : > mykey.pub
    run git check-ignore server.key
    [ "$status" -eq 0 ]
    run git check-ignore mykey.pub
    [ "$status" -ne 0 ]
}

@test "upgrade: is idempotent — a second run appends nothing" {
    printf 'node_modules/\n' > "$GI"
    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    local after_first
    after_first="$(wc -l < "$GI")"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    [[ "$output" == *":current"* ]]
    [ "$(wc -l < "$GI")" -eq "$after_first" ]
}

@test "upgrade: a file already carrying the advice reports current, writes nothing" {
    create_default_gitignore "$GI"
    local before
    before="$(md5 -q "$GI" 2>/dev/null || md5sum "$GI" | cut -d' ' -f1)"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    [[ "$output" == *":current"* ]]
    [ "$(md5 -q "$GI" 2>/dev/null || md5sum "$GI" | cut -d' ' -f1)" = "$before" ]
}

# --- what it must refuse to do ------------------------------------------------

@test "upgrade: never reverses a deliberate re-include" {
    # A repo that has decided '!*.key' on purpose must not silently get '*.key'
    # appended underneath it, which would start ignoring the file they kept.
    printf 'node_modules/\n!*.key\n' > "$GI"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    refute grep -qx '\*.key' "$GI"

    cd "$PROJ"
    git init -q .
    git config core.excludesFile /dev/null
    : > server.key
    run git check-ignore server.key
    [ "$status" -ne 0 ]
}

# TRACKER §1(b). Tracking a folder is a decision too, and it is written in the
# index, not in the .gitignore. An appended rule that matches files the
# repository tracks does not untrack them, but every NEW file beside them is
# ignored from then on, with nothing said. This repository tracks
# docs/zArchive/, and the template advises `zArchive/`.
@test "upgrade: a rule that would ignore files this repository tracks is skipped and named (TRACKER §1(b))" {
    cd "$PROJ"
    git init -q .
    git config user.email "test@example.com"
    git config user.name "Test"
    git config core.excludesFile /dev/null
    mkdir -p docs/zArchive
    echo "kept on purpose" > docs/zArchive/2024-report.md
    printf 'node_modules/\n' > "$GI"
    git add docs/zArchive/2024-report.md .gitignore
    git commit -q -m "track the archive"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    refute grep -qx 'zArchive/' "$GI"
    # It says which rule, and why.
    grep -q "skipped 'zArchive/'" <<<"$output"
    grep -q "docs/zArchive/2024-report.md" <<<"$output"
    # What matters: a NEW file in the tracked folder is still visible to git.
    echo "next year" > docs/zArchive/2025-report.md
    run git check-ignore -q docs/zArchive/2025-report.md
    [ "$status" -ne 0 ]
    # Control: the upgrade did run and did append other rules.
    grep -q 'Added by Manifest: advised rules' "$GI"
}

@test "positive control: the same rule IS appended when nothing tracked sits under it" {
    cd "$PROJ"
    git init -q .
    git config user.email "test@example.com"
    git config user.name "Test"
    git config core.excludesFile /dev/null
    printf 'node_modules/\n' > "$GI"
    git add .gitignore
    git commit -q -m "no archive"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx 'zArchive/' "$GI"
}

@test "upgrade: outside a git repository nothing is tracked, so every advised rule is appended as before" {
    printf 'node_modules/\n' > "$GI"
    mkdir -p "$PROJ/docs/zArchive"
    echo "x" > "$PROJ/docs/zArchive/a.md"
    # GIT_CEILING_DIRECTORIES keeps git from finding a repository above the
    # scratch directory, whatever the machine has there.
    GIT_CEILING_DIRECTORIES="$SCRATCH" run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx 'zArchive/' "$GI"
}

# --- §1(b), found by the review running the first cut --------------------------

_tracked_repo() {
    cd "$PROJ"
    git init -q .
    git config user.email "test@example.com"
    git config user.name "Test"
    git config core.excludesFile /dev/null
    printf 'node_modules/\n' > "$GI"
}

@test "§1(b): a second rule that matches the same tracked file is skipped too" {
    # git names one deciding rule per path. With `zArchive/` dropped, `*.log`
    # is the next rule that would ignore docs/zArchive/old.log, and it only
    # shows on a second pass.
    _tracked_repo
    mkdir -p docs/zArchive
    echo "kept" > docs/zArchive/old.log
    git add .gitignore docs/zArchive/old.log
    git commit -q -m "track a log in the archive"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    refute grep -qx 'zArchive/' "$GI"
    refute grep -qx '\*.log' "$GI"
    grep -q "skipped 'zArchive/'" <<<"$output"
    grep -q "skipped '\*.log'" <<<"$output"
    echo "next" > docs/zArchive/new.log
    run git check-ignore -q docs/zArchive/new.log
    [ "$status" -ne 0 ]
}

@test "§1(b): a nested .gitignore that already keeps the tracked file does not cost the whole repository the rule" {
    # pki/.gitignore re-includes *.pem, so a root `*.pem` would not ignore
    # pki/ca.pem at all. Judged without the nested file, the rule was withheld
    # everywhere and other/server.pem stayed unignored.
    _tracked_repo
    mkdir -p pki other
    printf '!*.pem\n' > pki/.gitignore
    echo "public cert" > pki/ca.pem
    git add .gitignore pki/.gitignore pki/ca.pem
    git commit -q -m "a kept certificate"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx '\*.pem' "$GI"
    refute grep -q "skipped '\*.pem'" <<<"$output"
    : > other/server.pem
    : > pki/new.pem
    run git check-ignore -q other/server.pem
    [ "$status" -eq 0 ]
    run git check-ignore -q pki/new.pem
    [ "$status" -ne 0 ]
}

@test "§1(b): an UNTRACKED nested .gitignore is honoured too, as git honours it" {
    _tracked_repo
    mkdir -p pki other
    printf '!*.pem\n' > pki/.gitignore
    echo "public cert" > pki/ca.pem
    git add .gitignore pki/ca.pem
    git commit -q -m "a kept certificate; its ignore file is not committed"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx '\*.pem' "$GI"
    refute grep -q "skipped '\*.pem'" <<<"$output"
}

@test "§1(b): a hit that names no rule in the block ends the loop instead of spinning" {
    _tracked_repo
    git add .gitignore
    git commit -q -m "base"
    # The real helper cannot produce such an index; the bound is what stops a
    # future one that can. Without it this test does not return.
    _manifest_gitignore_tracked_hits() { printf '9999\t1\tx\0'; }
    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -q 'Added by Manifest' "$GI"
}

@test "§1(b): a tracked file name with a newline and tabs in it cannot withhold an unrelated rule" {
    # The hit records were newline-delimited, so a file named
    # "a<newline>N<tab>1<tab>x" read as a second record for rule N.
    _tracked_repo
    mkdir -p docs/zArchive
    local i
    for i in $(seq 1 260); do
        : > "docs/zArchive/a"$'\n'"${i}"$'\t1\tx'
    done
    git add .gitignore docs/zArchive
    git commit -q -m "crafted names"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    # Exactly one rule is withheld: the one that really matches those files.
    [ "$(grep -c "this repository tracks" <<<"$output")" -eq 1 ]
    grep -q "skipped 'zArchive/'" <<<"$output"
    # The path in the message has its control characters shown as `?`, so the
    # one skip is one line and the file name cannot write a second.
    grep -qF "docs/zArchive/a?" <<<"$output"
    grep -qx '\*.key' "$GI"
    : > server.key
    run git check-ignore -q server.key
    [ "$status" -eq 0 ]
}

@test "§1(b): an exported GIT_DIR naming another repository does not change whose files are asked about" {
    _tracked_repo
    mkdir -p docs/zArchive
    echo "kept" > docs/zArchive/old.md
    git add .gitignore docs/zArchive/old.md
    git commit -q -m "track the archive"
    git init -q "$SCRATCH/elsewhere"

    GIT_DIR="$SCRATCH/elsewhere/.git" run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    refute grep -qx 'zArchive/' "$GI"
}

@test "§1(b): a tracked file that an advised negation keeps is not counted against anything" {
    # .env.example is tracked; the block carries `.env.*` and, after it,
    # `!.env.example`. The deciding pattern for the file is the negation, so
    # both lines are appended and the file stays visible.
    _tracked_repo
    echo "KEY=" > .env.example
    git add .gitignore .env.example
    git commit -q -m "an example env file"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx '\.env\.\*' "$GI"
    grep -qx '!\.env\.example' "$GI"
    refute grep -q "this repository tracks" <<<"$output"
    run git check-ignore -q .env.example
    [ "$status" -ne 0 ]
}

@test "upgrade: never reverses a decision written as a wider pattern (TRACKER §1(a))" {
    # The decision "keep .claude/settings.json out" written the way this repo
    # writes it: ignore the directory's content, re-include two subdirectories.
    # The old guard looked only for the literal line `.claude/settings.json`,
    # found nothing, and appended `!.claude/settings.json` — re-including the
    # file Claude Code writes absolute home paths into.
    printf 'node_modules/\n.claude/*\n!.claude/agents/\n!.claude/commands/\n' > "$GI"

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    refute grep -qx '!.claude/settings.json' "$GI"
    # Same decision, same reason: nothing else under .claude/ is re-included.
    refute grep -qx '!.claude/skills/' "$GI"
    # `run` captures stderr with stdout, which is where the skip notice goes.
    [[ "$output" == *"skipped '!.claude/settings.json' — '.claude/*' already decides .claude/settings.json is ignored here"* ]]

    cd "$PROJ"
    git init -q .
    git config core.excludesFile /dev/null
    mkdir -p .claude && : > .claude/settings.json
    run git check-ignore -q .claude/settings.json
    [ "$status" -eq 0 ]
}

@test "upgrade: a wider decision to KEEP a path blocks the narrower rule to ignore it" {
    # The mirror image: `!*.key` is a decision to keep every .key file, so the
    # advised rule to ignore them is skipped.
    printf 'node_modules/\n!*.key\n' > "$GI"
    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    refute grep -qx '\*.key' "$GI"
    [[ "$output" == *"skipped '*.key' — '!*.key' already decides *.key is kept here"* ]]
    # id_rsa carries no .key suffix, so !*.key decides nothing about it: appended.
    grep -qx 'id_rsa' "$GI"
}

@test "positive control: a negation the file says nothing about IS still appended" {
    # The guard discriminates: with no .claude decision at all, the re-include
    # is advice the file lacks, and it lands as before.
    printf 'node_modules/\n' > "$GI"
    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx '!.claude/settings.json' "$GI"
    grep -qx '.claude/\*' "$GI"
}

@test "upgrade: a positive rule the file seems to cover is still appended — one sample cannot prove coverage" {
    # `/.env` ignores the sample for the advised `.env` and says nothing about
    # `sub/.env`; `*.pyc` covers one member of `*.py[cod]`. The review found the
    # first cut skipping both on that evidence, losing depth on the security
    # rules the shipped upgrade appends. The cost is one redundant line.
    printf 'node_modules/\n/.env\n*.pyc\n*.log*\n' > "$GI"
    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx '.env' "$GI"
    grep -qx '\*.py\[cod\]' "$GI"
    grep -qx '\*.log' "$GI"
    [[ "$output" != *"already covers"* ]]

    cd "$PROJ"
    git init -q .
    git config core.excludesFile /dev/null
    mkdir -p sub && : > sub/.env && : > sub/x.pyo
    run git check-ignore -q sub/.env
    [ "$status" -eq 0 ]
    run git check-ignore -q sub/x.pyo
    [ "$status" -eq 0 ]
}

@test "decisions: the sample path stands in for globs, classes and directories" {
    printf '.claude/*\n*.py[cod]\n.DS_Store?\nbuild/\n' > "$GI"
    run _manifest_gitignore_decisions "$GI" $'!.claude/settings.json\n*.pyc\n.DS_Store?\n/build/\nnothing/here\n'
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = ".claude/*" ]
    [ "${lines[1]}" = "*.py[cod]" ]
    [ "${lines[2]}" = ".DS_Store?" ]
    [ "${lines[3]}" = "build/" ]
    [ "${lines[4]:-}" = "" ]
}

@test "decisions: machine-local git state never speaks for the file (exported GIT_DIR, init.templateDir)" {
    # The review measured both leaks on the first cut: an exported GIT_DIR made
    # `git init` re-initialise THAT repository and check-ignore answer from its
    # info/exclude; a template directory carrying info/exclude was copied into
    # the scratch repo and consulted. Either way the upgrade printed
    # "skipped — '*.key' already covers it here" for a pattern the file does not
    # contain, and the user's .gitignore never got the key-material rule.
    printf 'node_modules/\n' > "$GI"
    local other="$SCRATCH/other"
    git init -q "$other"
    printf '*.key\n' > "$other/.git/info/exclude"
    run env GIT_DIR="$other/.git" GIT_WORK_TREE="$other" "$BASH" -c 'source "$1"; _manifest_gitignore_decisions "$2" "*.key"' _ "$TEST_REPO_ROOT/modules/core/manifest-init.sh" "$GI"
    [ "$status" -eq 0 ]
    [ "${lines[0]:-}" = "" ]
    # The scratch repository was made, not the other one re-initialised.
    [ -f "$other/.git/info/exclude" ]
    # An empty verdict is also what the git-less fallback prints, so prove the
    # scratch repo WORKED under that environment: the file's own rule decides.
    printf 'node_modules/\n*.key\n' > "$GI"
    run env GIT_DIR="$other/.git" GIT_WORK_TREE="$other" "$BASH" -c 'source "$1"; _manifest_gitignore_decisions "$2" "*.key"' _ "$TEST_REPO_ROOT/modules/core/manifest-init.sh" "$GI"
    [ "${lines[0]:-}" = "*.key" ]
    printf 'node_modules/\n' > "$GI"

    local tmpl="$SCRATCH/template"
    mkdir -p "$tmpl/info"
    printf '*.key\n' > "$tmpl/info/exclude"
    run env HOME="$SCRATCH" GIT_CONFIG_GLOBAL="$SCRATCH/gitconfig" "$BASH" -c 'git config --global init.templateDir "$3"; source "$1"; _manifest_gitignore_decisions "$2" "*.key"' _ "$TEST_REPO_ROOT/modules/core/manifest-init.sh" "$GI" "$tmpl"
    [ "$status" -eq 0 ]
    [ "${lines[0]:-}" = "" ]

    # Positive control: the same two leaks DO decide a sample when the guard is
    # the stock `git init` + unfiltered check-ignore the first cut used.
    local scratch="$SCRATCH/leaky"
    mkdir -p "$scratch"
    run env GIT_CONFIG_GLOBAL="$SCRATCH/gitconfig" "$BASH" -c 'git -C "$1" init -q && cp "$2" "$1/.gitignore" && printf "smp.key\n" | git -C "$1" -c core.excludesFile=/dev/null check-ignore -v -n --no-index --stdin' _ "$scratch" "$GI"
    [[ "$output" == *"info/exclude"*"*.key"* ]]
}

@test "decisions: without git, every rule reads as undecided and the upgrade appends as before" {
    printf '.claude/*\n' > "$GI"
    run env PATH=/nonexistent "$BASH" -c 'source "$1"; _manifest_gitignore_decisions "$2" "!.claude/settings.json"' _ "$TEST_REPO_ROOT/modules/core/manifest-init.sh" "$GI"
    [ "$status" -eq 0 ]
    [ "${lines[0]:-}" = "" ]
}

@test "upgrade: refuses a missing file rather than creating one" {
    run manifest_gitignore_upgrade "$PROJ/does-not-exist"
    [ "$status" -eq 1 ]
    [ ! -e "$PROJ/does-not-exist" ]
}

# --- wiring: which callers may mutate ----------------------------------------

@test "ensure_gitignore_smart: defaults to report-only and writes nothing" {
    printf 'node_modules/\n' > "$GI"
    local before
    before="$(md5 -q "$GI" 2>/dev/null || md5sum "$GI" | cut -d' ' -f1)"

    run ensure_gitignore_smart "$PROJ"
    [ "$status" -eq 0 ]
    [[ "$output" == *".gitignore:preserved"* ]]
    [ "$(md5 -q "$GI" 2>/dev/null || md5sum "$GI" | cut -d' ' -f1)" = "$before" ]
}

@test "ensure_gitignore_smart: upgrade mode appends and reports the count" {
    printf 'node_modules/\n' > "$GI"
    run ensure_gitignore_smart "$PROJ" upgrade
    [ "$status" -eq 0 ]
    [[ "$output" == *".gitignore:upgraded:"* ]]
    grep -qx '\*.key' "$GI"
}

@test "ensure_gitignore_smart: an absent .gitignore is created, not upgraded" {
    run ensure_gitignore_smart "$PROJ" upgrade
    [ "$status" -eq 0 ]
    [[ "$output" == *".gitignore"* ]]
    [[ "$output" != *"upgraded"* ]]
    grep -qx '\*.key' "$GI"
}

@test "ship path does not opt into upgrade mode" {
    # The release path calls ensure_required_files with no mode, so a .gitignore
    # is never mutated during a ship. If this changes, the transaction map's
    # side-effect boundary changes with it.
    grep -qF 'ensure_required_files "$MANIFEST_CLI_PROJECT_ROOT"' \
        "$TEST_REPO_ROOT/modules/workflow/manifest-orchestrator.sh"
    refute grep -qE 'ensure_required_files "\$MANIFEST_CLI_PROJECT_ROOT" +"?upgrade' \
        "$TEST_REPO_ROOT/modules/workflow/manifest-orchestrator.sh"
}

# --- §1(b), found by the second review running the corrected cut -------------

@test "§1(b): a nested .gitignore that ignores itself is still read, so it does not cost the repository the rule" {
    # pki/.gitignore holds `*` and `!ca.pem`: it hides itself, and git still
    # reads it. Listed through ls-files it was missed, the tracked pki/ca.pem
    # read as "would be ignored", and `*.pem` was withheld everywhere.
    _tracked_repo
    mkdir -p pki other
    printf '*\n!ca.pem\n' > pki/.gitignore
    echo "public cert" > pki/ca.pem
    git add .gitignore pki/ca.pem
    git commit -q -m "a kept certificate; its ignore file ignores itself"
    run git check-ignore -q pki/.gitignore
    [ "$status" -eq 0 ]

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    grep -qx '\*.pem' "$GI"
    refute grep -q "skipped '\*.pem'" <<<"$output"
    : > other/server.pem
    run git check-ignore -q other/server.pem
    [ "$status" -eq 0 ]
    run git check-ignore -q pki/ca.pem
    [ "$status" -ne 0 ]
}

@test "§1(b): a tracked file whose name is pathspec magic does not switch the check off" {
    # check-ignore reads pathspecs, and `:!x` is exclude magic it refuses with
    # a fatal error, which ended the check for every path: zArchive/ was
    # appended over the tracked archive.
    _tracked_repo
    mkdir -p docs/zArchive
    echo "kept" > docs/zArchive/old.md
    : > ':!x'
    : > ':(exclude)q'
    git add .gitignore docs/zArchive/old.md ':(literal):!x' ':(literal):(exclude)q'
    git commit -q -m "a file named like magic"
    [ "$(git ls-files | grep -c '^:')" -eq 2 ]

    run manifest_gitignore_upgrade "$GI"
    [ "$status" -eq 0 ]
    refute grep -qx 'zArchive/' "$GI"
    grep -q "skipped 'zArchive/'" <<<"$output"
    # The example path is shown without the `./` it was asked with.
    grep -q "(e.g. docs/zArchive/old.md)" <<<"$output"
    echo "new" > docs/zArchive/new.md
    run git check-ignore -q docs/zArchive/new.md
    [ "$status" -ne 0 ]
}

@test "§1(b): a .gitignore whose last byte is NUL still has its first candidate rule checked" {
    # bash drops a NUL read into a variable, so the old final-newline test
    # read that file as newline-terminated and joined the first rule to its
    # last line. The writer's block opens with a blank line, so the rule the
    # check missed was really appended. This fixture puts `*.pem` first.
    _tracked_repo
    printf 'node_modules/\n#\0' > "$GI"
    echo "kept" > a.pem
    git add -f .gitignore a.pem
    git commit -q -m "a tracked certificate"
    run _manifest_gitignore_tracked_hits "$GI" '*.pem' 'unrelated-rule/'
    [ "$status" -eq 0 ]
    local fields
    fields="$(tr '\0' '\n' <<<"$output" | cut -f1,2)"
    [ "${fields%%$'\n'*}" = "$(printf '1\t1')" ]
}
