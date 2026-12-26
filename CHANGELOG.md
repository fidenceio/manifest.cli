# Changelog

## [70.2.0] - 2026-12-26

**Release Type:** Minor

### Changes

- feat(ship): the re-run of a paused release tests only what changed since the pause (§144(c))
- feat(gate): this repository's release gate runs the Linux suite beside the macOS one (§91)
- fix(install): a hook that cannot be backed up no longer fails a finished install
- fix(changelog): a conventional commit subject keeps its lowercase type (§82(b1))
- fix(ship): work that lands while a paused release's tests run is tested by the re-run (§144(c))


## [70.1.4] - 2026-12-26

**Release Type:** Patch

### Changes

- Fix(ship): the pre-flight says CI green only for the commit at the branch head. It said so for the latest passing run, however old the commit that run had tested. A passing run on any other commit is now reported as unverified, with how far behind it is when that is known, and the release goes on. A failed run still stops the release, whichever commit it tested (§111(b))
- Fix(ship): the CI pre-flight ignores CI runs for pull requests. GitHub finds runs by branch name, so on a public repository a failed run from a stranger's fork could stop your release, and a passing one could hide a failure on your own branch. Runs started by a push, a schedule or by hand still count, however many pull-request runs are newer (§111(d))
- Docs: the migration guide and the transaction map describe both changes
- Docs(tracker): §111(c), the same mistake on the Homebrew bottle path, is reproduced and still open


## [70.1.3] - 2026-12-24

**Release Type:** Patch

### Changes

- Fix(uninstall): the cleanup clears MANIFEST_CLI_ variables only, in the shell profile and in the running process. Install, reinstall and uninstall also removed exports of your own that only shared the first word of the prefix, and left behind Manifest names containing a digit (§3(g))
- Fix(uninstall): the profile cleanup keeps the user's own source lines. A line is removed only when the path it sources starts with a Manifest install folder; before, any path containing "manifest" was enough (§3(g))
- Fix(fleet): a fleet file Manifest rewrites keeps its permissions. The fleet root's .gitignore, version file and manifest.fleet.tsv went back to the default permissions on every rewrite (§3)
- Fix(fleet): `manifest update fleet -y` and `manifest init fleet -y` exit 1 and leave manifest.fleet.tsv as it was when the new list cannot be built or the disk is full. They replaced it with a cut-short copy and reported success (§3)
- Fix(docs): a docs/INDEX.md that is a link with no target, or a folder, is left alone with a warning. `manifest docs` and a ship created the file the link named, even outside the project, and reported a failed write as generated (§3)
- Fix(security): the security report says file operations are not checked. It rated them secure because of path validation that nothing ran; that helper and five others nothing called are deleted (§3)
- Docs: the command reference and transaction map say the cleanup sweep never removes anything inside the archive, and the migration guide covers each behavior change above (§3(f))
- Docs(tracker): retire §3, re-file its two open sweeps as §21e and §66(c), and take §111(b) first


## [70.1.2] - 2026-12-21

**Release Type:** Patch

### Changes

- Fix(docs): a ship no longer discards a root CHANGELOG.md that carries the old generator marker (§3(c))
- Fix(uninstall): the shell-profile cleanup keeps the profile's mode, its user's own PATH line, and refuses a failed rewrite (§3(g))
- Fix(config): an unreadable version.sync or env.naming_allow is refused by name, before anything is written (§2(c))
- Fix(security): a private-file list separated by spaces, semicolons or quotes is scanned, not passed over (§2)
- Fix(security): the ship banner and doctor no longer print an origin URL's password (§2)
- Chore(self-apply): this repo has the .env.example its own init check requires; LF pinning stays per-repo (§1(d), §1(f))
- Docs(tracker): record §3(c), §3(g), §2 and §1 as fixed, and widen §18 to every read of the version file
- Test: the redaction guard and the CRLF ship test run on BusyBox and under the suite's pipe rule
- Fix(security): fleet plan and reconcile no longer write a member origin's password into committed fleet files (§2)
- Fix(uninstall): a profile with nothing of Manifest's, or one that is a link, is left unchanged (§3(g))
- Fix(ship): a VERSION saved with CRLF no longer carries a carriage return into the README, CHANGELOG or ship output (§1(f))
- Docs: migration notes for the 2026-12-18 security fixes; retire §1 and move §2 to T2
- Fix(cleanup): the temporary-file sweep leaves the archive alone (§3(f))


## [70.1.1] - 2026-12-18

**Release Type:** Patch

### Changes

- Docs(tracker): file §70(e), a run that finds robots.txt and ai.txt present reports that it created them
- Fix(init): a ship or init no longer reports existing robots.txt and ai.txt as created (§70(e))
- Docs(tracker): record §70(e) as fixed, with the versions that still carry it


## [70.1.0] - 2026-12-18

**Release Type:** Minor

### Changes

- Feat(release): the gate runs one test job per CPU, set by release.gate_jobs (auto by default)
- Docs(tracker): record the gate job count as decided, with both timings, and leave §12a its tier and skip budget
- Fix(install): install only Manifest's own pre-commit hook, and never through a link that leads out of the repository (§3)
- Docs: the installer installs only Manifest's own pre-commit hook, and never through a link
- Docs(tracker): record §3's install_git_hooks source and real-path checks as fixed, and file §146
- Docs(tracker): record a verdict for each of §3's 34 scratch-path call sites, and size the search by shape
- Fix(fleet): adding a service no longer leaves manifest.fleet.config.yaml readable only by its owner (§3)
- Fix(fleet): a fleet ship no longer leaves manifest.fleet.snapshot.json readable only by its owner (§3)
- Docs: the fleet config and snapshot keep their permissions, and how to repair one already at 600
- Docs(tracker): record §3's search by shape, its two fleet fixes and three leads, and close the verdict pass


## [70.0.1] - 2026-12-15

**Release Type:** Patch

### Changes

- Fix(install): leave a pre-commit hook that is not Manifest's as it was found (§3)
- Fix(init): a sh child on macOS no longer prints a function-import error (§124)
- Docs: the installer leaves a pre-commit hook that is not Manifest's in place
- Docs(tracker): record §3's install_git_hooks target check and §124(c) as fixed, and file what the review found open


## [70.0.0] - 2026-12-14

**Release Type:** Major

### Changes

- Fix(uninstall)!: keep plugin data unless --purge, remove only the installer's entries from a named install directory, and refuse a working copy or a custom install location (§3)
- Docs: what uninstall keeps and refuses, and the installer no longer accepting a custom location
- Docs(tracker): record §3's uninstall remainders (i) to (vi) as fixed, with the shared-folder shape found beside them
- Fix(uninstall): close what the release review found on the uninstall path, and refuse a custom install location before the Docker step (§3)
- Docs: uninstall-cli.sh run on its own, the three settings that carry the install location, and a directory with a space in its name
- Docs(tracker): record the review round's five fixes under §3, repair the anchors it found stale, and file §145 for what the uninstall fix left open
- Docs(tracker): add the formula's post-install note to §145


## [69.0.1] - 2026-12-13

**Release Type:** Patch

### Changes

- Fix(ship): the markdown check reports only, and a release no longer rewrites README.md or docs/*.md (§3)
- Docs(tracker): record §3's markdown step as fixed, and the decision that settled it
- Test(ship): the markdown guard's header names the release by date, not by version


## [69.0.0] - 2026-12-12

**Release Type:** Major

### Changes

- Feat(release-gate): a grace period after a full-pass ship, and a cache key that names the system (§136)
- Feat!: one archive root in zArchive/docs, and release notes drafted from the diff that pause a sweep for confirmation (§142, §143)
- Docs(tracker): retire §136, §142 and §143 into the release that follows, and file §144 for what that release left open
- Fix(archive): nothing moves out of the project through a symlinked or climbing archive root (§3)
