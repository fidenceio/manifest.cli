# Manifest Fleet Managers and Groups Design

This document defines planned behavior. A fleet will be managed from its own
repository, a **manager repository**, and not from a folder that contains its members.
Groups will be manager repositories too. The first release of this work, whose
CHANGELOG entry mentions `group root`, builds only the containment that protects
today's nested fleets, listed under
[What the first release builds](#what-the-first-release-builds). The [fleet design spec](FLEET_DESIGN_SPEC.md)
describes the current CLI. [Tracker §140](TRACKER.md#defer) records what is built,
what is open and what is decided, and tracker §3 records the uninstall defects behind
"Install, upgrade, uninstall and doctor"; this document does not.

## Why a manager repository

Today a fleet's root is a folder that holds the member checkouts and is itself a Git
repository. Everything Manifest commits there has to be told apart from the members
and files beside it. About 750 lines exist for that alone: the allowlist `.gitignore`
renderer and its normaliser, the carried-paths stager and verifier, the report of
files the root does not carry, the refusals of coordination-file and secret-shaped
names, and the group-root boundary. The same layout forbids a member path that leaves
the root, and it caused §93a's defect, where a member's override file had the same
name as the root's marker and was read as the root.

A manager repository holds the fleet's files and no member checkouts. It is an
ordinary repository with an ordinary `.gitignore`, so none of that machinery applies
to it. It can be cloned, reviewed and checked on its own, and it is where
`ship fleet manager` pushes.

## Concepts

- **Manager repository.** Holds one fleet's or one group's definition: its policy,
  roster, version, changelog and release snapshots. It holds no member checkouts.
- **Member repository.** A repository a manager lists. It carries its own release
  files and a `.manifest-cli/` folder that names its manager.
- **Workspace.** The local folder that holds the checkouts of a manager and its
  members side by side. It is not a repository.
- **Group.** A manager repository that a fleet's roster lists as one row. A fleet holds
  any number of groups, and a group holds one or more repositories.

## The manager repository

A manager repository contains:

| File | Purpose |
| --- | --- |
| `manifest.fleet.config.yaml` | The fleet's or group's definition: `fleet.name`, release policy, operations. |
| `manifest.config.yaml` | The policy every member inherits (today's layer 1.5). It is committed and pushed like any file, which settles tracker §138(a) for manager repositories. |
| `manifest.fleet.tsv` | The roster, in version 3 (below). |
| `FLEET_VERSION`, `CHANGELOG_FLEET.md` | The fleet's or group's version and history. |
| The release snapshot | Which commit and tag of each member a release recorded. |

**Name.** A manager repository's name comes from the fleet identity, not from a
folder: `<github.owner>/<fleet.name>.fleet`, for example `fidenceio/fidence.fleet` for a
fleet named `fidence` and `fidenceio/payments.fleet` for a group named `payments`. The
identity is the one tracker §94 uses for the releasing owner, produced by one function.
The manager records its own identity, and `ship fleet` and `ship fleet manager` refuse
to push when `origin` is a different repository, so a roster and its policy cannot be
pushed to the wrong place.

**Creating one.** `manifest init fleet` creates a manager repository in a new folder of
the workspace. With `--create-repo-private` or `--create-repo-public` it also creates
the GitHub repository under that name, as it already does for members. Creating a
repository stays explicit: neither flag, no repository.

## The `.manifest-cli/` folder in each repository

Each repository that Manifest manages has a `.manifest-cli/` folder for Manifest's own
files. The files a repository's users and tools need stay at its root: `VERSION`,
`CHANGELOG.md`, `README.md`, `docs/`, `.gitignore`, `.env.example`, `service.spec.yaml`
and `scripts/run-tests.sh`. A tag points at a commit of this repository, and those
files are what that commit has to contain.

`.manifest-cli/manager.yaml` names the repository's manager:

```yaml
manager: fidenceio/fidence.fleet
```

That one line is both the pointer to the policy the repository inherits and the
releasing owner that tracker §94 calls `fleet.released_by`: a repository is released
by the manager it names, and a fleet that lists it without being named only tracks it.
A repository in a group names the group's manager. A repository in no fleet has no
`manager.yaml`.

**Why `.manifest-cli/` and not `.manifest/`.** The name is the product's own, as in the
`MANIFEST_CLI_` variables and the `manifest-cli` install, so another tool is unlikely
to claim it. A common `.gitignore` rule hides the shorter name: under `*.manifest`,
which GitHub's Python template carries for PyInstaller, `git check-ignore` reports
`.manifest/manager.yaml` as ignored and `.manifest-cli/manager.yaml` as tracked
(checked 2026-12-05). A repository's own rules can still hide any folder, so Manifest
runs `git check-ignore` on `manager.yaml` when it writes the file and before every
ship. When the file is ignored, `init` adds the re-include `!.manifest-cli/` to the
repository's `.gitignore`, with a line saying why, and `ship` refuses and names the
rule.

**The same name in the home folder.** `~/.manifest-cli` is the install and state
root. In a repository whose top level is the home folder, such as a dotfiles
repository, the repository's folder and the install root are one folder. Install and
uninstall therefore never write or remove a path Git tracks (see "Install, upgrade,
uninstall and doctor").

**Keep Kubernetes-shaped YAML out of it.** A tool that applies every YAML file under a
folder could read `.manifest-cli/`. The folder holds only Manifest's own small files.

**Files that move later.** User recipes already live in `.manifest/recipes`
(`modules/recipe/manifest-recipe.sh:20`), and Manifest's other per-repository files
(`manifest.config.yaml` and `manifest.config.local.yaml`) are at the root. They stay where they are in the first delivery. Moving them into
`.manifest-cli/` is a rename, and an older CLI reads only the old names, so it happens
later and in order: readers of both names first, the writer second, the old names
last.

## Install, upgrade, uninstall and doctor

`~/.manifest-cli` holds both the install (`runtime/`, `current`) and the user's state:
`manifest.config.global.yaml`, `audit/`, trust records and `gh-rate/`. Measured on
2026-12-05 against a scratch home in the test container: `./uninstall-cli.sh -y`
removed the whole folder, including the global configuration, the audit log, a trust
record and the rate-limit epochs. Its output named only `remove dir:
…/.manifest-cli` and ended "All Manifest CLI artifacts removed", with exit 0.
`manifest uninstall` does the same. Its double confirmation for the global
configuration (`modules/system/manifest-uninstall.sh:310-328`) runs after the folder
holding it is already gone: answering `y` to the first prompt, or passing
`-y --force`, removed the global configuration with exit 0 and no second question
(reproduced in the container with a scratch home; the release installed at the time
runs the steps in the same order). Both paths lose the user's state. The commands below all exist today; this design changes what
they keep and check.

1. **State outlives the install.** `uninstall` removes the runtime: `runtime/`,
   `current`, the command link and the profile lines. It keeps the global
   configuration, audit log, trust records and rate-limit state unless `--purge` is
   given. The preview names every path it keeps and every path it removes. Both
   uninstall paths call one function, so the fix reaches both at once.
2. **Nothing a repository tracks is touched.** Install, upgrade, uninstall and
   `cleanup` refuse a path that `git ls-files` reports as tracked, which covers a
   repository rooted at the home folder. `cleanup` skips `.manifest-cli/`.
3. **Upgrade never rewrites state silently.** `upgrade` and `reinstall` switch
   `current` atomically, as they already do. A change to the global configuration's
   format is a versioned migration that keeps the old file beside the new one. Install
   and upgrade never edit a repository: a repository changes only through its own
   command, previewed and applied with `-y`, such as the migration below.
4. **`doctor` checks the repository it runs in.** It reports the CLI version against
   the workspace's minimum; whether `.manifest-cli/manager.yaml` is ignored, and by
   which rule; whether the manager's checkout is found and its `origin` matches the
   name; whether a `fleet: moved` tombstone is above the repository; and whether the
   global configuration is readable.

Rules 1 and 2 fix today's behavior and wait on nothing in this design, so they ship
before step 1 of the delivery order, as tracker §3's uninstall remainders (v) and
(vii). Rule 4's repository checks arrive with the
files they check.

## Finding the checkouts

A roster row records each member's `URL` and its `PATH` relative to the workspace, for
example `fidence.cli.manifest`. The manager's checkout is in the same workspace, so a
path never needs `..` and never leaves it.

A member finds its manager's checkout in the workspace by the identity in
`manager.yaml`, confirmed against the checkout's `origin`, never by folder name alone.
When the manager is not checked out, as in CI:

- previews run and say that the manager's policy was not read;
- `ship` refuses to apply, because a policy it has not read could forbid the release;
- `ship --fetch-manager` fetches the manager at its default branch into Manifest's state
  directory and continues. CI uses this.

Hydrating a fleet on a new machine starts from the manager: clone it, then
`manifest init fleet --connect` clones every member from its roster `URL` into the
workspace. That is the route tracker §95a repairs, and §95b's snapshot URLs let a
snapshot do the same.

## Configuration layers

A repository inherits the policy of the manager it names and of no other manager. A
group's repositories therefore load the same configuration whether the group ships on
its own or the fleet ships it, and the fleet's policy reaches a group's repositories
only through what the group's manager says. The order is otherwise today's: the user's
global file, the manager's `manifest.config.yaml`, the repository's own files, the
environment. Keys that name a program are refused from the manager layer, as they are
from the fleet layer today.

## Groups

A group is a manager repository that a fleet's roster lists as one row. Register a
group when some repositories need to ship on their own as well as with the fleet.
Repositories that only need to be picked for a release need no group: the fleet's
release selections already do that.

Groups are one level deep. A group's roster holds only repository rows, never another
group, and a group with no repositories is refused. Only the fleet's roster records
which groups belong to the fleet and whether each takes part in fleet releases; a
group's manager does not name the fleet.

From the fleet's manager, register a group by URL or by its checkout in the workspace,
with `manifest add fleet <url|path> --group`. The preview shows the group's ID, its
URL, the number of repositories it holds, and the initial release choice. `-y` records
the group with release inclusion off. Repeating the registration for the same ID
leaves the roster byte for byte unchanged, including any release choice made since.

Edit `RELEASE` in the fleet's roster to set **Include in fleet releases**. An excluded
group stays visible in fleet status and can still ship on its own. The group's own
roster decides which of its repositories take part, whether it ships on its own or with
the fleet. Excluding a group excludes every repository in it.

Run `manifest ship fleet patch` for a preview, then add `-y` to apply. The preview
prints the fleet's repositories and groups, each one's releasing owner, the planned
increment or finish action, manager updates, and the reason for each exclusion or
block. `ship fleet manager` applies to the current manager alone.

## The roster, version 3

The roster keeps `NAME`, `PATH` and `BRANCH`, and adds:

| Field | Values and meaning |
| --- | --- |
| `SELECT` | `member` or `benched`. Membership is independent of release participation. |
| `URL` | The repository's remote, with no credentials. Required on every row. |
| `KIND` | `repo` or `group`. A `group` row names a group's manager repository. |
| `GROUP_ID` | Required on a group row: the group's `<github.owner>/<fleet.name>`. Blank on repo rows. |
| `RELEASE` | `include` or `exclude`. An included row can be considered for release, subject to its own policy, ownership and the selected operation. |

```tsv
# Manifest fleet roster: 3
# SELECT	NAME	PATH	URL	BRANCH	KIND	GROUP_ID	RELEASE
member	payments	payments.fleet	git@github.com:fidenceio/payments.fleet.git	main	group	fidenceio/payments	exclude
member	web	fidence.web	git@github.com:fidenceio/fidence.web.git	main	repo		include
```

The line `# Manifest fleet roster: 3` identifies the format. Validate the header and row
types before reading membership. Reject version 3 fields or values when the marker is
missing, and reject legacy rows mixed into version 3. One reader and one writer serve
status, init, add, update, reconcile, docs, PR, ship and snapshots. That writer is
tracker §93c's single roster writer, extended with version 3, not a second writer. A
legacy roster keeps its behavior until it is migrated.

## Ownership and identity

A group's ID and a fleet's ID are `<github.owner>/<fleet.name>`, read from the manager's
committed files and built by the same function §94 uses. The folder and the
environment can change without changing the ID. A repository is released by the
manager its `manager.yaml` names. When the fleet releases a group, it releases the
group's repositories under the group's ID. A repository selected for release whose
`manager.yaml` is missing, unreadable or names another manager is fixed before apply.
Renaming an ID needs an explicit migration that rewrites the fleet's roster and the
affected repositories' `manager.yaml`.

## Release planning and recovery

One resolver produces the exact plan that preview and apply consume. It walks the
included groups, intersects each group's selections with its own release policy, and
resolves the releasing owner for every action. One command supplies the increment;
if any supported input would give a target a different increment, planning reports the
conflict. `--explain` remains a workflow description, and the preview shows concrete
targets.

The plan is a set of steps with dependencies, not only an order: each repository, each
group's manager after its own repositories, and the fleet's manager last. Preview,
apply and a parallel run ([tracker §139](TRACKER.md#defer)) all consume this one plan,
so a parallel run adds no scheduler of its own.

Plan under an identified operation, with mode, recipe revision, selection and policy,
repository refs, and fingerprints of the staged and working-tree content that apply can
commit. If an earlier preview no longer matches those inputs, apply stops and prints
the new plan. Changes to comments, scan timestamps and other display metadata do not
invalidate it. Validate and lock every participating manager and mutating repository
before anything is released. Repository locks use the Git common directory, so
linked worktrees contend; direct, group and fleet operations share these locks.

Persist intent and step progress in the manager's Git common directory before any
release effect, and reserve the affected managers and repositories with the operation
ID so a separate release cannot advance them between an interruption and recovery.
Record enough expected state before each step to verify its outcome after a crash: if
a tag push succeeded and the process stopped before saving progress, a retry checks
that the remote tag points at the expected commit before treating the push as done.

Write this operation record for every fleet ship, flat or grouped, so there is one
record and one recovery path. It keeps each member's status file, which a fleet ship
deletes today, and the recovery report is read from it. It is also what an operator, CI
or an agent reads to diagnose a failed member, and what a parallel run adds its
per-member logs and summary to.

Repeat the same command to resume an active operation; it reuses every completed
version, commit and tag. If an input that matters has changed, it shows which one and
keeps the original record. An explicit close ends an interrupted operation after
showing its verified completed and pending steps. A repeated apply after completion
adds no release while the inputs stay the same. `--force-bump` resumes only the same
active intent. `--local` and publishing stay separate intents.

## Snapshots

Finish each group's manager before the fleet's manager. The fleet's snapshot records
the ID and manager commit of each group that took part, and each group's snapshot
records its repositories' commits. Every snapshot row also records the repository's
URL and release tag (tracker §95b), so a snapshot can hydrate a workspace and a clone
of the manager can check each tag against its commit. Benched rows and excluded groups
stay out. Readers handle flat snapshots and snapshots that name groups, and
`revert fleet` keeps its detached, local viewer behavior.

## Migration from a nested fleet

Nested fleets keep working as they do in the first release until they are migrated. A migration
command, previewed first and applied with `-y`:

1. creates the manager repository from the root's definition, policy, roster, version,
   changelog and snapshots;
2. rewrites the roster as version 3, reading each member's `URL` from its `origin`;
3. turns each group root found inside the fleet into a group manager repository and a
   group row;
4. writes `.manifest-cli/manager.yaml` in each member and commits it there, by path. That
   commit counts as a release change, so each member's next ship releases a patch;
   the preview says so;
5. replaces the old root's `manifest.fleet.config.yaml`, and each old group root's,
   with `fleet: moved`. The first release and every later one stop on that value ("Cannot read
   fleet definition") for every repository whose nearest definition it is, and after
   this step every old definition is one, so an older CLI on another machine cannot ship a migrated member
   under the old root. A newer CLI follows `manager.yaml` first and does not walk up.

The preview must show the same release targets and routing before and after. The
workspace's minimum CLI version is the release that reads `manager.yaml`, and every
writer of the workspace, CI included, is upgraded before migrating.

## What the first release builds

The first release builds the containment that nested fleets rely on. None of it
registers or releases a group, and none of it is replaced by this design while nested
fleets exist.

- One root walk decides where a nested fleet's root is, for configuration loading and
  fleet mode alike.
- A folder below a nested root that holds its own fleet definition is a group root. It
  is a boundary for discovery, roster loading, `init fleet`, `add fleet` and adoption. A
  roster row that names a group root, or a path inside one, stops the commands that
  load the roster (`ship fleet` and its preview among them; `status fleet` and
  `revert fleet` still run, and `plan fleet` leaves the row out), and `add fleet` and
  `reconcile fleet` refuse such a path. A
  `manifest.fleet.config.yaml` that is empty or holds only comments counts as such a
  root.
- A malformed fleet definition stops configuration loading and names the file when the
  walk upward from a repository reaches it before any valid definition: the nearest
  definition decides, so a malformed file above a valid group root is never read.
  Migration step 5 relies on this, which is why it replaces every old definition.
- `ship fleet` takes every member's repository lock before it releases any member, all or
  nothing, keyed on the Git common directory. The nested root's own lock is still
  keyed on its folder path.

The tests that guard these are
[`fleet_root_resolve.bats`](../tests/fleet_root_resolve.bats),
[`config_fleet_layer.bats`](../tests/config_fleet_layer.bats),
[`fleet_ship_outcome.bats`](../tests/fleet_ship_outcome.bats), and
[`ship_repo_lock.bats`](../tests/ship_repo_lock.bats).

## Delivery order

1. **Foundations.** The single roster reader and writer with version 3 (§93c), the
   identity function (§94), and the `.manifest-cli/manager.yaml` reader with its
   `git check-ignore` check. Test legacy flat parity, older clients reading a version 3
   roster, and an ignored `.manifest-cli/`.
2. **Manager repositories for flat fleets.** `init fleet` creates one; `add fleet` takes
   a URL or a workspace path; members inherit through `manager.yaml`; the push checks
   `origin`; `--fetch-manager`. A manager ship takes the same member locks as a nested
   `ship fleet`, and its own lock is keyed on its Git common directory, not a path. Test a member with its manager absent (preview runs,
   apply refuses), a member naming another manager, and inheritance parity with a
   nested fleet.
3. **Groups and the shared resolver.** Group registration and status, and the ship
   preview for a fleet with several groups. Test exclusion, a group with no
   repositories, a group inside a group, overlapping writers, PR routing, and
   configuration and gate parity between a group shipped on its own and by the fleet.
4. **Durable execution and snapshots.** The operation record, resume and close, and
   versioned snapshots with URLs and tags. Inject failures after repository commit,
   tag and push, and after group and fleet manager commits, including a crash before
   progress is saved. Test concurrent group and fleet commands and `--local`.
5. **Group release apply and migration.** Enable group release once step 4's cases
   pass, then the migration command, with its preview compared against the old plan.
   Update help and recipe descriptions in the same changes, and document the upgrade
   order before the first migration of an active workspace.
