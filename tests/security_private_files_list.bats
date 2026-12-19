#!/usr/bin/env bats

# TRACKER §2(c) — `security.private_files` written as a YAML list silently
# narrowed the security scan to one bogus filename.
#
# THE DEFECT, in two halves, and both are guarded here.
#
# LOADER HALF. `load_yaml_to_env` handed every list-valued mapped key to its
# consumers as yq's rendering of the SEQUENCE node — "- .env\n- mysecret.txt"
# for a block list, "[\".env\", \"mysecret.txt\"]" for a flow one. Every
# consumer of those keys parses a COMMA STRING with `IFS=',' read -r -a`
# (manifest-security.sh:108, manifest-shared-functions.sh:149 and :360,
# manifest-git.sh:281), and `read` stops at the first newline. A user who wrote
# the key as a YAML list therefore got ONE entry — the literal string "- .env",
# a filename that cannot exist — and `manifest security` printed
# "✅ No private files are being tracked by Git" over tracked secrets, while
# `manifest config get security.private_files` printed the list back correctly,
# so the user's own verification step confirmed a config the scanner was not
# using. tests/config_crud.bats:229-245 blesses the block-list form for exactly
# this key, so the suite endorsed the shape the loader mangled.
#
# CONSUMER HALF. `_manifest_security_private_env_files` now REFUSES a value it
# cannot split and returns 1, and both callers resolve the list into a variable
# and check that status. `done < <(producer)` cannot see a producer's exit
# status, so before the fix a refusal would have arrived as an empty list and
# been reported as a clean repository — the same silent narrowing one layer up.
# This half is not redundant with the loader half: the process environment is
# the highest-precedence config layer (_manifest_config_apply_process_env_over-
# rides re-applies it on top of every YAML file), so an exported
# MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES never passes through the loader at
# all. The exported-env tests below are the ones that isolate it.
#
# TWO MEASUREMENT CHOICES, both deliberate, because each has a failure mode
# that reads as a pass.
#
# 1. Every regression test scans for `mysecret.txt`, which is NOT in the
#    module's built-in default list (_MANIFEST_CLI_SECURITY_DEFAULT_PRIVATE_ENV_FILES
#    in manifest-security.sh — `.env`,
#    `.env.development`, `.env.test`, `.env.production`, `.env.staging`,
#    `manifest.config.local.yaml`). If the loader exported nothing at all, the
#    built-in array would still be in force and a scan for `.env` would catch a
#    tracked `.env` for entirely the wrong reason. Measured 2026-08-25: that is
#    not hypothetical — an earlier draft of this fix shipped an invalid yq
#    expression, exported NOTHING for a list-valued key, and every `.env`-based
#    assertion passed anyway off the built-in default. `mysecret.txt` cannot
#    pass that way. The one test that uses the documented `.env,mysecret.txt`
#    pair is the positive control, whose whole job is to pass.
#
# 2. The loader is exercised through BOTH of its paths. `_load_yaml_to_env_batch`
#    (one yq walk for the file) handles the common case; the per-key loop is the
#    fallback. A fix applied to only one of them looks complete against ordinary
#    fixtures, because ordinary fixtures never reach the fallback. A YAML merge
#    key ("<<") forces it, which is how the block-list-survives-the-fallback
#    test gets there without stubbing anything.

load 'helpers/setup'

setup() {
    command -v yq >/dev/null 2>&1 || skip "yq not available"
    SCRATCH="$(mk_scratch)"
    HOME="$SCRATCH/home"
    mkdir -p "$HOME"
    export HOME
    # HOME must be isolated before sourcing: manifest-config.sh resolves
    # MANIFEST_CLI_GLOBAL_CONFIG from $HOME at source time.
    load_modules "core/manifest-config.sh" "system/manifest-security.sh"
    PROJ="$SCRATCH/proj"
    mkdir -p "$PROJ"
    git -C "$PROJ" init -q
    export MANIFEST_CLI_PROJECT_ROOT="$PROJ"
    cd "$PROJ"
}

teardown() {
    cd /tmp
    rm -rf "$SCRATCH"
    unset MANIFEST_CLI_PROJECT_ROOT MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
}

# Create $1 in the fixture repo and commit it, so `git ls-files
# --error-unmatch` reports it tracked.
track_file() {
    printf 'SECRET=1\n' > "$PROJ/$1"
    git -C "$PROJ" add -- "$1"
    git -C "$PROJ" -c user.name=t -c user.email=t@t commit -qm "add $1"
}

write_project_config() {
    printf '%s' "$1" > "$PROJ/manifest.config.yaml"
}

# Put a SCALAR value in MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES.
#
# The unset is load-bearing, not tidiness. manifest-security.sh:37 declares the
# variable as a bash ARRAY at source time, and `export VAR=x` on an
# array-declared name assigns element 0 and leaves the name array-typed — so a
# bare export would take the splitter's `declare -a` branch and never reach the
# comma path at all. Production does exactly this unset:
# _manifest_config_apply_process_env_overrides (manifest-config.sh:79-83) tests
# `declare -p` and unsets an array before exporting the process-env value.
set_private_files_env() {
    unset MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
    export MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES="$1"
}

# Load a project config in a clean child process and print the resolved
# private-file list, one per line. A child rather than this process because
# load_configuration exports into whatever shell runs it, and comparing three
# spellings needs three independent resolutions.
private_files_after_load() {
    local body="$1" name="$2"
    local proj="$SCRATCH/load-$name"
    mkdir -p "$proj"
    printf '%s' "$body" > "$proj/manifest.config.yaml"
    env HOME="$SCRATCH/home" MANIFEST_CLI_PROJECT_ROOT="$proj" \
        bash -c 'source "$1/tests/helpers/setup.bash"
                 load_modules "core/manifest-config.sh" "system/manifest-security.sh"
                 load_configuration "$MANIFEST_CLI_PROJECT_ROOT" "true" >/dev/null 2>&1
                 _manifest_security_private_env_files' _ "$TEST_REPO_ROOT"
}

# ---------------------------------------------------------------------------
# Positive controls. These MUST pass on the unfixed code — without them,
# "no leak observed" below is indistinguishable from a fixture that never
# fired (TRACKER §5's protocol, step 2).
# ---------------------------------------------------------------------------

@test "positive control: the documented comma form catches two tracked private files" {
    track_file ".env"
    track_file "mysecret.txt"
    set_private_files_env ".env,mysecret.txt"

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "is tracked by Git" <<<"$output"
}

@test "positive control: the CONFIGURED list, not the built-in default, is what gets scanned" {
    # mysecret.txt is absent from the built-in default list, so catching it
    # proves the configured value reached the scan. Without this, every
    # assertion below could be satisfied by the default array alone.
    track_file "mysecret.txt"
    set_private_files_env "mysecret.txt"

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt is tracked by Git" <<<"$output"
}

@test "positive control: a clean repo passes the same scan" {
    # The discriminator for every refusal test: this fixture proves a pass is
    # reachable, so a non-zero status elsewhere means something was detected
    # rather than that the check can only ever fail.
    set_private_files_env "mysecret.txt"

    run check_git_tracking "$PROJ"
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# The three YAML spellings, end to end: config file -> loader -> scan.
# ---------------------------------------------------------------------------

@test "block-list config: a tracked private file is still caught" {
    track_file "mysecret.txt"
    write_project_config 'security:
  private_files:
    - mysecret.txt
    - other.txt
'
    load_configuration "$PROJ" "true" >/dev/null 2>&1

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt is tracked by Git" <<<"$output"
}

@test "flow-list config: a tracked private file is still caught" {
    track_file "mysecret.txt"
    write_project_config 'security:
  private_files: ["mysecret.txt", "other.txt"]
'
    load_configuration "$PROJ" "true" >/dev/null 2>&1

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt is tracked by Git" <<<"$output"
}

# ---------------------------------------------------------------------------
# Loader level: the three spellings must MEAN the same thing.
# ---------------------------------------------------------------------------

@test "loader: comma, block and flow spellings all resolve to the identical two entries" {
    local expected=$'.env\nmysecret.txt'
    local comma block flow

    comma="$(private_files_after_load 'security:
  private_files: ".env,mysecret.txt"
' comma)"
    block="$(private_files_after_load 'security:
  private_files:
    - .env
    - mysecret.txt
' block)"
    flow="$(private_files_after_load 'security:
  private_files: [".env", "mysecret.txt"]
' flow)"

    [ "$comma" = "$expected" ]
    [ "$block" = "$expected" ]
    [ "$flow" = "$expected" ]
}

@test "loader: the per-key fallback applies the same join as the batch walk" {
    # A YAML merge key disqualifies the one-walk fast path
    # (_load_yaml_to_env_batch returns 1 on a "<<" path component), so this
    # fixture reaches the per-key loop for real rather than by stubbing.
    write_project_config '_anchor: &base
  keep: 1
_merged:
  <<: *base
security:
  private_files:
    - .env
    - mysecret.txt
'
    run bash -c 'source "$1/tests/helpers/setup.bash"
                 load_modules >/dev/null 2>&1
                 set +e
                 _load_yaml_to_env_batch "$2" >/dev/null 2>&1
                 echo "batch=$?"' _ "$TEST_REPO_ROOT" "$PROJ/manifest.config.yaml"
    [ "$status" -eq 0 ]
    # Control on the control: if the merge key ever stops disqualifying the
    # batch walk, this test would silently stop testing the fallback.
    [ "$output" = "batch=1" ]

    unset MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
    load_yaml_to_env "$PROJ/manifest.config.yaml" >/dev/null 2>&1
    [ "$MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES" = ".env,mysecret.txt" ]
}

# ---------------------------------------------------------------------------
# The unrepresentable case: a list with no comma encoding at all.
# ---------------------------------------------------------------------------

@test "loader: a list of maps is refused loudly, naming the key and the file" {
    write_project_config 'security:
  private_files:
    - name: .env
      why: secret
'
    run load_yaml_to_env "$PROJ/manifest.config.yaml"
    [ "$status" -eq 2 ]
    grep -q "security.private_files" <<<"$output"
    grep -q "$PROJ/manifest.config.yaml" <<<"$output"
    grep -q "list containing maps or nested lists" <<<"$output"
}

@test "loader: a nested list is refused too, and nothing is exported" {
    write_project_config 'security:
  private_files:
    - [".env", "mysecret.txt"]
'
    unset MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
    run load_yaml_to_env "$PROJ/manifest.config.yaml"
    [ "$status" -eq 2 ]
    # The refusal must not be a refusal-plus-partial-export.
    [ -z "${MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES:-}" ]
}

@test "loader: the per-key fallback refuses an unrepresentable list as well" {
    # Isolates the fallback branch. There is no YAML that reaches it naturally
    # for this case: the batch walk emits every !!seq record before any scalar
    # record, so its own sentinel check always fires before it can notice a
    # merge key and bail. Stubbing the batch away is the only honest route.
    write_project_config 'security:
  private_files:
    - name: .env
'
    _load_yaml_to_env_batch() { return 1; }

    run load_yaml_to_env "$PROJ/manifest.config.yaml"
    [ "$status" -eq 2 ]
    grep -q "security.private_files" <<<"$output"
}

@test "loader: load_configuration propagates the refusal instead of loading defaults" {
    write_project_config 'security:
  private_files:
    - name: .env
'
    run load_configuration "$PROJ" "true"
    [ "$status" -ne 0 ]
    grep -q "security.private_files" <<<"$output"
}

@test "loader: an UNMAPPED list of maps is not refused" {
    # Guard against over-refusal. Fleet repo tables and similar structures are
    # lists of maps by design; they are not mapped keys, so this loader has no
    # opinion about them and must not turn a working config into a hard failure.
    write_project_config 'repositories:
  - name: alpha
    path: ../alpha
  - name: beta
    path: ../beta
git:
  tag_prefix: v
'
    run load_yaml_to_env "$PROJ/manifest.config.yaml"
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# The exported-env route. This bypasses the loader entirely and is the reason
# the consumer keeps a guard of its own.
# ---------------------------------------------------------------------------

@test "exported env: a multi-line value makes the scan REFUSE, not report clean" {
    track_file "mysecret.txt"
    set_private_files_env $'- .env\n- mysecret.txt'

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "scan NOT performed" <<<"$output"
    # The exact failure mode this exists to prevent: a refusal that reads as a
    # clean repository. Nothing may claim the tracked file was checked and fine.
    refute grep -q "No private files" <<<"$output"
}

@test "exported env: a value that only BEGINS with a newline makes the scan REFUSE, not scan an empty list" {
    # `read` takes the empty first line, so the list is empty and the scan
    # reports a clean repository over a tracked secret. A correction made
    # during review trimmed the value before judging it and let this shape
    # through; it was caught by a second review pass and never released.
    track_file "mysecret.txt"
    set_private_files_env $'\n.env,mysecret.txt'

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "cannot be read" <<<"$output"
    refute grep -q "No private files are being tracked" <<<"$output"

    # And a trailing newline: refused as well, the same answer as before the
    # detector was shared.
    set_private_files_env $'.env,mysecret.txt\n'
    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "cannot be read" <<<"$output"
}

@test "exported env: a flow-sequence residue value makes the scan REFUSE" {
    track_file "mysecret.txt"
    set_private_files_env '[".env", "mysecret.txt"]'

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "scan NOT performed" <<<"$output"
}

@test "exported env: a single-line block-marker value makes the scan REFUSE" {
    track_file "mysecret.txt"
    set_private_files_env '- mysecret.txt'

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "scan NOT performed" <<<"$output"
}

@test "exported env: a legitimate comma value with whitespace is still accepted" {
    # The guard must reject YAML residue without rejecting the documented form.
    # Without this, tightening the refusal into "refuse everything" would pass
    # every test above.
    track_file "mysecret.txt"
    set_private_files_env ".env , mysecret.txt"

    run _manifest_security_private_env_files
    [ "$status" -eq 0 ]
    [ "$output" = $'.env\nmysecret.txt' ]

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt is tracked by Git" <<<"$output"
}

# TRACKER §2's lead, reproduced 2026-12-18: a list separated by anything other
# than commas is one line with no YAML residue, so the refusal never fires. It
# split into names that match no file and the scan passed over a tracked
# secret. A space is legal in a file name, so these shapes are not refused:
# every reading of the entry is scanned instead.
@test "exported env: a space-separated list still catches the tracked private file (§2)" {
    track_file "mysecret.txt"
    set_private_files_env ".env mysecret.txt"

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt is tracked by Git" <<<"$output"
}

@test "exported env: a semicolon-separated list still catches the tracked private file (§2)" {
    track_file "mysecret.txt"
    set_private_files_env ".env;mysecret.txt"

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt is tracked by Git" <<<"$output"
}

@test "exported env: quoted entries, and a value quoted whole, still catch the tracked private file (§2)" {
    track_file "mysecret.txt"
    local value
    for value in '".env","mysecret.txt"' "'.env','mysecret.txt'" '".env,mysecret.txt"' '".env" "mysecret.txt"'; do
        set_private_files_env "$value"
        run check_git_tracking "$PROJ"
        [ "$status" -ne 0 ] || { echo "passed over a tracked file with: $value" >&2; false; }
        grep -q "mysecret.txt is tracked by Git" <<<"$output"
    done
}

@test "exported env: check_environment_file_security reads the same widened list (§2)" {
    printf 'SECRET=1\n' > "$PROJ/mysecret.txt"
    set_private_files_env ".env mysecret.txt"

    run check_environment_file_security "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt exists but is NOT ignored" <<<"$output"
}

@test "CONTROL: a file name that really contains a space is still scanned as written (§2)" {
    # The reason these shapes are widened and not refused. Refusing a space
    # would make this legal entry impossible to list.
    track_file "my secret.txt"
    set_private_files_env ".env,my secret.txt"

    run _manifest_security_private_env_files
    [ "$status" -eq 0 ]
    [ "$(sed -n 1,2p <<<"$output")" = $'.env\nmy secret.txt' ]

    run check_git_tracking "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "my secret.txt is tracked by Git" <<<"$output"
}

@test "the widened list does not invent findings: a clean repo passes, and no name repeats (§2)" {
    printf 'x\n' > "$PROJ/readme.txt"
    git -C "$PROJ" add readme.txt
    git -C "$PROJ" -c user.name=t -c user.email=t@t commit -qm "readme"
    set_private_files_env '".env" mysecret.txt;.env, .env'

    run check_git_tracking "$PROJ"
    [ "$status" -eq 0 ]

    run _manifest_security_private_env_files
    [ "$status" -eq 0 ]
    [ "$(sort <<<"$output" | uniq -d)" = "" ]
    grep -qx '.env' <<<"$output"
    grep -qx 'mysecret.txt' <<<"$output"
}

@test "exported env: the real process-env route reaches the refusal, outranking good YAML" {
    # The three tests above set the variable inside this process, which isolates
    # the consumer guard but assumes the shape can actually get there. This one
    # proves the route: a malformed value present in the process environment
    # BEFORE any module is sourced, a project config carrying a perfectly good
    # list, and load_configuration in between. The env layer is the
    # highest-precedence source, so the refusal — not the YAML — is what the
    # scan must see. This is the case the loader half cannot cover, because the
    # value never passes through the loader at all.
    track_file "mysecret.txt"
    write_project_config 'security:
  private_files:
    - mysecret.txt
'
    run env HOME="$SCRATCH/home" MANIFEST_CLI_PROJECT_ROOT="$PROJ" \
        MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES=$'- .env\n- mysecret.txt' \
        bash -c 'source "$1/tests/helpers/setup.bash"
                 load_modules "core/manifest-config.sh" "system/manifest-security.sh"
                 load_configuration "$MANIFEST_CLI_PROJECT_ROOT" "true" >/dev/null 2>&1
                 set +e
                 check_git_tracking "$MANIFEST_CLI_PROJECT_ROOT"
                 echo "rc=$?"' _ "$TEST_REPO_ROOT"
    [ "$status" -eq 0 ]
    grep -q "rc=1" <<<"$output"
    grep -q "scan NOT performed" <<<"$output"
}

# ---------------------------------------------------------------------------
# The second consumer. Same producer, same failure mode, separate call site.
# ---------------------------------------------------------------------------

@test "check_environment_file_security: a malformed exported list makes it REFUSE" {
    printf 'SECRET=1\n' > "$PROJ/mysecret.txt"
    set_private_files_env $'- .env\n- mysecret.txt'

    run check_environment_file_security "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "scan NOT performed" <<<"$output"
}

@test "check_environment_file_security: a block-list config still flags an unignored private file" {
    printf 'SECRET=1\n' > "$PROJ/mysecret.txt"
    write_project_config 'security:
  private_files:
    - mysecret.txt
'
    load_configuration "$PROJ" "true" >/dev/null 2>&1

    run check_environment_file_security "$PROJ"
    [ "$status" -ne 0 ]
    grep -q "mysecret.txt exists but is NOT ignored by Git" <<<"$output"
}

@test "positive control: check_environment_file_security passes when the file IS ignored" {
    printf 'SECRET=1\n' > "$PROJ/mysecret.txt"
    printf 'mysecret.txt\n' > "$PROJ/.gitignore"
    write_project_config 'security:
  private_files:
    - mysecret.txt
'
    load_configuration "$PROJ" "true" >/dev/null 2>&1

    run check_environment_file_security "$PROJ"
    [ "$status" -eq 0 ]
}

# ===========================================================================
# §6 — the default private-file list must have ONE derivation.
#
# The module declared the list twice: as the array the splitter returns when
# nothing has overridden it, and as a second literal in the `printf` of the
# unset/empty branch. BOTH are live routes. The array is what an unconfigured
# process scans; the branch is what a process scans once
# _manifest_config_apply_process_env_overrides has unset the array and exported
# an empty scalar over it — which is exactly what happens when
# `MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES=` is present in the environment.
#
# Nothing compared the two, and the 20 tests above all pass with them in
# disagreement (measured). So the failure was silent AND unguarded: adding a
# filename to the array — the obvious edit, and the only one a reader would
# make — left the second route scanning the old list, meaning a private file
# the maintainer had just declared went unscanned on one of two routes.
#
# These tests edit the declaration and check that BOTH routes follow. That is
# the only formulation that can fail: asserting the two routes agree *today*
# passes on the duplicated code too, because the two copies started identical.
# ===========================================================================

# Copy the security module into scratch so its declaration can be edited
# without touching the repo. manifest-env-naming.sh comes along because
# manifest-security.sh sources it relative to its own BASH_SOURCE directory.
stage_security_module() {
    local dest="$SCRATCH/staged"
    mkdir -p "$dest"
    cp "$TEST_REPO_ROOT/modules/system/manifest-security.sh" "$dest/"
    cp "$TEST_REPO_ROOT/modules/system/manifest-env-naming.sh" "$dest/"
    echo "$dest"
}

# Rewrite the FIRST line that declares a default private-file array, and only
# that one. awk rather than `sed -i` / `sed '0,/re/'`: BSD sed has no line-zero
# address and no portable in-place flag, and this suite also runs in an Alpine
# container.
#
# Editing only the first occurrence is the whole point. A global edit would
# "fix" both copies of a duplicated list and the drift would go unobserved.
patch_first_default_declaration() {
    local file="$1" awk_body="$2"
    awk "$awk_body" "$file" > "$file.patched"
    mv "$file.patched" "$file"
}

# Print the default list as seen through ONE of the two routes.
#   array   - the module's array is intact (an unconfigured process)
#   default - the array has been unset and an empty scalar exported over it,
#             which is what _manifest_config_apply_process_env_overrides does
staged_default_list() {
    local dir="$1" route="$2"
    env HOME="$SCRATCH/home" bash -c '
        source "$1/manifest-security.sh" >/dev/null 2>&1
        if [ "$2" = "default" ]; then
            unset MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
            export MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES=""
        fi
        _manifest_security_private_env_files
    ' _ "$dir" "$route"
}

@test "positive control: both default-list routes are reachable and return the built-in list" {
    # Without this, the drift test below cannot tell "the routes agree" from
    # "neither route produced anything". Also pins that the empty-scalar route
    # really does reach the unset/empty branch rather than the array branch.
    local dir
    dir="$(stage_security_module)"

    run staged_default_list "$dir" array
    [ "$status" -eq 0 ]
    grep -q '^\.env\.staging$' <<<"$output"

    run staged_default_list "$dir" default
    [ "$status" -eq 0 ]
    grep -q '^\.env\.staging$' <<<"$output"
}

@test "§6: adding a filename to the declared default list changes BOTH routes" {
    local dir
    dir="$(stage_security_module)"

    # Append ".env.drift" beside the first ".env.staging" in the file.
    patch_first_default_declaration "$dir/manifest-security.sh" '
        BEGIN { done = 0 }
        done == 0 && sub(/"\.env\.staging"/, "\".env.staging\" \".env.drift\"") { done = 1 }
        { print }'

    # Verify the edit landed, and landed EXACTLY once — checking content, not
    # awk'"'"'s exit status, which is 0 whether or not anything matched. If a
    # future refactor renames or reflows the declaration this fails here, as a
    # broken fixture, instead of passing vacuously.
    local edits
    edits="$(awk '/\.env\.drift/ { c++ } END { print c + 0 }' "$dir/manifest-security.sh")"
    [ "$edits" -eq 1 ]

    # The array route must see it: proves the edit is live, not just present.
    run staged_default_list "$dir" array
    [ "$status" -eq 0 ]
    grep -q '^\.env\.drift$' <<<"$output"

    # The empty-scalar route must see it too. THIS is the assertion that fails
    # on a duplicated list: the second copy is untouched by the edit above, so
    # the file the maintainer just declared private is not scanned here.
    run staged_default_list "$dir" default
    [ "$status" -eq 0 ]
    grep -q '^\.env\.drift$' <<<"$output"
}

@test "§6: emptying the declared default list makes the empty-scalar route REFUSE, not report clean" {
    # The fail-open this collapse could have introduced. Once the branch prints
    # from an array instead of a literal, an empty array means "return 0 having
    # printed nothing" — and every caller then scans no files at all and reports
    # a clean repository. Same failure this function already refuses malformed
    # configuration over, so it has to fail the same way.
    #
    # On a duplicated list this fails for the honest reason: the second literal
    # is still there and still prints the old six names.
    local dir
    dir="$(stage_security_module)"

    patch_first_default_declaration "$dir/manifest-security.sh" '
        BEGIN { done = 0 }
        done == 0 && /PRIVATE_ENV_FILES=\(/ { sub(/=\(.*\)/, "=()"); done = 1 }
        { print }'

    local emptied
    emptied="$(awk '/PRIVATE_ENV_FILES=\(\)/ { c++ } END { print c + 0 }' "$dir/manifest-security.sh")"
    [ "$emptied" -eq 1 ]

    run staged_default_list "$dir" default
    [ "$status" -eq 1 ]
    # Nothing may be emitted that a caller would read as a filename to scan.
    [ -z "${output// /}" ] || grep -qv '^\.' <<<"$output"
}

# ===========================================================================
# The sentinel's forgeability.
#
# _MANIFEST_CLI_YAML_SEQ_UNREPRESENTABLE is the token the join expression yields
# for a sequence that has no comma encoding, and both loader paths recognise a
# refusal by comparing the joined value against it by exact equality. The join
# separator is ",", which the token does not contain, so the only list that can
# render as the token is a one-element list holding the token verbatim — which
# with a fixed token was writable, and was refused with a message ("a list
# containing maps or nested lists") describing something the config was not.
#
# It failed CLOSED, so this is a false refusal on absurd input, not a hole. The
# nonce removes it without touching the expression's structure, the record
# framing, or the control flow.
# ===========================================================================

@test "sentinel: the token and the expression are ONE nonce generation" {
    # The invariant the whole design rests on. The two comparison sites
    # dereference the same variable, so they cannot disagree about the token —
    # the only way to break that is two nonce generations live in one process,
    # the expression built from one and the comparison made against the other.
    # That failure would NOT be loud: the refusal would stop matching and the
    # raw token would be exported as a config value.
    [[ "$_MANIFEST_CLI_YAML_SEQ_UNREPRESENTABLE" == '!!manifest:unrepresentable-sequence:'* ]]
    [[ "$_MANIFEST_CLI_YAML_SEQ_JOIN_EXPR" == *"\"$_MANIFEST_CLI_YAML_SEQ_UNREPRESENTABLE\""* ]]

    # Digits only. The token is spliced into a yq double-quoted string literal,
    # so a quote, backslash or newline here is an expression injection.
    local nonce="${_MANIFEST_CLI_YAML_SEQ_UNREPRESENTABLE#'!!manifest:unrepresentable-sequence:'}"
    [[ "$nonce" =~ ^[0-9]+$ ]]
}

@test "sentinel: a list holding the token verbatim is a VALUE, not a refusal (batch path)" {
    write_project_config "security:
  private_files:
    - '!!manifest:unrepresentable-sequence'
"
    unset MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
    local rc=0
    load_yaml_to_env "$PROJ/manifest.config.yaml" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ]
    [ "$MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES" = '!!manifest:unrepresentable-sequence' ]
}

@test "sentinel: a list holding the token verbatim is a VALUE on the per-key fallback too" {
    # Both paths must agree. If only one had been hardened, a config would be
    # accepted or refused depending on whether the file happens to contain a
    # YAML merge key — the one thing that decides which path runs.
    write_project_config "security:
  private_files:
    - '!!manifest:unrepresentable-sequence'
"
    _load_yaml_to_env_batch() { return 1; }

    unset MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
    local rc=0
    load_yaml_to_env "$PROJ/manifest.config.yaml" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ]
    [ "$MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES" = '!!manifest:unrepresentable-sequence' ]
}

@test "sentinel: control — a genuinely unrepresentable list still refuses on BOTH paths" {
    # The discriminator for the two tests above. Without it, deleting the
    # refusal outright would satisfy them both.
    write_project_config 'security:
  private_files:
    - name: .env
      why: secret
'
    run load_yaml_to_env "$PROJ/manifest.config.yaml"
    [ "$status" -eq 2 ]
    grep -q "list containing maps or nested lists" <<<"$output"

    _load_yaml_to_env_batch() { return 1; }
    run load_yaml_to_env "$PROJ/manifest.config.yaml"
    [ "$status" -eq 2 ]
    grep -q "list containing maps or nested lists" <<<"$output"
}

@test "sentinel: an exported nonce cannot reach the yq expression" {
    # The nonce is generated unconditionally and never read from the
    # environment, and this pins that. MEASURED with yq 4.53.6: splicing
    # _MANIFEST_CLI_YAML_SEQ_NONCE='"; .a) | ("x' into the expression does not make
    # yq fail — it makes yq exit 0 returning "x", which would rewrite EVERY
    # list-valued mapped key to an attacker-chosen value. A future `:=` on the
    # nonce would reopen exactly that.
    write_project_config 'security:
  private_files:
    - .env
    - mysecret.txt
'
    run env HOME="$SCRATCH/home" MANIFEST_CLI_PROJECT_ROOT="$PROJ" \
        _MANIFEST_CLI_YAML_SEQ_NONCE='"; .a) | ("x' \
        bash -c 'source "$1/tests/helpers/setup.bash"
                 load_modules >/dev/null 2>&1
                 unset MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES
                 set +e
                 load_yaml_to_env "$2" >/dev/null 2>&1
                 echo "rc=$?"
                 echo "value=[${MANIFEST_CLI_SECURITY_PRIVATE_ENV_FILES}]"' _ "$TEST_REPO_ROOT" "$PROJ/manifest.config.yaml"
    [ "$status" -eq 0 ]
    grep -q '^rc=0$' <<<"$output"
    grep -qF 'value=[.env,mysecret.txt]' <<<"$output"
}
