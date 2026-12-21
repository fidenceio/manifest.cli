# Changelog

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


## [68.0.1] - 2026-12-11

**Release Type:** Patch

### Changes

- Fix(tests): give every test a home of its own, so the suite never writes to the home folder of whoever runs it
- Docs(tracker): record the test suite's writes to the runner's home as fixed, and file §142, one archive root with a built-in move from docs/zArchive


## [68.0.0] - 2026-12-11

**Release Type:** Major

### Changes

- Fix(uninstall)!: remove only the runtime from ~/.manifest-cli and keep user state unless uninstall --purge; refuse paths git tracks
- Docs: say uninstall keeps your configuration and state, and what uninstall --purge removes
- Docs(tracker): record §3 (vii) and part of (v) fixed, and the uninstall leads found in review


## [67.0.0] - 2026-12-07

**Release Type:** Major

### Changes

- Docs(tracker): file §136 (the green-run cache key names no operating system) and say what of §134's mutation harness survives
- Fix(fleet): the not-carried report counts paths, and stops naming a file the root already tracks (§137)
- Docs: say what the fleet root's not-carried count covers, and when a tracked file is listed again (§137)
- Docs(tracker): retire §137 and file §138 (the root's own config layer, a fixed type list, two copies of the secret shapes, and a case-only rename)
- Fix(uninstall)!: remove only a Manifest install, and refuse any other directory an install variable names (§3)
- Fix(init): leave a comments-only .gitignore alone, in a repository and at a fleet root (§3(b))
- Fix(init): never append a .gitignore rule that would ignore files the repository tracks (§1(b))
- Fix(cleanup): sweep empty folders under the docs folder only, and never overwrite an archived report (§3(e), §3(f))
- Fix(config)!: refuse a list setting that is not a comma string instead of narrowing it to its first line (§2(c))
- Fix(version): version.sync keeps each file's permissions and no longer writes through a fixed temporary name (§3)
- Fix(time): the cache cleanup removes only its own stale file (§3)
- Fix(fleet)!: stop at a group root — one fleet-root walk, no roster row inside a group, and no fleet init inside a fleet (§93a, §93d)
- Fix(fleet)!: lock every member before a fleet ship changes any, and share one repo lock across worktrees (§93e)
- Docs: migration notes for the batch and for the group-root safeguards, the fleet managers and groups design, and commit sign-off
- Docs(tracker): mark §93a, §93e, §3(b), (e), (f), §1(b) and the version.sync and time-cache asymmetries fixed, narrow §2(c) and §93d, file §139 and §141, rebuild §140 on the manager design, and file §3(vii)
- Fix(fleet): a refused roster or unreadable fleet definition says the command stopped instead of advising to find a fleet, and the empty-member refusal names the commands it stops (§93d)
- Docs: name the group-root release by its CHANGELOG entry instead of a version number, and say which fleet definition shapes are roots (§93d)
- Docs(tracker): record the §93d message fixes and the plan fleet decision, container legs r5 and r6, the env.prefix org-slug conflict under §106, and three round-3D leads under §11
- Fix(fleet)!: add fleet records a path typed through a symlink relative to the physical fleet root, and refuses a path outside it
- Docs: name fleet managers <fleet>._fleet and groups <fleet>.<group>._fleet, add the <fleet>._assets repository to the design, and record the second ship attempt and round 3F leads in the tracker
