# Migration Guide

This guide is for two kinds of reader.

- **You are upgrading Manifest.** Read the sections below from the top. They run from
  the newest change to the oldest. Each one says what changed, who is affected, and
  what to do. Stop when you reach the version you are upgrading from.
- **You are new to Manifest.** Read two sections first:
  [The preview / apply model](#the-preview--apply-model) and
  [The release gate](#the-release-gate). Most of the changes in this guide follow from
  one rule those sections explain:

**Manifest shows you the plan and changes nothing until you explicitly say go.**

## A release that paused for its notes does not run every test twice — the newest change; its release is the first CHANGELOG entry that mentions `tests only what changed since the pause`

- *What changed.* A ship that pauses for its release notes had already run the full test
  suite, and running the command again ran all of it a second time. The second run now
  tests only what changed since the first: the notes, the files Manifest wrote, and
  anything you committed or added during the pause. It applies when the first run passed
  within `release.gate_grace_within` (default `60m`) on the same operating system.
  Anything the change map cannot place still runs the full suite.
- *Also changed.* A release starts a grace period only when its own gate ran the full
  suite. Before, a release shipped with `release.gate: none` could pick up the record of
  an earlier full run that was never released.
- *Who is affected.* Only projects whose auto-detected `scripts/run-tests.sh` implements
  `--changed`. The runner `manifest init` writes does not, so those projects run in full
  both times, as before.
- *What to do.* Nothing. Set `release.gate_grace_within: off` to always run everything.

## Release notes keep a conventional commit subject as written — its release is the first CHANGELOG entry that mentions `a conventional commit subject keeps its lowercase type`

- *What changed.* The changelog and the GitHub Release body used to capitalise the first
  letter of every commit subject, so `fix(ship): …` was published as `Fix(ship): …`. A
  subject that opens with a lowercase type and a colon (`docs: …`, `fix(ship): …`,
  `feat!: …`) is now published as written. Any other subject is still capitalised.
- *Who is affected.* Anyone whose tooling reads the changelog or Release bodies and matches
  the capitalised form.
- *What to do.* Make such a match ignore case. Entries already published are not rewritten.

## A ship ignores CI runs for pull requests — its release is the first CHANGELOG entry that mentions `ignores CI runs for pull requests`

- *What changed.* Before a publishing release, `manifest ship` looks up the latest
  completed run of the `tests` workflow on the default branch. GitHub finds those runs by
  branch name, so the list also held runs for pull requests from a fork whose own branch
  had that name. On a public repository, a stranger's failed run could stop your release,
  and a stranger's passing run could hide a failure on your branch. Runs for pull requests
  are now ignored. Runs started by a push, a schedule or by hand still count.
- *Who is affected.* Anyone who publishes from a repository other people can fork. If your
  `tests` workflow runs only for pull requests, the release now prints `CI verdict:
  unverified` and goes on.
- *What to do.* Upgrade. If `tests` runs only for pull requests, add a `push` trigger for
  the default branch so that a release has a result to read.

## A ship says CI is green only for the commit at the head of the branch — its release is the first CHANGELOG entry that mentions `CI green only for the commit at the branch head`

- *What changed.* Before a publishing release, `manifest ship` reads the latest completed
  run of the `tests` workflow on the default branch. When that run had passed, it printed
  `CI green` without checking which commit the run had tested, so a run from weeks ago
  counted. It now compares that commit with the head of the branch on `origin`. If they
  differ, or the head cannot be read, it prints `CI verdict: unverified` with the run and
  its commit, and the release goes on. A failed run still stops the release, whichever
  commit it tested. `manifest init`'s ship check prints the same lines.
- *Who is affected.* Anyone whose `tests` workflow does not run on every push: Actions is
  off, or a `paths:` filter skips some pushes. You also see the new line while the run for
  your latest push is still in progress. No exit status changes.
- *What to do.* Nothing, unless a script looks for the `CI green` line. To get that line
  back, let the workflow finish on the latest commit before you ship.

## Install and uninstall clear `MANIFEST_CLI_` variables only — its release is the first CHANGELOG entry that mentions `clears MANIFEST_CLI_ variables only`

- *What changed.* Every Manifest variable starts with `MANIFEST_CLI_`. The installer,
  `manifest reinstall` and `manifest uninstall` also removed exports of any other variable
  whose name starts with `MANIFEST` and an underscore from your shell profile. Those are
  yours and now stay. A `MANIFEST_CLI_` name that contains a digit is now removed too; it
  used to be left behind.
- *Who is affected.* Anyone whose shell profile exports a variable of their own that
  starts with `MANIFEST` and an underscore but not with `MANIFEST_CLI_`.
- *What to do.* If such a line went missing, copy it back from the backup beside the
  profile, named `<profile>.manifest-backup-<date>-<time>`. Manifest does not
  read a variable without the `MANIFEST_CLI_` prefix, so delete an old one by hand if you
  do not want it.

## Install and uninstall keep your own `source` lines — its release is the first CHANGELOG entry that mentions `user's own source lines`

- *What changed.* The installer, `manifest reinstall` and `manifest uninstall` removed
  every line of your shell profile that sourced a path containing `manifest`, such as
  `source ~/dotfiles/manifest-aliases.sh`. They now remove a `source` line only when its
  path starts with a Manifest install folder: `~/.manifest-cli`,
  `/usr/local/share/manifest-cli` or `/opt/manifest-cli`. A line you added for a
  Homebrew or custom install folder now stays after an uninstall; delete it by hand.
- *Who is affected.* Anyone whose profile sources a file of their own with `manifest` in
  its path, Kubernetes manifests included.
- *What to do.* If such a line went missing, copy it back from the backup beside the
  profile, named `<profile>.manifest-backup-<date>-<time>`.

## Fleet files keep their permissions, and a failed roster update leaves the roster as it was — its release is the first CHANGELOG entry that mentions `fleet file Manifest rewrites keeps its permissions`

- *What changed.* Manifest gave the fleet root's `.gitignore`, its version file and
  `manifest.fleet.tsv` your default permissions each time it rewrote them, so a file you
  had made private became readable by others. Each now keeps the permissions it has.
  `manifest update fleet -y` and `manifest init fleet -y` also replaced
  `manifest.fleet.tsv` with a cut-short copy when building the new list failed or
  the disk was full, and reported success. The file is now left as it was, and the command says so and exits 1.
  The new list is no longer staged in `manifest.fleet.tsv.tmp`, which replaced a file of
  yours with that name.
- *Who is affected.* Anyone with a fleet root whose files have permissions other than
  the default, and any script that relied on exit 0 from those two commands.
- *What to do.* If you had restricted one of these files, check its permissions and set
  them again once. If either command now exits 1, fix the reason it prints and run it
  again. `manifest update fleet -y` may already have added the new members to
  `manifest.fleet.config.yaml`; only the roster is unchanged.

## A `docs/INDEX.md` that is a link with no target is left alone — its release is the first CHANGELOG entry that mentions `docs/INDEX.md that is a link with no target`

- *What changed.* `manifest docs` and each `manifest ship` create `docs/INDEX.md` when
  it is missing. When that path was a link to a file that did not exist, they created
  the file the link named, wherever it was, outside the project included. When it was a
  directory, the write failed and was still reported as generated. Both are now left as
  they are, with a warning that names the path; only a missing index is created.
- *Who is affected.* Anyone whose `docs/INDEX.md` is a folder, or a link to a file that
  does not exist, including in a repository you cloned. A link to an existing file works
  as before.
- *What to do.* If a link there pointed outside the project, check the file it named
  and remove it if Manifest created it.

## A release and `manifest cleanup` no longer delete files inside the archive — its release is the first CHANGELOG entry that mentions `temporary-file sweep leaves the archive alone`

- *What changed.* Each `manifest ship` and `manifest cleanup repo -y` deletes temporary
  files: `.DS_Store` and `Thumbs.db` anywhere in the project, and `*.tmp`, `*.temp`,
  `*.bak`, `*.backup` and `*~` under the docs folder. That sweep also reached into the
  archive. A `.DS_Store` there was always removed, and when `docs.archive_folder` named a
  folder under `docs/`, or a `docs/zArchive/` was left in place beside it, an untracked
  `.bak` or `.tmp` file you had archived was deleted too. The sweep now leaves the
  documentation archive, a `docs/zArchive/` not yet moved, and the `files.archive_dir`
  root (`zArchive/` by default) alone, as the empty-folder sweep already did.
- *Who is affected.* Anyone who keeps `.bak`, `.tmp` or similar files in an archive under
  `docs/`. A file git tracks was never deleted.
- *What to do.* Nothing. A file the sweep deleted before this release is not recovered
  by it; look for it in a backup.

## Fleet files no longer record a member's origin password — its release is the first CHANGELOG entry that mentions `member origin's password`

- *What changed.* `manifest plan fleet -y` wrote each member's origin URL into
  `manifest.fleet.plan.yaml`, and `manifest reconcile fleet -y` copied it into
  `manifest.fleet.config.yaml`. When that URL was written as
  `https://<user>:<password>@host/…`, both files held the password, and both sit at the
  fleet root, which a fleet root release commits and pushes. Both commands now write
  `https://host/…`, which still clones: Git asks your credential helper for the secret.
- *Who is affected.* Anyone who ran either command in a fleet with a member whose origin
  carries a password or token.
- *What to do.* Search both files, and the fleet root's history, for the password:
  `git log -p -- manifest.fleet.plan.yaml manifest.fleet.config.yaml`. If it is there and
  was pushed, treat it as exposed and replace it. Then take it out of the member's origin:
  use a credential helper or an SSH remote.

## A release and `manifest doctor` no longer print a password held in the origin URL — its release is the first CHANGELOG entry that mentions `origin URL's password`

- *What changed.* When a repository's `origin` is written as
  `https://<user>:<password>@host/…`, every `manifest ship` printed that URL whole on
  its `git repo:` line, and `manifest doctor` printed it on its `Origin remote` line.
  Both, and five more lines that print a remote, now show
  `https://[REDACTED]@host/…`. A URL without a password prints as before.
- *Who is affected.* Anyone whose `origin`, or another remote, carries a password or
  token in the URL, and who has kept or shared the output of a ship or of
  `manifest doctor`: a terminal log, a CI log, a pasted report.
- *What to do.* Treat a credential that appeared in such output as exposed and replace
  it. Then take it out of the URL: use a credential helper or an SSH remote.

## A private-file list written with spaces, semicolons or quotes is scanned — its release is the first CHANGELOG entry that mentions `separated by spaces, semicolons or quotes`

- *What changed.* `security.private_files` is a comma-separated list. Written as
  `.env mysecret.txt`, as `.env;mysecret.txt`, or with quotes around each name, it was
  read as names that match no file, and `manifest security` and the pre-commit check
  reported a clean repository while a listed file was tracked. Each entry is now read
  every way it can be: as written, without surrounding quotes, and as each piece
  between spaces, tabs and semicolons.
- *Who is affected.* Anyone whose list is not separated by commas. The check can now
  fail where it passed, because it finds a file it was told to look for.
- *What to do.* If the check now names a tracked file, that file is in your list and in
  Git: remove it from Git, or from the list. Write the list with commas.

## A list Manifest cannot read stops the release instead of being cut short — its release is the first CHANGELOG entry that mentions `refused by name`

- *What changed.* Two settings are comma-separated lists: `version.sync` and
  `env.naming_allow`. Set through the environment (`MANIFEST_CLI_VERSION_SYNC`,
  `MANIFEST_CLI_ENV_NAMING_ALLOW`) as a multi-line value or in YAML list form
  (`- a`, `[a, b]`), each was cut to its first line. For `version.sync` that line named
  no file, so the release bumped `VERSION`, printed one "not found" line, and committed
  your `package.json` one version behind. Now `manifest ship` stops before it writes
  anything and names the setting, and the naming check fails and names it.
- *Who is affected.* Anyone who exports either variable in a form other than one
  comma-separated line. A list in `manifest.config.yaml` is not affected, in either
  the comma form or the YAML list form.
- *What to do.* Write the value as one line: `MANIFEST_CLI_VERSION_SYNC="package.json, app/package.json"`.
  If a past release went out with a package file behind `VERSION`, set its version by
  hand once; the next release keeps it in step.

## Uninstall and reinstall keep your shell profile's permissions and your own PATH line — its release is the first CHANGELOG entry that mentions `user's own PATH line`

- *What changed.* `manifest uninstall`, `manifest reinstall` and the installer remove
  the lines Manifest added to `~/.zshrc`, `~/.bashrc` and the other profiles. That
  rewrite left the profile readable only by its owner (mode `600`), and it removed any
  `export PATH=` line that mentioned `.local/bin`, including one you wrote yourself,
  such as `export PATH="$HOME/.local/bin:$PATH"`. It now keeps the profile's
  permissions, removes only the exact line the installer writes, makes a backup only
  when it changes the file, and leaves the profile untouched when the rewrite fails. A
  profile that is a link, such as one kept in a dotfiles folder, is no longer replaced
  by a regular file: it is left as it is, and the output says to remove Manifest's line
  from the file the link points to.
- *Who is affected.* Anyone who has run an install, uninstall or reinstall and whose
  profile had a PATH line of their own for `~/.local/bin`. Tools installed there, such
  as pipx, may have dropped off the PATH.
- *What to do.* Look in your profile for the line and put it back if it is gone. Each
  earlier rewrite left a copy beside the profile, named
  `<profile>.manifest-backup-<date>-<time>`. To restore the usual permissions:
  `chmod 644 ~/.zshrc`.

## A release keeps a changelog that carries the old generator's marker — its release is the first CHANGELOG entry that mentions `old generator marker`

- *What changed.* When the root `CHANGELOG.md` contained the phrase
  `Generated by Manifest CLI v`, a release replaced the whole file with a `# Changelog`
  heading and the new entry. Nothing in current Manifest writes that phrase, so it came
  from a file an old version generated, or from a person. Every existing changelog now
  keeps its text below the new entry.
- *Who is affected.* Anyone whose `CHANGELOG.md` carried that phrase when they
  released with a version older than this one. It happened once per repository, on the
  first such release.
- *What to do.* If earlier entries are missing from your changelog, they are in Git:
  `git log -p -- CHANGELOG.md` shows the release commit that removed them.

## Two fleet files keep their permissions — its release is the first CHANGELOG entry that mentions `readable only by its owner`

- *What changed.* Adding a service to a fleet whose `manifest.fleet.config.yaml` has
  another top-level key after `services:`, and every fleet ship that moved a member and
  so rewrote `manifest.fleet.snapshot.json`, left that file readable only by its owner
  (mode `600`). Both files are committed at the fleet root, and Git records no read bits,
  so nothing showed in a diff. Both now keep the permissions they had.
- *Who is affected.* Anyone who keeps a fleet root and has added services or shipped the
  fleet.
- *What to do.* A file already at `600` stays at `600`, because the permissions it has
  are now kept. To put back the usual permissions, run, at the fleet root:
  `chmod 644 manifest.fleet.config.yaml manifest.fleet.snapshot.json`.

## The installer installs only Manifest's own pre-commit hook, and never through a link — its release is the first CHANGELOG entry that mentions `leads out of the repository`

- *What changed.* Three things, all in `install-cli.sh` run inside a Git checkout.
  It installed whatever the checkout's `.git-hooks/pre-commit` held, so in a repository
  with its own `.git-hooks/` folder it enabled that repository's hook under Manifest's
  name. It now installs that file only when its header line reads
  `# Manifest CLI Pre-Commit Hook`, and otherwise says the file is not Manifest's and
  installs nothing. It wrote into the hooks folder by its path as written, so a
  `core.hooksPath` folder, or `.git/hooks` itself, that is a link to a folder outside the
  repository received the hook. It now compares real paths and installs nothing when the
  folder leads outside the work tree and the Git directory. And it copied onto the
  target, so a target that was a hard link to a file elsewhere had that file overwritten.
  The hook is now staged beside the target and renamed into place, which replaces only
  that name.
- *Who is affected.* Anyone who runs the installer inside a repository whose
  `.git-hooks/pre-commit` is not Manifest's, or whose hooks folder is a link to a
  folder outside the repository.
- *What to do.* Nothing. To run hooks kept in a shared folder outside the repository,
  copy Manifest's hook there yourself; the installer no longer does it for you.

## The release gate runs one test job per CPU — its release is the first CHANGELOG entry that mentions `release.gate_jobs`

- *What changed.* The gate passed `--jobs 1` to an auto-detected
  `./scripts/run-tests.sh`, so it ran serially on every host. A new setting,
  `release.gate_jobs`, defaults to `auto`: one job per CPU when GNU parallel is
  installed, and one job when it is not, with a line in the ship's output saying so. The
  runner receives a number, never the word `auto`. A whole number is used as given.
- *Who is affected.* Anyone whose gate is an auto-detected `./scripts/run-tests.sh` and
  whose machine has GNU parallel installed. A runner of your own now receives
  `--jobs <your CPU count>` instead of `--jobs 1`. A `release.gate_command` is not
  affected.
- *What to do.* Nothing, to run faster. If your runner or your tests cannot run in
  parallel, set `release.gate_jobs: 1` in `manifest.config.yaml`, so that it holds for
  everyone who ships the project.

## The installer leaves your own pre-commit hook in place — its release is the first CHANGELOG entry that mentions `pre-commit hook that is not Manifest's`

- *What changed.* Run in a Git checkout that carries `.git-hooks/`, `install-cli.sh`
  copied that folder's `pre-commit` over the hook already in place, keeping a
  `.backup.<time>` copy beside it; when the hook was a link, the file it pointed to was
  overwritten. It now replaces a hook only when it is an earlier copy of Manifest's own
  (its header line reads `Manifest CLI Pre-Commit Hook`). Any other file, and any link,
  is left as it was, and the installer says the shipped hook is not running.
- *Who is affected.* Anyone who runs the installer inside a checkout of Manifest CLI, or
  a fork of it, with a pre-commit hook of their own already in place.
- *What to do.* Nothing, to keep your hook. To run the shipped hook instead:
  `git config core.hooksPath .git-hooks`.

## Uninstall leaves what Manifest did not install — its release is the first CHANGELOG entry that mentions `plugin data`

Seven changes to `manifest uninstall`, `manifest reinstall` and `./uninstall-cli.sh`,
and one to `install-cli.sh`. Each closes a case where a path that was not Manifest's was
removed, most of them with exit `0`.

- **A folder a plugin declares as its data is kept unless you pass `--purge`.** A
  plugin can list folders it owns in a `<name>.data-dirs` file. Uninstall used to
  remove every folder listed, by default, and a plugin could list any folder under
  your home folder: one that listed `$HOME/Documents` had it removed. Now those
  folders are your state, like your configuration. The plan names each one as kept,
  with the file that declares it. With `--purge` they are removed, except one that
  resolves to somewhere outside your home folder, one that holds `~/.manifest-cli`,
  and one Git tracks: each of those is named as refused and the command exits `1`. A
  listed path with a `..` or `.` component is ignored. `./uninstall-cli.sh` run
  without the rest of the source checkout beside it leaves plugin data alone, with or
  without `--purge`.
- **A directory named by `MANIFEST_CLI_INSTALL_DIR` or `MANIFEST_CLI_INSTALL_LOCATION`
  is emptied of what the installer put there, not removed whole.** It used to be
  removed with everything in it once it held a `runtime/` folder, so a shared folder
  such as `~/tools` lost every other tool's files. Now uninstall removes `runtime/`,
  a `current` or `current.new` link that points into it, and, for an install laid out
  flat, `modules/`, `docs/`, `examples/`, `completions/` and `VERSION`. If nothing else is left the directory is removed. If
  something is, it stays, the output names what it still holds, and the command exits
  `0`. The plan shows both.
- **A file named `manifest.config.global.yaml` no longer makes a directory an
  install.** A directory holding that file and nothing of the installer's was removed
  whole. It is now refused like any other directory that is not an install.
- **A working copy is refused whatever keeps its history.** A directory with a `.git`
  was already refused as a source checkout. So now is one with a `.jj`, `.hg`, `.svn`,
  `.bzr`, `.sl`, `.pijul`, `_darcs`, `.fslckout`, `_FOSSIL_` or `CVS` entry, or with a
  `.gitignore`, `.gitattributes` or `.github`. The last three are what a Git work
  tree whose Git directory is kept somewhere else usually still shows; one with none
  of them is not recognised.
- **A directory that was refused no longer vouches for a `manifest` program inside
  it.** With the variable naming a directory that is not an install, a program called
  `manifest` found inside it was still removed. It is now left alone unless it is the
  installer's own wrapper.
- **`./uninstall-cli.sh` works when it is the only file you have.** Copied out of the
  checkout and run alone, it stopped at `command not found` before removing anything.
  It now removes the command and the caches. It cannot tell the installed CLI from
  your state, or ask Git what it tracks, without the rest of the checkout, so it names
  `~/.manifest-cli` as refused and exits `1` when that folder exists, and under
  `--purge` it refuses the config files too.
- **A directory with a space in its name is no longer skipped.** `manifest uninstall`
  split the list of install directories on spaces, so one named `my tools` was left in
  place with exit `0`.
- **`install-cli.sh` refuses a custom `MANIFEST_CLI_INSTALL_LOCATION`.** The installer
  put the new version under that location and then switched the `current` link in
  `~/.manifest-cli`, so the link pointed at a version that was not there: a first
  install failed its own check, and a later one left an unused copy behind. It now
  stops before installing anything, Docker Desktop included, and says what to unset.
  Naming `~/.manifest-cli` itself is still accepted. `manifest reinstall` on a source
  install passes the location on from `MANIFEST_CLI_INSTALL_DIR` or the `install.dir`
  setting, so it stops the same way when either names another directory.

Two labels changed with this. The plan's `Would remove data directory` line is gone:
cache directories are listed as `Would remove cache directory`, and plugin data as
`Would keep` or, with `--purge`, `Would remove`. In `./uninstall-cli.sh` the line
`remove data dir:` is now `remove cache dir:`.

- *Who is affected.* Anyone with a Manifest Cloud plugin that keeps data; anyone who
  sets `MANIFEST_CLI_INSTALL_DIR`, `MANIFEST_CLI_INSTALL_LOCATION` or `install.dir`;
  anyone who reads the uninstall output in a script.
- *What to do.* To remove plugin data as before, run `manifest uninstall --purge` or
  `./uninstall-cli.sh --purge`. If you installed with `MANIFEST_CLI_INSTALL_LOCATION`,
  `MANIFEST_CLI_INSTALL_DIR` or `install.dir` naming another directory, unset it and
  run `install-cli.sh` again; the install goes to `~/.manifest-cli`.
  If a directory is kept with other files in it, remove it yourself when you are sure
  of what it holds.

## A release no longer rewrites your Markdown — its release is the first CHANGELOG entry that mentions `markdown check reports only`

**`manifest ship` no longer edits `README.md` or the `.md` files under `docs/`.** Just
before the release commit, it used to remove trailing whitespace from those files and
reduce every run of blank lines to one, then commit the result as part of the release.
The preview did not mention this. Two trailing spaces are how Markdown writes a line
break, so those breaks were lost, and so was whitespace inside fenced code blocks. Now
the same check reads the files and reports what it finds, such as
`Trailing whitespace found`, and leaves them as you wrote them. The release commit
carries only what the release itself writes.
**Who is affected:** projects whose README or docs have trailing whitespace or repeated
blank lines. Each ship now reports those files and does not change them. **What to do:**
nothing, unless you relied on the ship to tidy those files. If you did, tidy them in
your editor or with a Markdown linter, and commit the result yourself.

## One archive root, a grace period after a ship, and release notes that describe the release — its release is the first CHANGELOG entry that mentions `zArchive/docs`

**Old documentation now lives in `zArchive/docs/`, not `docs/zArchive/`.** `docs/` holds
current documentation only, and every retired file is under one root, `zArchive/`
(`files.archive_dir`). If your project has a `docs/zArchive/`, your next `manifest ship`
moves its contents into `zArchive/docs/`, and `manifest cleanup` shows the move first.
Tracked files move with `git mv`, so their history follows them. A name that already exists in
`zArchive/docs/` is never overwritten: that entry stays where it is and is named, so you
can compare the two. Nothing is moved out of the project: when `zArchive` is a link to a
folder outside it, or the archive folder you configured climbs out with `..`, both this move
and each ship's archiving of old reports are skipped. A warning names the folder, and the
files stay where they are. A link to a folder inside the project still works.
**Who is affected:** projects with a `docs/zArchive/`. **What to do:**
nothing, unless you set `docs.archive_folder` yourself. A folder of your own is kept
and never moved. The old default value, `docs/zArchive`, which the installer wrote into your
configuration, now means `zArchive/docs`.

**The release gate has a grace period.** When the last ship's full test run passed
within `release.gate_grace_within` (default `60m`), on the same operating system, and
HEAD's latest tag is still that ship's own tag, the next ship's gate runs only the tests
for what changed since that tag, uncommitted and untracked files included. Anything the
change map cannot place still runs the full suite, and a narrowed ship does not start a
new window. Set `release.gate_grace_within: off` to always run everything. **Who is
affected:** only projects whose auto-detected `scripts/run-tests.sh` implements
`--changed` (its source has a case arm for it); the gate passes that flag to no other
runner, and a `release.gate_command` of your own is never narrowed. The runner
`manifest init` writes does not implement it, so those projects run in full as before.
If you add `--changed` to your own runner, it receives the changed paths, one per line,
in `MANIFEST_CLI_TEST_CHANGED_PATHS`.

**The release's documentation review covers the release.** It used to look only at
the version commit's own files, `VERSION` and `CHANGELOG.md`, so it always reported
low impact. It now reviews every file changed since the previous tag.

**A ship that sweeps up uncommitted work now pauses so you can confirm its release
notes.** Work committed by `manifest ship` itself ("Auto-commit before Manifest
process") has no message anyone wrote, so its CHANGELOG bullets used to read "Update 7
files before release". Manifest now drafts them from the diff: each file, whether it
was added, changed, removed or renamed, and the functions or headings it touched. Then
it stops before the release commit with exit 4 and a brief. Re-run the same command to
accept the draft, or edit `CHANGELOG.md` first. **Who is affected:** anyone who ships with
uncommitted changes, including scripts that run `manifest ship … -y` on a dirty tree:
they now exit 4 the first time. CI never pauses, and neither does a ship whose only swept
files are ones Manifest created itself. **What to do:** commit your work with a real message
before shipping, which is the best fix, or re-run after the pause. `docs.handoff: off` restores
the old behaviour. The new default is `docs.handoff: sweep`. For a script: by exit 4 the
auto-commit, the sync and the version bump have already happened, but no release
commit, tag or push. Treat 4 as "run the same command again", with the same increment;
that run re-runs the gate, then verifies and commits. Set `MANIFEST_CLI_DOCS_HANDOFF=off`
in the script's environment to never pause.

## Uninstall keeps your configuration and state — its release is the first CHANGELOG entry that mentions `uninstall --purge`

**What changed.** `manifest uninstall`, the uninstall phase of `manifest reinstall`, and
`./uninstall-cli.sh` used to remove all of `~/.manifest-cli`. That folder holds the
installed CLI and also your global configuration, the audit log, trust records and
rate-limit state. The standalone script named only the folder and said every artifact
was removed. `manifest uninstall` was documented to ask before deleting the global
configuration, but it removed the folder holding it first, so the question was never
asked. `install-cli.sh` removed the same folder whenever it installed through Homebrew,
including a re-run on a machine already installed with Homebrew, and then wrote a
default global configuration in its place.

Now all four remove only the installed CLI from that folder (`runtime/`, `current`,
the `ide/` command catalog the installer writes, and the files an older install put
there directly) and keep everything else. Older config files outside it, such as
`~/.manifestrc`, are kept too. The plan lists each path as kept or removed. If
`~/.manifest-cli` is a symbolic link, its contents are handled the same way and the
link itself stays.

`manifest uninstall` and `./uninstall-cli.sh` take a new `--purge` flag, which removes
your configuration and state as well. `manifest uninstall --purge` asks before deleting
the global configuration unless `--force` is given; `./uninstall-cli.sh --purge -y`
does not ask. `manifest reinstall` and `install-cli.sh` have no such flag and always
keep your configuration and state.

A path Git tracks is not removed, with or without `--purge`. It is named as refused
and left in place, and so is a path inside a repository that Git cannot open. After a
refusal `manifest uninstall` and `./uninstall-cli.sh` exit `1`; `manifest reinstall`
and `install-cli.sh` report it and carry on. A tracked path that would have been kept
anyway is simply kept. A `~/.manifest-cli` that is itself a Git repository keeps its
`.git`.

One case is not detected: a work tree whose Git directory is kept somewhere else, with
no `.git` in the work tree (the bare-repository dotfiles setup,
`git --git-dir=… --work-tree=$HOME`). Git run inside such a folder does not find the
repository, so its tracked files are treated as untracked. If you keep your home
folder that way, run the plan first and check what it lists as removed.

- *Who is affected.* Anyone who runs uninstall expecting a clean slate, anyone who
  switches to Homebrew with `install-cli.sh` expecting the old folder gone, and anyone
  who keeps their home folder in a Git repository.
- *What to do.* To remove everything as before, run `manifest uninstall --purge` or
  `./uninstall-cli.sh --purge`. If a tracked path is refused, remove it from your
  repository first, or leave it.

## A fleet stops at a group's root, and locks every member before it ships — its release is the first CHANGELOG entry that mentions `group root`

**What changed.** Four changes to how Manifest finds a fleet and ships it. Each of them
can make a command that used to succeed exit non-zero.

**Only a fleet definition makes a fleet root.**

- *What changed.* A folder used to be a fleet root whenever it held a
  `manifest.fleet.config.yaml`. It is still a root when that file has a top-level
  `fleet:` map, which every `manifest init fleet` writes, or `fleet:` with no value, or
  holds no content at all
  (empty, blank lines or comments). A file of keys with no `fleet:` key,
  such as a member's own file holding `team: payments`, no longer makes its folder a
  root, so that member is read as part of the fleet above it again. A file Manifest
  cannot classify is now an error: `fleet:` set to a single value such as
  `fleet: demo`, `fleet:` set to a list, a file that is a list or a single value
  other than null, a
  file with more than
  one YAML document, and YAML that does not parse. Manifest prints
  `Cannot read fleet definition: <path>`, then what is wrong with the file and how to
  fix it, and stops loading configuration for every repository in that folder or
  below it, `manifest ship repo` included. Discovery and `manifest plan fleet` do not
  stop: they leave that folder out, as they leave out a group's.
  The search upward for a fleet root used by fleet commands stopped after ten folders.
  It now goes to `/`, as configuration loading always did.
  A fleet root is now always its physical path, with symlinks resolved, including one
  set in `MANIFEST_CLI_FLEET_ROOT`. A fleet reached through a symlink reports its
  root and member paths by their real location: on macOS a fleet under
  `/var/folders/...` reports `/private/var/folders/...`, and one under a symlinked
  `~/code` reports the folder it points to. `manifest add fleet <path>` records the
  path relative to the fleet root whether or not you type it through a symlink above
  the root. It refuses a path whose real location is outside the fleet root with
  `'<path>' is not inside the fleet root '<root>'.` That includes `../<folder>`, the
  root itself, and a path through a folder inside the root that links outside it.
  `manifest add fleet` used to record a relative path such as `./../<folder>`, and
  wrote an absolute path outside the root as an entry no command could use.
- *Who is affected.* A fleet whose root file has content but no `fleet:` key, and
  anyone with an unclassifiable file of that name in a repository they release or in
  any folder above it. Scripts that compare a fleet path from Manifest with a path
  that goes through a symlink. Anyone who adds a member outside the fleet root with
  `manifest add fleet`; members already listed are read as before.
- *What to do.* Give the root file a `fleet:` map, for example
  `fleet: {name: <name>}`. Fix or delete a stray file. Resolve both sides with
  `pwd -P` before comparing paths. Keep a new member's checkout inside the fleet root,
  or release it on its own.

**A fleet's roster cannot list a repository that belongs to another fleet inside it.**

- *What changed.* A folder below the fleet root that holds its own fleet definition is
  the root of a group. Discovery no longer lists that folder or anything in it. A
  roster row, an adoption plan entry, `manifest add fleet` or `manifest reconcile fleet`
  that points inside it is refused before any member changes, with
  `Fleet member '<path>' is inside group '<group root>'. Remove its row from this fleet's roster.`
  A row that names the group root itself gets
  `Fleet member '<path>' is itself a group root: it holds its own fleet definition.`
  followed by the same remedy. When that folder's file is empty or holds only
  comments, the message says so instead and gives its own remedy: delete the file if
  the folder is not a fleet of its own. Such a file is a leftover more often than a
  group. The roster is checked whenever it is loaded, so such a row stops the fleet
  commands that load it, previews included: `ship fleet`, `ship fleet manager`,
  `validate`, `update`, `discover`, `docs`, `cleanup` and `init fleet`.
  `status fleet` and `revert fleet` still run, and `plan fleet` leaves the row out
  without a message.
- *Who is affected.* A fleet that holds another fleet in one of its folders.
- *What to do.* Remove those rows from the outer fleet's `manifest.fleet.tsv`, and
  release the inner fleet from its own root. Groups that the outer fleet can release
  are planned: see the [fleet managers and groups design](FLEET_MANAGER_DESIGN.md).

**`manifest init fleet` refuses inside an existing fleet.**

- *What changed.* Run in a folder below a fleet root, it now stops with
  `'<folder>' is already inside fleet '<root>'. Run fleet init from that root.` and
  writes nothing.
- *Who is affected.* Anyone who ran `manifest init fleet` from a folder inside a fleet.
- *What to do.* Run it from the fleet root.

**A fleet ship locks every member before it changes any.**

- *What changed.* `manifest ship fleet` used to lock only the fleet, and each member's
  release skipped the member's own lock, so a direct `manifest ship repo` of a member
  could run at the same time. The fleet ship now takes every member's lock before its
  first change. If one is held, it stops with
  `Cannot lock fleet member <name>: another release of that repository is running.`
  and `No member release was started.`, and nothing changes. `manifest revert fleet`
  names the member's path the same way. The lock is now shared by every worktree of a
  repository, so two releases from two worktrees of one repository no longer run at
  the same time. Two roster rows that resolve to one folder, for example a row and a
  symlink to it, are refused with
  `Fleet members <a> and <b> share one Git repository. Select one release checkout.`
  A row naming a linked worktree is still skipped as not a Git repository, as before.
- *Who is affected.* Anyone who releases a member directly while a fleet ship runs,
  releases from two worktrees at once, or lists one member twice under two paths.
- *What to do.* Repeat the command once the other release finishes. Remove one of two
  rows that name the same checkout.

## Writes that reached further than you asked now stop short — its release is the first CHANGELOG entry that mentions `comments-only`

**What changed.** Eight places where Manifest removed, replaced or narrowed something
you had not asked it to touch. Two of them can make a command that used to succeed
exit non-zero: the first and the sixth below.

**`manifest uninstall` removes only a Manifest install.**

- *What changed.* `manifest uninstall` and `manifest reinstall` remove the directory
  named by `MANIFEST_CLI_INSTALL_DIR`. They used to remove it whatever it held. They
  now refuse a directory that is not a Manifest install: the preview prints
  `Would refuse installation directory: …` with the reason, and with `-y` the
  directory is left alone and the command exits `1`. A directory named by that
  variable with a `.git` in it is refused as a source checkout. The standalone
  `uninstall-cli.sh`, which also reads `MANIFEST_CLI_INSTALL_LOCATION`, has refused a
  directory with no Manifest files since v59.4.2 and now applies the same rule.
- *Who is affected.* Anyone with the variable pointing somewhere other than an
  install.
- *What to do.* Unset the variable, or remove the directory yourself if you meant to.

**A `.gitignore` that holds only comments is left alone.**

- *What changed.* A `.gitignore` with comments and no rule was treated as empty, and
  every `manifest ship` replaced it with the full default file. That also happened at
  a fleet root, which got the allowlist written over it. A file is now replaced only
  when it holds no text at all (zero bytes, or blank lines). With comments in it, a
  ship writes nothing and lists the advised rules it lacks; `manifest init repo -y`
  appends the rules beneath your comments. At a fleet root, a ship keeps the file,
  writes no allowlist, and warns that the member folders show as untracked in the
  coordination repository.
- *Who is affected.* A repository or a fleet root whose `.gitignore` is a comment, for
  example a note that the project uses `.git/info/exclude`.
- *What to do.* Nothing in a repository. If you relied on the replacement, run
  `manifest init repo -y`. At a fleet root, delete the file and run the command again
  to get the allowlist; `manifest init repo -y` there would add repository rules, not
  the allowlist.

**`manifest init repo` does not start ignoring a folder you track.**

- *What changed.* `manifest init repo -y` appends the advised rules your `.gitignore`
  lacks. A rule that matches files the repository already tracks is now skipped and
  named, with the count and one path. Before, the rule was appended: the tracked files
  stayed tracked and every new file beside them was ignored, with nothing said.
- *Who is affected.* A repository that tracks a folder the defaults ignore, such as
  `docs/zArchive/` or `archive/`.
- *What to do.* Nothing. Add the rule by hand if you do want it.

**The cleanup removes empty folders under the docs folder only.**

- *What changed.* Every `manifest ship` and `manifest docs cleanup -y` removed every
  empty folder in the working copy. They now remove empty folders under the docs
  folder only, and name each one. `manifest docs cleanup` lists them in its preview.
- *Who is affected.* Anyone who keeps an empty placeholder folder, such as `output/` or
  `logs/`. It is no longer removed.
- *What to do.* Nothing.

**An archived report is never overwritten.**

- *What changed.* The archive step moves old `SECURITY_ANALYSIS_REPORT_v*` files into
  `docs/zArchive/`. When a file of the same name was already there, the move replaced
  it. The move is now skipped, a warning names the file, and it stays in `docs/`.
- *Who is affected.* A repository with two reports that share a name.
- *What to do.* Compare the two files, then rename or remove one.

**`version.components` set as several lines is refused.**

- *What changed.* `MANIFEST_CLI_VERSION_COMPONENTS` is a comma-separated list. A value
  with a line break in it was cut at the first line and the remaining names were
  dropped without an error. Manifest now refuses the value, and the release stops
  before any version is written. A value that starts with `- ` or `[`, or ends with
  `]`, is refused too, and the message names which of those shapes it found. While the
  value is refused, every version change stops, a numeric one such as
  `manifest bump-version 2` included.
- *Who is affected.* Anyone who exports that variable as a multi-line value. A list
  written in a config file is not affected: Manifest joins it before use.
- *What to do.* Write it on one line: `major,minor,patch,revision`.

**`release.canonical_repo_slugs` set as several lines matches nothing.**

- *What changed.* `MANIFEST_CLI_CANONICAL_REPO_SLUGS` was cut at the first line in the
  same way. Manifest now prints why it cannot read the value and treats no slug in it
  as a match. Spaces around a comma are now ignored: `org/a, org/b` used to match
  `org/a` only. An empty entry no longer matches anything. Before, a list such as
  `x/y,,acme/widget`, `,x/y` or `,` counted a checkout as canonical when its origin
  could not be read as `owner/repo`: no remote, or a URL such as
  `ssh://git@host:22/org/repo`.
- *Who is affected.* Anyone who exports that variable as a multi-line value, and
  anyone whose list has an empty entry and who ships from such a checkout.
- *What to do.* Write the value on one line, and name the checkout's slug in it if it
  should count as canonical.

**`version.sync` keeps each file's permissions.**

- *What changed.* A release rewrote each `version.sync` file through a temporary file
  named `<file>.manifest-sync.tmp`. The rewritten file took the default permissions,
  and a file that already had that temporary name was replaced. The file now keeps its
  permissions, and the temporary name is no longer used.
- *Who is affected.* A repository whose synced file is not mode `644`.
- *What to do.* Nothing. Restore the mode once if an earlier release changed it.

## A fleet root can carry its documentation, and says what it is not carrying — its release is the first CHANGELOG entry that mentions `carry_docs`

**What changed.** Seven things at a fleet coordination root, and one in the key scan
that every repo ship runs. Two can stop a commit that used to go through: the second
and the last below. None of them makes an existing root commit anything it did not
commit before.

**A new key, `fleet.carry_docs`.**

- *What changed.* With `fleet.carry_docs: true` in `manifest.fleet.config.yaml`, the
  root commits the documents under its docs folder, staged by name. Documents only:
  Markdown, text, PDF and images. `manifest init fleet` writes the key into a new
  config.
- *Who is affected.* Nobody, until they add the key. An existing root's `.gitignore`
  and its next commit are the same as before the upgrade.
- *What to do.* Add the key if you want the root to carry `docs/`. The rules are in the
  [User Guide](USER_GUIDE.md#carrying-the-fleets-documentation).

**A fleet root refuses to commit a new private key.**

- *What changed.* The root's commit ran no check on file content. It now refuses when a
  file it is about to commit newly contains a PEM, OpenPGP or PuTTY private-key header.
  The preview says so, `-y` exits `1`, and nothing is committed. This is the same check a
  repo ship has made since v62.2.0, and it applies with or without `fleet.carry_docs`.
- *Who is affected.* A root that commits such a file through `fleet.coordination_files`.
  A key that an earlier commit of the root already holds does not block anything.
- *What to do.* Remove the key from the file, or stop declaring the file.

**`manifest ship fleet manager` names what the root is not carrying.**

- *What changed.* The preview and the apply end with a list of paths at the root that
  will not be committed, each with the step that would carry it. `manifest ship fleet`
  and `manifest validate fleet` print the same list. Before, the whole report could be
  "nothing to commit or push" while the root held documents that no commit contained.
- *What to do.* Read the list once. The exit status is unchanged.

**The manager's preview now matches its apply.**

- *What changed.* Two cases differed. A file declared under `fleet.coordination_files`
  for the first time was committed by `-y` but missing from the preview, from the
  commit subject and from the outcome line. And a root whose only pending change was a
  hand-staged file outside the allowlist previewed as "nothing to commit or push" and
  was then refused by `-y`. Both now agree.
- *What to do.* Nothing. If a script reads the manager's commit subject, note that a
  commit of more than four files now ends "and N more".

**A commit of documents alone does not stamp a fleet version.**

- *What changed.* This applies only with `fleet.carry_docs` on and a
  `fleet.versioning` scheme other than `none`. A change to a coordination file still
  stamps, as before.
- *What to do.* To stamp anyway, give the bump word: `manifest ship fleet manager patch -y`.

**At a fleet root, `manifest docs fleet` no longer writes the docs site by default.**

- *What changed.* With the fleet docs strategy `fleet-root` or `both`, the run used to
  write a `docs-site` folder and `.github/workflows/manifest-docs-pages.yml` at the
  root, where no commit of the root ever carried them. With an `origin` remote and a
  signed-in `gh`, it also asked GitHub to switch Pages on for that repository. It now
  writes neither at a root. Member repositories are unchanged.
- *Who is affected.* A fleet that uses the `fleet-root` or `both` strategy. The default
  strategy is `per-service`, which never wrote at the root.
- *What to do.* To keep the site at the root, set `docs.generate.site: true` in
  `manifest.fleet.config.yaml`. Add `fleet.carry_docs: true` to have the root commit it;
  Pages is switched on only then. Files an earlier run left at the root are not
  removed.

**A hand-written `docs/INDEX.md` at a fleet root is no longer replaced.**

- *What changed.* `manifest docs fleet -y` replaced that file whole. At a root, the
  `.gitignore` hides `docs/` from Git, so the old content was in no commit and could
  not be restored. Manifest now replaces only an index that it generated, and the
  preview says which it found.
- *What to do.* Nothing. To have Manifest generate the index, move yours aside.

The docs writer also no longer says that the docs site and Pages workflow "are
committed". It says they were written, which is all it knows.

**The key scan recognises an OpenPGP private key block.**

- *What changed.* The scan that `manifest ship repo` and `manifest security` run looked
  for PEM and PuTTY private-key headers. An exported GnuPG secret key begins
  a `BEGIN PGP PRIVATE KEY BLOCK` line, which it did not match. It does now.
- *Who is affected.* A repo whose next commit adds such a file: the ship refuses, as it
  already did for a PEM key. A key block that is already tracked is named, not refused.
- *What to do.* Take the key out of the repository.

## `manifest env` is removed: `init` sets up environment variables, and Manifest no longer edits your Dockerfile — its release is the first CHANGELOG entry that mentions `status repo --env`

**What changed.** The `manifest env` command group is gone. Its work now belongs to the
commands it was part of. This is a breaking change.

```text
manifest env generate -y        ->  manifest init repo --no-connect -y
manifest env generate           ->  manifest init repo --no-connect
manifest env validate           ->  manifest init repo --check
manifest env generate --check   ->  manifest init repo --check
manifest env export             ->  manifest status repo --env --json
```

Running `manifest env …` now prints that table on standard error and exits `1`.

The replacements are not exact equivalents:

- **`init repo -y` does more than `env generate -y` did.** It also creates every `init`
  file the repository is missing (README, VERSION, CHANGELOG, docs, `.gitignore` rules,
  `scripts/run-tests.sh` and the others) and then runs the readiness check. Without
  `--no-connect` it also connects `origin`, and with no `origin` it plans to create a
  GitHub repository. Keep `--no-connect` where you only want the env files.
- **`init repo --check` checks what `env validate` checked, which is more than
  `env generate --check` did.** Besides `.env.example` matching the spec, it fails on a
  variable that does not carry the repository's prefix (when the prefix policy is on)
  and on an env value file (such as `.env`) that is not git-ignored. A CI job that ran `env generate --check`
  can therefore fail where it passed. Fix the names it lists, or turn the prefix policy
  off with `env.prefix: off`. No option runs the `.env.example` comparison alone.
- **They read the folder you run them in.** `env validate` and `env generate` moved to
  the repository root first. `init repo` and `status repo --env` read the current
  folder, as `init repo -y` writes there. In a subfolder that has no spec of its own,
  run them from the root.

Four things behave differently as well:

- **`init repo` creates the spec when there is none.** It writes `service.spec.yaml`
  with two starter variables and generates `.env.example` from it. Before, `init` wrote
  a `.env.example` of comments only and no spec, and `env generate` then told you to run
  `init` to get one. If a spec has no `env:` key, `init` adds the starter variables,
  even when `.env.example` already exists. A spec with `env: []` is left alone.
- **`init repo -y` keeps `.env.example` up to date.** Before, `init` wrote it only when it
  was missing, and refreshing it was `env generate -y`. `init` now rewrites a
  `.env.example` that Manifest generated whenever the spec has moved on. It never touches
  one you wrote yourself: one whose first line is not Manifest's header, or the starter an
  earlier `init` wrote once you have added a line of your own below its comments.
  A comment or note you added counts as your own line too. `init` also never creates a
  spec through a dangling symlink (it stops), and never adds `env:` to a spec that is a
  symlink, a hard link or a file you cannot write (it warns, writes the comments-only
  starter `.env.example`, and goes on). It stops with a warning if `env:` is not a list.
- **`init repo --check` fails on a spec it cannot use.** That covers a spec that is not
  valid YAML, holds more than one document, or whose `env:` is not a list. Before, the
  first two passed as having no `env:` block. An `env:` that is not a list failed before
  too, but was reported as stale artifacts.
- **Manifest no longer writes the `ARG`→`ENV` block in your `Dockerfile`.** It added
  that block for variables marked `public: true`. How a variable reaches a build is your
  build's design. Also, the block was appended to the end of the file. In a multi-stage
  `Dockerfile` that is the last stage, after the build step has run, so the values never
  reached the build unless you had moved the block yourself.

**Who is affected.**

- Anyone whose CI or scripts run `manifest env generate --check`, `manifest env
  validate` or `manifest env export`. Those commands now exit `1`.
- Anyone whose spec marks a variable `public: true` and whose `Dockerfile` holds the
  block. Nothing updates the block any more.
- Every repository with a `.env.example` that Manifest generated. Its third line named
  `manifest env generate -y` and now names `manifest init repo -y`, so
  `init repo --check` reports the file as out of date until you run `init repo -y` once.
- A repository that has no application code yet, if its `scripts/run-tests.sh` was
  scaffolded by an earlier release. Its scaffold check does not know `service.spec.yaml`,
  so once `init` has created that file the release check reports that no build or test
  verification is declared.

**What to do.**

- **Replace the commands** in CI and scripts, using the table above.
- **Run `manifest init repo -y` once** in each repository. Add `--no-connect` if you only
  want the local files. This regenerates `.env.example`, and creates `service.spec.yaml`
  where there was no spec. Review and commit both.
- **Decide who maintains the `Dockerfile` block.** The block in your `Dockerfile` is
  yours now, and it keeps working as it is. Manifest will not update, compare or delete
  it. While it is there, `init repo` prints a note on standard error. To keep generating
  it from the spec, copy `examples/env-dockerfile-render.sh` from the Manifest CLI:

  ```bash
  manifest status repo --env --json | ./env-dockerfile-render.sh
  ```

  It rewrites the block where it stands, under its own marker lines, and then the note
  stops. It never adds a block: if your `Dockerfile` has none, it prints one for you to
  put in the stage that runs your build, before the build step. Run it with `--check` in
  CI to catch a block that is out of date.
- **If you use `examples/env-k8s-render.sh`**, pipe it `manifest status repo --env
  --json` instead of `manifest env export`. The document is the same. The script's new
  copy writes a header that names the new command, and it still recognises files that
  carry the old header.
- **For a repository with no code yet whose gate predates this release**, either add
  checks of its own to `scripts/run-tests.sh`, or delete that file and run
  `manifest init repo -y` to scaffold a gate that knows `service.spec.yaml`.

## Manifest no longer writes `k8s/env` files, and `env.secrets` is removed — its release is the first CHANGELOG entry that mentions `env export`

**What changed.** `manifest env generate` no longer writes anything under `k8s/env`.
It used to write a ConfigMap, an ExternalSecret, a kustomization and a kustomize
Component there, using the eight `env.secrets` settings. Those settings are no longer
read. How variables reach a cluster is your platform's design, and a release tool
should not own it. This is a breaking change.

What Manifest still does with the spec's `env:` block:

- `env generate` writes `.env.example` and the Dockerfile `ARG`→`ENV` block.
- `env validate` checks the prefix policy, those two outputs, and `.gitignore`.
- `env export` is new. It prints the variables as JSON, so a tool of your own can
  render deployment files from them.

| Removed | What happens now |
| --- | --- |
| `k8s/env/configmap.yaml`, `k8s/env/external-secret.yaml`, `k8s/env/kustomization.yaml`, `k8s/env/component/kustomization.yaml` | Never written, updated, compared or deleted. Files already in your repository stay exactly as they are |
| `env.secrets.provider`, `.store.kind`, `.store.name`, `.api_version`, `.path`, `.property`, `.refresh_interval`, `.env_label` | Not read. `manifest config doctor` reports `env.secrets` as obsolete |
| The refusal when secrets are declared and no store is configured | Gone. `env generate` runs without any store setting |
| Store and path details in the `.env.example` comment for a secret | Replaced by one fixed line that names no store |

**Who is affected.**

- Anyone whose repository has a `k8s/` folder and a spec with an `env:` block. Manifest
  wrote `k8s/env` files there whether or not you set `env.secrets`.
- Anyone who sets `env.secrets`, in a repository or at a fleet root.
- Anyone whose CI runs `manifest env generate --check` or `manifest env validate` and
  relies on it to catch an out-of-date `k8s/env` file.
- Anyone whose spec declares a secret. The `.env.example` comment for it changes.
- Anyone whose spec sets `default: false` on a variable. `.env.example` now carries that
  value.

**What to do.**

- **Decide who renders your `k8s/env` files now.** The files in your repository are
  yours. Manifest will not change them, so they keep working as they are. They will
  also not follow the spec any more: when you add a variable, nothing updates them.
- **To keep generating them, take the reference script.** Copy
  `examples/env-k8s-render.sh` from the Manifest CLI into your repository. It reads
  `manifest env export` and writes those four files. Pass it the values your
  `env.secrets` settings held:

  ```bash
  manifest env export | ./env-k8s-render.sh \
      --provider external-secrets --store-name <store-name> \
      --path 'secret/data/{env}/{identity}/{group}' --env-label env
  ```

  For the same spec and settings it writes what Manifest wrote, apart from the comment
  lines and two values that Manifest wrote wrongly:

  - A `default: false` is written as `"false"`. Manifest wrote an empty string. **This
    changes the value your workload receives.** Check any variable with that default
    before you apply the new file.
  - A default that contains a `"` or a `\` is escaped. Manifest wrote it unescaped, which
    made the file invalid YAML.

  The script replaces a file that Manifest generated, and it leaves a file you wrote by
  hand alone. It is an example for you to own. Manifest does not run it or check its
  output.
- **Check the names and the secret paths if your folder and repository names differ.**
  Manifest named the objects after the checkout's folder, such as `<folder>-env`, and
  put the same name wherever the secret path uses `{identity}`. The export's `identity`
  is the repository's name. If the two differ, the script renders new object names and
  new secret paths, so it would read your secrets from a different place in the store.
  Pass `--identity <folder name>` to keep the old ones.
- **Add your own drift check.** `env generate --check` and `env validate` no longer look
  at `k8s/env`. If you relied on that, run the script with `--check` in CI. It writes
  nothing and exits `1` when a file is out of date. Run the script once without
  `--check` first: until it has rewritten the files that Manifest generated, `--check`
  reports all of them, because their comment lines differ.
- **Remove `env.secrets` from your configs.** Run `manifest config doctor --file <path>`
  on each config that sets it. Add `--fix -y` to delete the setting. `--fix` also applies
  the doctor's other safe repairs to that file; add `--dry-run` to see them first. Do
  this for the fleet root's `manifest.config.yaml` as well as each repository's. Unset
  any `MANIFEST_CLI_ENV_SECRETS_*` environment variables in CI.
- **Run `manifest env generate -y` once, if your spec declares a secret or sets
  `default: false`.** The comment above each secret in `.env.example` is now
  `# secret — set from the platform's secret store; never a literal value in any .env`.
  A variable whose default is `false` is now written as `NAME=false`; it used to be
  written with no value. Until you regenerate the file, `env generate --check` and
  `env validate` both exit `1`, so a CI job that runs either one fails.
- **Expect a note until you have done the above.** While a repository holds a file that
  Manifest generated under `k8s/env`, or a config that sets `env.secrets`,
  `env generate` and `env validate` print a note on standard error. It lists the files
  and the settings it found. It does not change the exit code. It stops when the files
  carry another header (the script writes its own) and the settings are gone.
- **If a script parsed the old output, update it.** `env generate` no longer prints
  `store drift:` or `path drift:` lines, and `env validate` no longer prints
  *secret store not configured*.

## `ship repo resume` and `ship fleet resume` are removed — its release is the first CHANGELOG entry that mentions `unfinished release`

**What changed.** The two `resume` commands are gone. The ordinary ship command now
finishes an unfinished release. An *unfinished release* is one that Manifest tagged in
your local repository and then stopped before it finished. The usual cause is a failed
push, a release gate that failed after the push, or a failed Homebrew tap publish. This
is a breaking change.

| Removed | Use instead |
| --- | --- |
| `manifest ship repo resume` | `manifest ship repo <patch\|minor\|major\|revision>`. The plan shows the unfinished release. Add `-y` to finish it. |
| `manifest ship fleet resume` | `manifest ship fleet <patch\|minor\|major\|revision>`. The plan marks each affected member `would finish`. Add `-y` to finish them. |

**Who is affected.**

- Anyone who runs either `resume` command, by hand or from a script.
- Anyone with a release that an older Manifest left unfinished.
- Anything that reads the `Resume:` lines in a failure report.

**What to do.**

- **Replace the removed commands.** Manifest refuses the word `resume` by name. It
  exits `1`, prints the replacement, and runs nothing else.
- **Add `-y` where you want the finish to happen.** The old `ship repo resume` pushed
  the branch and tag as soon as you typed it. The replacement prints a plan and stops.
  It pushes only when you add `-y`.
- **Expect a finish to stop after finishing.** A finish does not apply the release
  type you typed. `manifest ship repo minor -y` on a repository with an unfinished
  `1.2.4` finishes `1.2.4` and stops. It does not also cut `1.3.0`. Run the command
  again for the next release. A finish and a release both exit `0`, so the exit code
  does not tell them apart. The output of a finish ends with
  `finished. Nothing was bumped.` If a script assumes that one command means one new
  version, have it check for that text.
- **Finish a stranded release before you upgrade.** Manifest now recognises an
  unfinished release by a record it writes itself. A publishing ship writes
  `.git/manifest-ship/in-flight` just before it creates the tag. It removes the file
  when the release is complete. A release that an older Manifest left stranded has no
  such record, so the new version does not offer to finish it. Either finish it with
  `manifest ship repo resume` before you upgrade, or push it by hand afterwards:

  ```bash
  git push origin <branch> <tag>
  ```

  A release you push by hand gets no GitHub Release from Manifest. The next release
  publishes its own.
- **Start from a clean tree on the release branch.** A finish pushes commits that
  already exist. If the working tree has other changes, or `HEAD` is detached, or the
  tag is not in the current branch's history, the plan says `BLOCKED` and gives the
  reason.
- **Do not use `--local` to finish.** Finishing is a push, so `--local` cannot do it.
  With `--local`, `ship repo` refuses when the repository has an unfinished release.
  `ship fleet --local` refuses before it touches any member.
- **Use `--force-bump` to skip the finish.** It leaves the unfinished release as it is
  and cuts the next release.
- **Finish from the checkout that started the release.** The record is inside that
  checkout's `.git` folder. A fresh clone, or a different CI runner, does not have it
  and will not offer to finish the release. Push it by hand from there, as above.
- **Expect the post-push check to run again.** If `release.gate` is `remote-ci` or
  `all`, a finish runs that check after the push, as a release does. If the check fails,
  nothing is published and the release stays unfinished. The check reads the CI result
  of the commit the tag points at. A fix you commit on top does not change that result:
  to release the fix, add `--force-bump` and cut the next version.
- **Commit only what you want pushed.** A finish pushes the branch. Commits you made
  after the tag are pushed with it, and the plan lists them first.
- **Update anything that parses failure reports.** The single-repository failure report
  now prints a line that starts `Finish:` and names `manifest ship repo patch`. It used
  to print `Resume:  manifest ship repo resume`. The fleet recovery report now prints
  `Finish:` and `Retry:`. It used to print `Resume:` and `Or retry:`. For a member that
  failed before its push, the fleet report prints only `Retry:`. For a member that
  failed while finishing, it prints the category `unfinished`. A release stopped by the
  post-push check now reports the step `release_gate_post_push`, in the report's
  `failed step:` line and the status file's `failure_step`. It used to report
  `release_gate`, the name of the check that runs before the version is raised. Its
  recovery advice no longer prints `git tag -d` or `git reset --hard`.

**One more change in the same release.** Each `ship repo` run writes a log under
`~/.manifest-cli/logs/`. That log now records every step and the result. From v52.0.0
until this release it held only its five header lines.

This has one visible effect. To record a step's error output, Manifest holds it until
the step ends, and then prints it. During a long step, such as the release gate, you
see that step's error output when the step finishes, not while it runs. Normal output
still appears as it happens.

## `env generate` refuses a flag that is not a boolean and leaves hand-authored files alone (v63.0.2)

> **Later change.** The parts of this section about `k8s/env` files and `env.secrets` no
> longer apply. A later release removed that rendering. See the section
> *Manifest no longer writes `k8s/env` files, and `env.secrets` is removed*, above.

This release changes two things that `manifest env generate` did without telling you.

### A `secret`, `required` or `public` flag must be a boolean

**What changed.** The flags `secret`, `required` and `public` in an environment spec
accept `true`, `True`, `TRUE`, `false`, `False`, `FALSE`, and the same words in quotes.
Manifest refuses any other value and names it. Earlier releases read every value except
lowercase `true` as false. That included `secret: yes`, `secret: on`, `secret: 1` and
`secret: True`. Such an entry was treated as not secret. Its `default` was written into
`k8s/env/configmap.yaml` and into `.env.example` as a live assignment, and the command
exited `0`.

**Who is affected.** Anyone whose spec has ever spelled one of these flags in any way
other than lowercase `true` or `false`.

**What to do.**

- **Check what an earlier release generated, and rotate any exposed secret.** If a spec
  ever carried a secret flag in one of those spellings together with a `default`, that
  value is in the generated ConfigMap and in `.env.example`. If you committed those
  files, it is in your git history too. Rotate it.
- **Write `true` or `false`.** A spec with any other value makes `env generate` exit
  `1` and write nothing. This holds for the preview, for `--check` and for `-y`.
  `env validate` fails, and `manifest init` does not write `.env.example`.
- **Expect `--check` to fail after the upgrade if a spec uses `True` or `TRUE`.** This
  happens before you run `-y`, because those entries are now read as true:
  - A `secret: True` entry is now a secret. With no `env.secrets` configured, `--check`
    exits `1` because no secret store is set. With `env.secrets` configured, `--check`
    reports the ConfigMap, `.env.example` and the secret bridge as out of date. Run
    `manifest env generate -y` to move the entry out of the ConfigMap.
  - `required: True` and `public: True` entries also show as out of date until you run
    `manifest env generate -y`.

### `env generate -y` replaces only the files Manifest wrote

**What changed.** `env generate -y` replaces `.env.example` or a file under `k8s/env`
only when the file's first line is the header Manifest writes. Earlier releases
replaced `.env.example` and every `k8s/env` file except `kustomization.yaml`, whatever
they contained.

**Who is affected.** Anyone who keeps a hand-written file at one of those paths, and
anyone who runs `env generate` on macOS.

**What to do.**

- **Know how a hand-written file is treated.** The plan names it as
  *hand-authored, left untouched*. `-y` does not write it, and `--check` does not count
  it as out of date. To hand a file back to Manifest, delete it and run
  `manifest env generate -y`.
- **Reference your own secret bridge from your own kustomization.** The generated
  `k8s/env/kustomization.yaml` lists only what Manifest renders. If you write
  `k8s/env/external-secret.yaml` yourself and Manifest renders no secret bridge
  (`provider: none`), add your file to a kustomization you own.
- **Nothing to do for generated files.** Files that any earlier release generated carry
  the header and are updated as before. An empty file at one of those paths is
  replaced.
- **Expect failures to be reported as failures.** A file that cannot be written makes
  `generate -y` exit `1`. It used to print *wrote*. A directory, an unreadable file or
  a symlink that points to nothing at one of those paths is named in the plan and makes
  `--check` exit `1` as well.
- **On macOS, run `manifest env generate -y` again if `--check` kept failing on the
  Dockerfile.** Earlier releases could not update an existing Dockerfile bridge block
  on macOS. The command warned, exited `0`, and `--check` kept failing. It now updates
  the block. The Dockerfile also keeps its file permissions. It used to come back
  readable by the owner only (`600`).

## The release commit stages only what the release wrote (v63.0.1)

**What changed.** `manifest ship` makes two commits. The first is the auto-commit of
whatever was pending when you asked to ship. The second is the release commit. The
release commit now stages, by name, only the places the release itself writes:

- `VERSION` and the `version.sync` targets
- `CHANGELOG.md`
- the README
- the docs folder and the docs archive folder
- the docs-site source folder and its Pages workflow
- `docs.review.report_dir`, when you have set it

Every other changed file is named in a line that reads
*"Left out N files this release did not write"* and stays in your working tree. The
ship still completes, and it lists those paths again at the end.

Earlier releases staged the whole tree for the release commit. A file written between
the two commits was committed and shipped without review. Such a file could come from
the merge that syncs with the remote, a release-notes provider command, a hook, an
editor or another session.

A second fix rides with this one. A pending file whose name git quotes (a name with a
space, a quote or a non-ASCII byte) is now included in the auto-commit like any other
file. Earlier releases wrongly reported it as *"changed after this ship was requested"*
and held it out of the auto-commit.

**Who is affected.** Anyone who relies on a tool that writes a file outside those
places during a ship and expects the release to commit it.

**What to do.** Choose one:

- Commit the file yourself.
- Make the tool write before the ship starts.
- Set `git.allow_gate_drift: true`. This restores whole-tree staging for both commits.

## The secret store is configuration (v63.0.0)

> **Later change.** Nothing in this section applies any more; do not follow its steps. A
> later release removed `env.secrets` and the files it configured. See the section
> *Manifest no longer writes `k8s/env` files, and `env.secrets` is removed*, above.

**What changed.** The secret store and secret path in `k8s/env/external-secret.yaml`
now come only from `env.secrets` in `manifest.config.yaml`. Set `env.secrets` at the
fleet root. A repository can override it, key by key, and the repository's value wins.
There is no built-in store.

Earlier releases wrote one vendor's store name (`openbao-customer`) and one fixed path
layout (`secret/data/{env}/<repo>/<group>`) into every generated file, and nothing
filled `{env}` for each environment. If you patched those files by hand, the next
`generate -y` overwrote your patches.

**Who is affected.** Anyone whose environment spec declares secret variables.

**What to do.**

- **Configure `env.secrets` before you generate.** A spec that declares secret
  variables with no `env.secrets` configured makes `env generate` exit `1` and write
  nothing. This holds for the preview, for `--check` and for `-y`. `env validate`
  reports it as *secret store not configured*, not as out-of-date output.
- **To keep the old layout**, set these keys at the fleet root, then run
  `manifest env generate -y`:

  ```yaml
  env:
    secrets:
      provider: external-secrets
      store:
        name: openbao-customer
      path: "secret/data/{env}/{identity}/{group}"
      env_label: <label>
  ```

- **If secrets reach the workload some other way**, set `env.secrets.provider: none`.
  Manifest then writes no secret bridge at all.
- **Expect the generated files to differ.**
  - `remoteRef.key` and `remoteRef.property` are double-quoted.
  - A new `k8s/env/kustomization.yaml` makes the bridge directory a base that
    kustomize can build.
  - A new `k8s/env/component/kustomization.yaml` fills `{env}` for each environment.
  - Each overlay must label the bridge one layer down and include the Component above
    it. A single-layer overlay fails under kustomize. The exact two files are in the
    [Command Reference](COMMAND_REFERENCE.md).
  - Secret comments in `.env.example` carry the configured store and path, not a vendor
    name.

## The scaffolded release gate does not write to your machine (v63.0.0)

**What changed.** `manifest init` scaffolds a release gate script,
`scripts/run-tests.sh`, that runs your checks in a container. A newly scaffolded gate
mounts your checkout read-only, copies it inside the container, and runs the checks in
the copy. Nothing the checks write reaches your machine.

A gate scaffolded by an earlier release mounted the checkout read-write. Every run left
empty `node_modules/` and `target/` directories in the checkout (owned by root on
Linux). Any check that writes into its tree, such as `pytest`, `tox`, `dotnet build` or
a `make test` that touches files, wrote onto your machine.

**Who is affected.** Any repository whose `scripts/run-tests.sh` was scaffolded before
v63.0.0. Manifest never overwrites an existing `scripts/run-tests.sh`, so such a
repository keeps the old script until you replace it.

**What to do.**

1. Check whether a repository has the old script. This command prints a line if it
   does:

   ```bash
   grep -F -- '-v /workspace/node_modules' scripts/run-tests.sh
   ```

2. Move your project checks out of the file and keep them somewhere safe.
3. Delete `scripts/run-tests.sh`.
4. Run `manifest init repo -y`.
5. Put your checks back under the `PROJECT CHECKS` heading in the new file.

**Do not copy only the new `docker run` lines into an old file.** The read-only mount
also needs the copy block at the top of the inner script. Without that block, every
check that writes a file fails on a read-only file system.

**The opt-out.** Set `release.gate_host_writes: true`, or
`MANIFEST_CLI_RELEASE_GATE_HOST_WRITES=true`, to mount the checkout read-write again.
Use it for a checkout whose `.git` directory is very large, because the default gate
copies the checkout on every run.

## Command cleanup: removed commands (v62.0.0) and single-letter switches (v62.1.0)

**What changed.** Every command has the form `manifest <verb> <scope> [action]`. Every
switch has exactly one spelling, the full word. The only short switch is `-y`.
The spellings in the table below are removed, and there are no compatibility aliases.
The command and scope changes shipped in v62.0.0. The single-letter switches were
removed in v62.1.0.

**Who is affected.** Any script or habit that uses a spelling in the left column.

**What to do.** Use the replacement in the right column before you upgrade past
v62.0.0.

| Removed spelling | Replacement |
| --- | --- |
| `manifest prep repo` | `manifest init repo --connect` |
| `manifest prep fleet` | `manifest init fleet --connect` |
| `manifest revert` | `manifest revert repo [<tag>]`. It previews by default; `-y` applies. |
| `manifest first` | `manifest init` for guided setup. `init repo` and `init fleet` remain. |
| `manifest refresh repo` | `manifest docs`, `manifest docs metadata`, and `manifest docs cleanup`, as needed |
| `manifest sync` | `manifest init repo --connect` |
| `manifest time` | `manifest config time` |
| `manifest fleet help` | `manifest help` and the fleet commands, which put the action first |
| `manifest ship <bump>` | `manifest ship repo <bump>` |
| `manifest recipe run <id>` | The recipe's named command. `recipe list`, `recipe show` and `recipe explain` remain. |
| `manifest refresh fleet` | `manifest update fleet`, then `manifest docs fleet` as needed |
| `plan fleet --apply` / `--do` | `plan fleet -y` / `--yes` |
| `reconcile fleet --apply` / `--do` | `reconcile fleet -y` / `--yes` |
| `ship fleet --noprep` | `ship fleet --require-clean` |
| `ship repo -p` / `-m` / `-M` / `-r` | `ship repo patch` / `minor` / `major` / `revision` |
| `ship repo -i` | `ship repo --interactive` |
| `-h` / `-help` / `-version` / `-v` / `-V` | `--help` / `--version`. The bare words `help` and `version` remain. |
| `init -f`, `init fleet -n` / `-p` | `--force`, `--name` / `--parallel` |
| `discover fleet -q`, `update fleet -q` | `--quiet` |
| `status fleet -v` | `--verbose` |
| `init fleet -t` | No replacement. `manifest init fleet` does not accept `-t` or `--template`. |

Details you need to act on:

- **A removed spelling is refused, never mapped.** Manifest reports it as an unknown
  command or option, for example `Unknown option: -q`, and exits `1`.
- **One command family forwards flags it does not know.**
  `manifest pr create|status|checks|ready|merge|update` passes any flag it does not
  recognise to `gh pr …`. So `-h` there shows the help text of `gh`, not of Manifest.
- **Preview and apply flags cannot be combined.** Commands that change something
  preview by default. `-y` or `--yes` applies, and `--dry-run` asks for the preview by
  name. Passing both is an error, in either order.
- **`revert` needs a scope, and it previews.** `revert repo` shows what it would check
  out. A script that applies must name the tag.
- **`revert fleet <manager-commit>` restores a whole fleet.** It restores each member
  from the `manifest.fleet.snapshot.json` file in that manager commit, then restores
  the manager itself. A fleet ship records that file after the members finish and
  includes it in the manager's coordination commit. An older manager commit that lacks
  the file cannot rebuild fleet versions. Fleet revert needs clean working trees. If
  some checkouts fail, it exits `2` and reports them.
- **The guided setup is plain `manifest init`.** It keeps the same preview, target
  checks, audit record and fleet membership review.
- **Two recipes changed.** The connect recipe is named
  `manifest.builtin.init.repo.connect`. Its old name was `manifest.builtin.prep.repo`.
  The recipe `manifest.builtin.refresh.repo` is deleted. You can still list, show and
  explain recipes. You cannot run one by id.

**Fleet ships include the manager repository (v62.0.0).**
`manifest ship fleet <type> -y` ships the manager coordination repository after the
members. It does so even when every member is skipped or `fleet.versioning` is `none`.

- Only the declared coordination files are staged.
- `manifest ship fleet manager` commits and pushes the fleet root only. Use it to
  recover when the root step failed.
- If the manager commit or push fails, the exit code is `1` when no member released and
  `2` when at least one member released.
- `--local` commits the root without pushing.
- Root commit subjects have the form `chore(fleet): ...`. Sign-off follows the
  repository's `format.signOff` setting.

## `prep` is part of `init` (v62.0.0)

**What changed.** `manifest prep` is removed. Its work is the **connect phase** of
`manifest init`. Setup has two phases: the scaffold phase writes local files, and the
connect phase talks to the remote.

```bash
manifest prep repo             ->  manifest init repo --connect
manifest prep fleet            ->  manifest init fleet --connect
manifest prep fleet --parallel ->  manifest init fleet --connect --parallel
```

**Who is affected.** Any script that calls `manifest prep`, and any script that calls
`manifest init repo -y` and expects it to stay offline.

**What to do.**

- **Replace `manifest prep <scope>`** with `manifest init <scope> --connect` before you
  upgrade past v62.0.0.
- **Add `--no-connect` where you want a local scaffold only.** `manifest init repo -y`
  now connects `origin` and runs readiness checks by default. If the repository has no
  `origin`, it creates a **private** GitHub repository. Pass `--remote URL` to connect
  an existing repository. A pipeline that only wants the scaffold must run
  `manifest init repo --no-connect -y`.
- **Fleet connection stays opt-in.** `manifest init fleet -y` makes no network call
  unless you pass `--connect` or `--create-repo-private` / `--create-repo-public`.
- **Know the one exception.** `manifest init fleet --create-repo-private` and
  `--create-repo-public` create each member's GitHub repository during the scaffold
  phase (Phase 2), not during the connect phase.
- **Connecting also scaffolds.** `init repo --connect` and `init fleet --connect` run
  the local scaffold phase too. It keeps existing files unless you pass an explicit
  overwrite option.
- **Expect these behaviours from the connect phase.**
  - A new, empty remote is not pulled.
  - An existing remote is connected by fast-forward only. A remote failure or a history
    conflict returns a non-zero exit code.
  - Repository init checks the Git identity, the branch, the version and the real
    release check. It makes no release commit, tag, version bump or push.
  - If the project has no verification to run, init reports the setup as incomplete,
    not as a success.
- **Remove `deprecations.quiet`.** This setting and its environment variable silenced
  warnings for the old aliases. They are removed together with the aliases.

## An environment override that contains a space now takes effect (v62.0.0)

**What changed.** Manifest reads every `MANIFEST_CLI_*` environment variable as its
highest-priority configuration layer. From v47.11.0 through v61.2.1, a value that
contained a space was read wrongly on any host with GNU coreutils. The value was
captured with literal quote marks around it, it outranked the correct value from your
config files, and it then failed validation. From v62.0.0 the value is read exactly,
including spaces, newlines and quotes.

**Who is affected.** Every Linux install and every Homebrew install on macOS. The
Homebrew formula depends on `coreutils` and puts the GNU tools first on `PATH`. Stock
macOS without Homebrew coreutils read a value with a space correctly. A value that
contained a newline was corrupted on every platform.

A concrete case: an exported `MANIFEST_CLI_DOCS_RETAIN="10 versions"` was ignored.
CHANGELOG pruning was skipped, with a warning that named a value you never typed.

**What to do.**

- **Review the `MANIFEST_CLI_*` variables you export.** After the upgrade, an override
  that was being ignored takes effect. If you had stopped expecting one to work, expect
  it to work now.
- **Upgrade every machine.** Every release from v47.11.0 through v61.2.1 has the
  defect. Upgrading is the only fix.

`manifest uninstall` had a related defect, fixed in the same release. Its sweep of
exported variables skipped any `MANIFEST_*` name that contained a digit, and it could
misread a value that contained a newline as more names to unset. It now reads exported
names exactly and skips read-only module constants, so the sweep cannot stop an
uninstall partway.

## v61: plainer changelog entries, fleet exit code `2`, and the pause code `4`

v61 made seven changes. The first four are visible without any configuration. The
fifth applies only to a fleet root with a pre-commit hook. The last two apply only if
you turn them on.

**A release cut with no commits since the last one no longer repeats that release's
changelog.**

- *What changed.* If you cut a release straight after another one, for example with
  `--force-bump` on a clean tree, the new CHANGELOG entry reads
  `**Release Type:** <type> — no user-facing changes.` Before v61 the new entry claimed
  every bullet of the previous release as its own. It exited `0` with no warning.
- *What to do.* **If you published a release this way before v61, its CHANGELOG entry
  is wrong.** Manifest cannot correct it, because the text is already in your published
  changelog and release body. Correct it by hand if it matters to your readers. Nothing
  changes for an ordinary release.

**Changelog bullets no longer claim product features.**

- *What changed.* Before v61, Manifest guessed a product claim from the paths a release
  touched. For example, three changed module files produced the bullet
  *"Add GitHub Release publishing support"*, whether or not that had happened. Those
  rules are deleted. An entry now describes only what was touched (documentation and
  examples, shell completions, tests, the changelog), gives a count when nothing else
  fits, and lists the real commit subjects.
- *What to do.* Expect CHANGELOG entries and ship previews to read differently from
  v60 and earlier. If a tool of yours parses the old bullets, stop: they were guesses.

**`ship fleet` exits `2` when it completed only in part.**

- *What changed.* Exit `2` means one or more members released and then a later member
  or the fleet root failed. Before v61 the command exited `0` in that case.
- *What to do.* Check any pipeline that reads the exit code. A pipeline that treats
  every non-zero code as total failure now sees a partial fleet release as a failure.
  A pipeline that treated `0` as "everything published" is now correct.

**The closing output of a fleet ship changed.**

- *What changed.* The line `✅ Fleet ship workflow complete.` prints only when the run
  completed. A partial run, or a run that did nothing, ends with a block that names the
  members released, skipped and failed, and the outcome for the root. Before v61 the
  line printed every time.
- *What to do.* If a tool searches the output for that line to confirm success, check
  it before you upgrade. It will now fail on a run that did not succeed.

**A hook failure at the fleet root is reported as a hook failure.**

- *What changed.* This applies when the fleet root has a pre-commit hook that enforces
  conventional commit subjects and the hook rejects the coordination commit. Manifest
  shows the hook's own output and names the hook as the cause. It unstages exactly what
  it staged and exits `2`. Before v61 it guessed at `user.name` and exited `0`.
- *What to do.* Nothing on v61 makes that commit pass: the fleet root still stops at
  the coordination commit. From v62.0.0 the root commit subject has the conventional
  form `chore(fleet): ...`, and the exit code is `1` when no member released.

**`fleet.coordination_files` is a new key.**

- *What changed.* This key in a committed config adds files to what the coordination
  root commits and pushes. The default is the same five files as before, so nothing
  changes for an existing fleet.
- *What to do.* If you adopt it, know its rules. It is an allowlist of plain file
  names. Directories and names shaped like secrets are refused. The manager's preview
  shows the resolved list before any apply. The full rules are in the
  [User Guide](USER_GUIDE.md).

**Exit code `4` is a pause, not a failure.**

- *What changed.* `docs.handoff` is a new setting. Its default is `off`, so an upgrade
  changes nothing. Set it to `always`, or to `auto`, and a ship stops before the
  release commit. `auto` pauses only when an AI agent is driving, and never in CI. The
  paused ship writes a brief under `.git/` that names what the documentation still
  needs, and exits `4`. It makes no commit, no tag and no push. You edit the
  documentation and run the same command again. Manifest checks the result and then
  releases.
- *What to do.* **Before you turn this on, teach anything that reads a non-zero exit
  code as a broken release about `4`.**

The full exit-code table is in the
[Command Reference](COMMAND_REFERENCE.md#exit-codes).

## A committed config can no longer name a program to run

**What changed.** Five config keys name something Manifest runs during a ship:

| Key | What it names |
| --- | --- |
| `release.gate_command` | the test command the release gate runs |
| `docs.review.command` | the documentation-review program |
| `docs.release_notes.command` | the release-notes program |
| `docs.review.provider` | the selector that makes the review command reachable |
| `docs.release_notes.provider` | the selector that makes the notes command reachable |

Manifest honours these five keys **only from a layer you own**:

- your global config under `~/.manifest-cli/`
- any `*.local.yaml` file, which the scaffold adds to `.gitignore`
- the process environment

If one of them is set in a **committed `manifest.config.yaml`**, in a project or at a
fleet root, Manifest ignores it. It prints the refusal with the key and the layer the
key came from. The refusal is never silent.

The reason is safety. A committed config travels with a clone, and the project layer
overrides your global one. Without this rule, a repository you cloned could choose what
runs on your machine during a ship. [SECURITY.md](../SECURITY.md) states the full
boundary. This has been the rule since v59.10.1. A release older than that still runs
the programs a committed config names.

**Who is affected.** Any repository that sets one of the five keys in a committed
`manifest.config.yaml`. Fleets are the most likely case. Fleet members are cloned from
URLs that the fleet config supplies, so a member's committed config is exactly a config
that arrived with a clone.

**What to do.** Choose one of three options.

1. **Move the key to a file you own.** This is the lasting fix. Leave the policy key
   `release.gate` where it is. Only the five keys above are affected.

   ```yaml
   # manifest.config.local.yaml — gitignored, yours, honoured
   release:
     gate_command: "pytest -q"
   ```

   In a fleet, move each member's gate command to that member's
   `manifest.config.local.yaml`.

2. **Trust one repository for a single run**, without editing anything:

   ```bash
   MANIFEST_CLI_TRUST_REPO_COMMANDS=1 manifest ship repo patch -y
   ```

3. **Trust it once and have Manifest remember:**

   ```bash
   MANIFEST_CLI_TRUST_REPO_COMMANDS=remember manifest ship repo patch -y
   ```

How `remember` works:

- It honours the committed keys for this run. It also records them in
  `~/.manifest-cli/trusted-repo-commands.tsv`. Later runs honour them with no variable
  set.
- The record is keyed on the repository's remote and on a digest of the exact values
  you accepted. It stays on your machine. It follows the repository, not the clone, so
  a fresh clone of the same remote is still trusted.
- If any of the five values changes in the committed file, the record stops matching.
  Manifest refuses the keys again and says they changed since you trusted them. Review
  the new values and run with `remember` again to record them.
- `MANIFEST_CLI_TRUST_REPO_COMMANDS=forget` deletes the repository's row.
- Both the preview and the applied run say, beside each committed program, whether it
  is trusted for this run or by your record.
- **The record is written when the configuration loads, so `remember` on a preview
  records too.** Read the preview's program list first. Run with `remember` only when
  you agree with what it names.

Trust is an environment variable on purpose. A committed file must not be able to
grant itself trust. For that reason there is no config key for trust, and none for the
location of the record.

## The preview / apply model

Every command that could change something, such as `init` or `ship`, prints what it
*would* do and then stops. Nothing is written until you ask:

```bash
manifest ship repo patch        # plan only: no writes, no commit, no tag, no push
manifest ship repo patch -y     # do it: performs the release
```

| What you type | What it means |
| -------- | ------- |
| nothing extra | Plan only. Prints what would happen and changes nothing. |
| `--dry-run` | The same thing, written out. Use it in scripts so a reader can see the intent. |
| `-y` / `--yes` | Do it. Performs the planned work. |
| `--local -y` | Do only the local part. No tag, no push, no GitHub Release, no Homebrew publish. |

You cannot pass `--dry-run` and `-y` together. Plan-only is already the default.
Manifest refuses the combination instead of guessing which one you meant.

### `-y` does not then ask "are you sure?"

`-y` is the confirmation. Manifest applies at once, whether or not you are sitting at a
terminal. This is deliberate: a command that waits for input in CI (an automated build
pipeline) hangs the pipeline.

For an ordinary repository, one on a named branch with an `origin` remote, `-y` alone
is all you need.

There is one exception. If Manifest cannot tell what it would act on, it **refuses**.
It does not prompt. Two cases cause that:

- **Detached HEAD.** Your checkout sits on a specific commit, not on a branch, so there
  is no branch to push.
- **No `origin` remote** on a command that needs to push somewhere.

Fix the repository, or authorise the run with the variable below.

### `MANIFEST_CLI_AUTO_CONFIRM` is not a way to apply

`MANIFEST_CLI_AUTO_CONFIRM=1` does exactly one job. It authorises an *ambiguous* target
like the two above, and only **after** you have already asked for apply with `-y`.

It cannot start an apply. A command without `-y` still only prints a plan, even with
the variable set. You do not need the variable for a normal apply.

```bash
manifest ship repo patch -y                              # ordinary repo: applies, no prompt
MANIFEST_CLI_AUTO_CONFIRM=1 manifest ship repo patch -y  # also allows an ambiguous target
```

Because of this separation, a variable that sits in a CI environment can never publish
a release by itself.

For a fleet, `manifest ship fleet <type> -y` treats that single `-y` as consent for
every selected member. It does not ask again for each one.

## The release gate

Before it publishes, Manifest can require that something has passed. One setting
controls this: `release.gate`, or the variable `MANIFEST_CLI_RELEASE_GATE`.

| Value | What must pass |
| ----- | -------- |
| `local-tests` (default) | Your project's tests. They run **first**: before the automatic commit, before syncing with the remote, and before any version change. If they fail, the run stops and your repository is untouched. |
| `remote-ci` | GitHub's checks on the pushed commit must pass before the GitHub Release and the Homebrew publish. Note that the tag has already been pushed by this point. |
| `all` | Both of the above. |
| `none` | Nothing. Manifest prints a loud warning and records the bypass in the audit log. |

For `local-tests`, Manifest looks for `./scripts/run-tests.sh`. If your project keeps
its tests elsewhere, set `release.gate_command`. Set it in a layer you own, because
`gate_command` names a program to run and a committed config may not do that. See
[A committed config can no longer name a program to run](#a-committed-config-can-no-longer-name-a-program-to-run).
The policy is shared. The command is yours:

```yaml
# manifest.config.yaml — committed and shared: the policy
release:
  gate: "local-tests"
```

```yaml
# manifest.config.local.yaml — gitignored and yours: the command
release:
  gate_command: "pytest -q"     # or "go test ./...", "npm test", "make test"
```

**If Manifest finds no test command.** With `local-tests` and no test command, Manifest
refuses to release. It prints:
*"Release gate (local-tests): no test command found — refusing to release unverified."*
You have three ways forward:

- Set `release.gate_command` in a layer you own.
- Add `./scripts/run-tests.sh`.
- Choose `release.gate: none` on purpose. Manifest records that choice in the audit log
  and states it on every ship.

**If your pipeline released without tests before the gate existed.** Set
`release.gate: none` explicitly until you are ready to change that. The choice is
logged and recorded in the ship status file, so it is visible. When you are ready,
point `release.gate_command` at your tests.

## Versions are independent across a fleet

Each repository counts up from its own `VERSION` file. Manifest never aligns versions
across a fleet and never moves them together. A fleet release runs each member's own
release: its own version number, its own `version.sync` targets if it has any, and its
own release gate.

Manifest does not give every member the same version number. The fleet root's own
version is a separate thing, covered in
[FLEET_DESIGN_SPEC.md](FLEET_DESIGN_SPEC.md).

## See also

- [User Guide](USER_GUIDE.md) — day-to-day workflows.
- [Command Reference](COMMAND_REFERENCE.md) — every command, flag, and exit code.
- [Configuration example](../examples/manifest.config.yaml.example) — every setting, with comments.
