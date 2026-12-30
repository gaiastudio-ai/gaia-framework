# Changelog

All notable changes to the `gaia-framework` marketplace (renamed from `gaia-public` on 2026-06-02) and the `gaia` plugin are recorded here. Historical entries below preserve the pre-rename `gaia-public` paths exactly as they were when shipped; the GitHub redirect from `gaiastudio-ai/gaia-public` → `gaiastudio-ai/gaia-framework` keeps clones and web traffic working.
This file tracks sprint-level resolutions and decisions — for commit-level history, see `git log`.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) loosely, and the
project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html) for the `gaia` plugin
(tracked in `plugins/gaia/.claude-plugin/plugin.json`).

## [Unreleased]

### The local QA test run runs Go, vitest, jest and pytest tests

#### Added
- The local test run of `/gaia-review-qa` runs the story's Go, vitest, jest and
  pytest tests by themselves, beside `.bats` files, with the runner that the
  owning stack or a test tier names. A tier with a whole-project command such as
  `pnpm test` no longer stops the review: the story's tests run in its place,
  and the evidence says so.
- pytest is a known runner, also for `/gaia-test-automate --check-merged`. Simple
  forms of the command are followed (`pytest`, `python3 -m pytest`,
  `.venv/bin/pytest`, with folders and `-c`); every other form is refused with a
  way out. pytest is not installed for you. The project's own call runs, with only
  the tests of the listed file, so pytest itself decides about settings and collected files.
- For a listed `tests.py`, `test.py` or Python file with `_test` or `.test`, or
  `_spec` or `.spec` at the end, in its name, pytest is asked whether it holds
  tests. When it cannot be asked or gives no answer, the local QA run stops
  (exit 3) if the text of the file defines tests, imports them by name or with a
  star import from the project (`from app.cases import *`), or cannot be read.
  Every other Python file counts as a source.
- The evidence names listed Python files whose text defines tests under another
  name or that are not found, and listed folders, or names without their ending,
  whose tests did not run, also in a story with only `.bats` files. An entry such
  as `app/*.py`, or `app/test_*` when it hides a test, is named there too; beside
  Go, vitest, jest or pytest tests the local QA run refuses it.
  `--check-merged` refuses patterns of test names and only names `app/*.py`; like
  the QA run it refuses `app/*` or `app/test_*` beside such tests when it hides one.
  An entry can stay silent when a folder in it has a blank, a comma, a quote or a
  round or curly bracket in its name, when `?` stands for a letter such as `ü`, when
  a file such as `tests.py` there only imports its tests, or when the folder lies
  outside the project folder.
  The first path of a line of the File List is an entry; a missing file that only
  a remark behind it names is noted, not refused.
- A note says when `PYTEST_ADDOPTS` is set and not passed on, and the
  `--check-merged` report names tests that the settings of pytest leave out.

#### Changed
- **A listed file that is clearly a test now stops the local QA run before it
  starts (exit 3) when it does not exist or no runner fits it.** Before, it was
  passed over, and the review could pass without it. Correct the path in the File
  List, or name a test command for the file in a stack.
- A story that lists only sources also gets the Go, Python, TypeScript and
  JavaScript tests named like them, when each name exists once. When it does not,
  or no runner fits, the run stops (exit 3): list the tests in the File List.
- Listed Go, Python, TypeScript and JavaScript tests below a `fixtures`, `fixture`
  or `testdata` folder are not run, also by `--check-merged`; the run names them.
- `review-gate.sh` refuses a PASSED for QA Tests when a listed Go, vitest, jest or
  pytest file was not part of the run, had all its tests skipped, or skipped a
  test in the run, and when no test ran at all. A Go, vitest, jest or pytest file,
  or a pattern such as `app/*.py`, that came into the File List after the run is
  refused by name: run the tests again. A folder, a pattern without a file ending
  or a test of another kind that came later is not noticed. Evidence taken over
  from CI has only totals and is not asked per file.
- A listed shell file (`.sh`, `.bash`) of a test folder counts as a helper, also
  by `--check-merged`: a note names it. Before, `--check-merged` refused names
  such as `test_common.sh`.

### Review reports of earlier rounds are kept

#### Changed
- From the second review round on, each per-story review report gets a round
  suffix, for example `code-review-<key>-pass2.md`, instead of replacing the
  report of the round before. The first round keeps the plain name. A re-run
  within one round still replaces that round's report.
- `resolve-review-report-path.sh` accepts `--round <N>`, and
  `register-write.sh round-info` prints `round_ordinal`, the number of the
  round a report written now belongs to.
- The review summary links the latest round's report of each gate, and the
  retrospective counts each gate once per story.
- **The mobile review report is now named `mobile-review-<key>.md`** (before:
  `<key>-mobile-review.md`).

#### Fixed
- Checking the same merged commit again in a later review round wrote a report
  identical to the first one, so the round could not record it ("report already
  recorded on another round"). The `--check-merged` report now names its run,
  and takes `--run-id` and `--round`. Reusing an old report is still refused.

### The stack declared in the project config chooses the developer persona

#### Changed
- The persona lookup now reads `stacks[].language` from `project-config.yaml`
  (for example `typescript` gives the TypeScript developer). `--stack` and the
  story's `stack:` field still come first; the file markers are used only when
  the config gives no single answer. Before, the configured stack was never
  used, and a project without file markers got exit 2. The developer in
  `/gaia-dev-story` and the reviewer in the review skills can change for
  projects whose configured language differs from their file markers.
- **React Native projects that declare `language: TypeScript` now get the
  TypeScript developer instead of the mobile developer**, which also changes
  the tools the mobile review uses. To keep the mobile developer, set
  `stack: mobile-dev` in the story file, or pass `--stack mobile-dev` to the
  lookup.
- When the project config cannot be read or is not valid YAML, the file markers
  decide, and one line on stderr names the file and the problem.

### Shortened commit subjects keep a title word; unsupported stack languages are named

#### Changed
- When no declared stack has a language with a developer persona (for example
  only `rust`, or a stack entry without `language:`), the persona lookup still
  uses the file markers, and one line on stderr now names the language or says
  that it is missing. Before, it was skipped without a note.
- The declared languages `java-maven` and `java-gradle` now give the Java
  developer, and `c` and `cpp` the embedded developer.
- The commit-message helper refuses a `--scope` that is so long that no title
  text fits in the 72-byte subject. Before, it cut the scope itself.

#### Fixed
- A commit subject no longer shrinks to `feat: wire` when the first title word
  is too long for the 72-byte limit; that word is cut instead.
- A cut inside a word no longer splits a multibyte character, so the subject
  stays valid UTF-8.
- A parallel `/gaia-run-sprint` recognises an undecidable developer persona by
  a fixed reason word instead of the full message text, so a reworded message
  can no longer bring back the silent fallback to the Bash developer.

### Several declared stacks: the file markers choose the developer persona

#### Changed
- When a project declares stacks that map to different developer personas, or a
  supported language next to an unsupported or missing one, the file markers
  in the project root now choose the persona (`go.mod` gives the Go developer),
  and one line on stderr says so. Before, the first declared stack was used
  without a note when no marker matched a declared stack. One declared stack,
  or several that share one persona, work as before.
- **Projects with several different stacks and no file marker in the project
  root now get exit 2** from the persona lookup, so `/gaia-dev-story` and the
  review skills stop instead of using the first declared stack. To choose the
  developer, set `stack:` in the story file, or pass `--stack` to the lookup.
- A parallel `/gaia-run-sprint` stops in that same case, with the same message,
  instead of using the Bash developer. `next` exits 12 and names the story;
  nothing is created for it, running stories continue, and after `stack:` is
  set (or a marker is added) the next call dispatches it.

#### Fixed
- Without `yq`, the lookup now also reads a `stacks:` list that is not
  indented, and only the `language:` of the stack entry itself.

### Dev-story finalize refuses when the push remote is missing

#### Fixed
- With a promotion chain configured, `/gaia-dev-story` finalize no longer
  closes a story when the repository has no push remote. It used to skip push
  verification and report success although the branch was never pushed. It
  now exits 1, names the missing remote (`origin`, or the name in
  `GAIA_VERIFY_PUSH_REMOTE`) and writes no checkpoint and no lifecycle event.
  Without a promotion chain, finalize still completes with its skip notice.
- `verify-push.sh` reports a missing remote by name only, with no git error
  text, URL or credentials. A `GAIA_VERIFY_PUSH_REMOTE` value that is not a
  plain remote name (it contains `:`, `/` or `@`) is refused without printing
  it. The detached-HEAD, `main`/`staging` and `GAIA_PUSH_VERIFY=skip` skips
  still apply first.

### Review gates record verdicts for fix/ branches and merged commits

#### Fixed
- The review gates found and accepted a story's worktree only on a
  `feat/<key>-` branch. A story developed on a `fix/` branch, or with the key
  in lowercase (`fix/e12-s3-…`), could not get a recorded verdict, and a
  merged story with no worktree could not be reviewed at all. One shared rule
  now decides whether a branch belongs to a story: `feat/`, `feature/`,
  `fix/`, `hotfix/` or `bugfix/`, then the key in any letter case, then `-`
  or the end of the name. `review-order.sh find-worktree`, the new
  `review-order.sh check-worktree`, every review skill's gate-write block and
  the code-review setup use it. A branch of another story (a longer or shorter
  key) or a branch that names no story is still refused, and no row is written.

#### Added
- `--commit <sha>` for the review skills, for a merged story with no
  worktree. `review-order.sh commit-checkout` refuses a commit that is not on
  the integration branch (the first promotion-chain branch), otherwise makes
  an unchanged, detached checkout of it beside the story worktrees; the gate
  row is bound to that commit and the checkout is removed once the row is
  recorded. A checkout the review changed is refused and kept. No `feat/`
  worktree is made. `/gaia-review-all` reviews a merged commit through that
  checkout, passed to each reviewer as its worktree.

### Sprint commands without a sprint argument change the sprint's own file

#### Fixed
- With per-sprint files, `sprint-state.sh` commands run without a sprint
  argument in a session that is not bound to a sprint wrote only
  `sprint-status.yaml`, which is a copy of the last activated sprint. They
  reported success, and the next refresh of the copy lost the change. This hit
  `set-phase`, story `transition`, `inject`, `reconcile` and
  `record-escalation-override` (so a recorded override of an escalation stop
  could vanish). Story commands now write the file of the story's own sprint
  (its `sprint_id`, which must be an open sprint), also when that sprint is not
  the last activated one. `reconcile` and `record-escalation-override` write
  the file of the last activated sprint and name it on stderr. When the sprint
  cannot be determined or its file is missing, the command exits 1 and changes
  no file.
- A session bound to a sprint only through its session id now has its binding
  read before the target file and its lock are chosen, so the bound sprint's
  file is written.
- A story `transition` refused because the sprint file has no row for the story
  no longer changes the story file first.

#### Changed
- `set-phase` accepts `--sprint <id>` / `--sprint-id <id>` naming the open
  sprint that holds the story. A sprint that does not hold the story, a closed
  sprint, an unknown sprint or an empty value is refused with a message.

### Parallel sprint runs: no early end, and each run keeps its own session

#### Fixed
- When the last waiting stories of a phase were already done (or had an
  invalid key), the parallel scheduler reported the sprint as complete although
  later phases still had work. The same `next` call now closes the phase,
  starts the next one and dispatches its stories. The sprint is reported
  complete only when no phase has waiting or running work.
- A story that was merged but not done, was put back in the queue and then
  turned done is now closed out like any other done story: its teammate is shut
  down, its worktree is removed and its outcome is recorded as done. Later
  stories are no longer reported as started before it was done.
- The `/gaia-run-sprint` commands for `next`, `record` and `status` now carry a
  placeholder for the session path that `plan` prints. They used a shell
  variable that is empty in a new shell, so with two sprints on one machine a
  command could act on the other sprint.

### Sprint file layout changes no longer lose a parallel write

#### Fixed
- The move to per-sprint files (when a second sprint starts) and the move back
  to a single file (when the limit returns to 1) now hold the sprint locks
  before they copy, replace or remove a sprint file. A command writing the
  sprint at the same time is no longer silently lost.
- A command that was waiting for the sprint lock while the layout changed now
  stops with a message and changes nothing, instead of writing the proxy or a
  removed file and reporting success. Run it again.
- When a sprint lock is held past its wait limit, the layout change does not
  run and the message names the lock and the limit. `init` exits non-zero; a
  command whose own change was already saved keeps its exit code.
- Both layout changes copy through a temporary file, so an interrupted change
  always leaves the sprint complete in at least one file, and a repeated run
  finishes it. An interrupted move to per-sprint files now keeps the
  per-sprint file instead of copying the older single file over it.
- With a limit above 1 but only one sprint so far, `set-goals`, `set-shape`,
  `set-review-justification` and `transition --sprint` with `--sprint` now
  use the single sprint file instead of failing on a per-sprint file that
  does not exist yet.

### Changed
- dev-story Step 2a now resolves the story's own sprint file in concurrent
  mode and auto-activates it, instead of reading the compatibility proxy.
- The planned-to-active readiness gate accepts sprints with stories already
  in progress, review, or done (in-flight), while still refusing backlog or
  unmaterialized stories.
- The sprint-level planned-to-active transition is now serialised under the
  lifecycle lock, preventing a race when two dev-story runs activate the
  same planned sprint concurrently.

### Test Automation: PASSED is tied to the tested commit

#### Added
- `/gaia-test-automate --check-merged` runs the test files a merged story
  lists against a pinned checkout, without changing it, and writes evidence
  and a report that name the full commit.
- `qa-test-runner.sh` names the commit of its `--code-tree` in the execution
  evidence (`head_sha`), and has a `--listed-tests-only` option.

#### Changed
- `review-gate.sh update` refuses a Test Automation PASSED unless the evidence
  names the commit the row is bound to and reports at least one executed test.
  It also refuses it when `jq` is not available. Before, evidence from another
  commit was accepted. FAILED and the other gates are not affected.

#### Fixed
- `qa-test-runner.sh` records zero tests, instead of one passed test, when a
  bats run contains no tests.
- `/gaia-test-automate --check-merged` reports that no test was executed
  (exit 3), instead of a failed test (exit 2), when a listed file is empty or
  has only skipped tests and the installed bats exits non-zero for it.

### Review verdicts: each gate judged on its own findings

#### Fixed
- When several review gates rate the same finding, each gate is now judged on
  its own rating. Before, a finding one gate rated as blocking also failed
  every other gate that had rated it as minor. A recorded severity resolution
  still decides for all gates that rated the finding.
- `/gaia-test-perf` and `/gaia-test-dast` no longer fail their gate because
  of another gate's open findings.
- `verdict-resolver.sh --gate` returns BLOCKED, with the reason, for a
  register rating that names no gate and for an open blocker that belongs to
  no known gate. Before, such a finding could be skipped silently.

#### Changed
- `review-gate.sh update` refuses a PASSED verdict while the story's findings
  register holds an open blocker for that gate, or when the register cannot
  be read. The message names the gate and the findings. `carry-forward`
  applies the same check. FAILED and UNVERIFIED are always accepted, and
  stories without a findings register are not affected.
- `verdict-resolver.sh --gate` lists the open blockers of the gate, and those
  of other gates, on stderr.

### Parallel writes to one sprint

#### Fixed
- Parallel `sprint-state.sh inject` calls into one sprint no longer fail with
  a lock timeout: each call waits for its turn for up to 60 seconds, instead
  of 5. The same wait now applies to every `sprint-state.sh` command that
  takes the sprint-status lock: transition, reconcile, set-phase, rollover,
  close, clearing a story's sprint, and recording an escalation override.
- `sprint-state.sh` set-goals, update-goals, set-shape,
  set-review-justification and `transition --sprint` now take the
  sprint-status lock too. Before, one of them running next to an inject could
  silently undo the other's change, with both reporting success. They wait
  like the other commands and, at the limit, fail without writing.
- `transition-story-status.sh` and `set-story-sprint.sh` now wait up to
  60 seconds for the story-status lock instead of 5, and a second rollover of
  the same story waits as long for the first. Before, they could give up while
  the holder was itself still queuing for the sprint. At the limit, the two
  story scripts exit 6 and name the lock and the limit.

#### Added
- `GAIA_SPRINT_LOCK_TIMEOUT` sets these waits, from 1 to 600 seconds.

### QA review: bounded story-scoped test runs

#### Fixed
- The QA test runner now reads every entry of a story's File List: deeper
  sub-headings inside the section (for example `#### New` under
  `### File List`) no longer end it, labelled entries such as
  `- New: <path>` yield the path, and an entry quoting several paths yields
  each of them.
- File List entries that start with the configured product folder's name
  now resolve inside the code tree instead of naming a doubled path, so
  their tests are found rather than silently replaced by the full suite.
  Only the final segment of the configured `project_path` is recognised,
  and only when the entry does not already exist as written.
- Story-scoped runs pass each discovered test file to the test runner as a
  literal argument, so a file name holding spaces or shell syntax can no
  longer widen the run or execute a command.

#### Added
- `qa-test-runner.sh --require-story-scope` fails closed instead of falling
  back to the full suite: when the story's tests cannot be determined, when
  the Test Execution Bridge is enabled, or when no active tier can be
  narrowed, nothing runs, a skipped evidence document records the reason,
  and the runner exits 3. The same refusal applies when no tier is active
  in the local context and when a required tier (the default) declares no
  command or uses a different test runner; an optional tier in either state
  is recorded as skipped. The QA review's local-tier run now passes this flag.

### Stack test command defaults for user projects

#### Fixed
- The CI stack test runner's bash default no longer points at the
  framework's own test path. It runs `bats -r tests` (or `bats -r test`)
  from the project root, and stops with a clear message naming the stack
  when neither directory exists. The test command's exit status is passed
  through unchanged.
- Kotlin (`./gradlew test`, or `gradle test` without a wrapper), Swift
  (`swift test`), React Native (`npm test`), Rust (`cargo test`) and .NET
  (`dotnet test`) stacks now have defaults. Embedded stacks and other
  languages without a default get a message asking for `test_cmd` on the
  stack.

### Scanner evidence and File List divergence check without a remote

#### Fixed
- Security Review scanner evidence no longer stops with "cannot resolve
  diff base" in a project that has no remote. Each candidate branch is
  looked up as a fully qualified remote-tracking ref and then as a local
  branch, and the resolved commit is used directly, so a tag with the same
  name cannot shadow the branch. A configured promotion-chain branch is
  still the only branch tried; if it is missing, or it is the checked-out
  commit, the run stays incomplete.
- The File List divergence check uses the same lookup. A branch whose
  commit is HEAD (checked out, or a detached checkout at its tip) is never
  used as its own base, so committed files are no longer hidden. A base
  given as origin/<branch>, refs/remotes/origin/<branch> or
  refs/heads/<branch> is used exactly; if that ref is missing, or the base
  is a tag or a commit, the check is skipped with a message instead of
  using another branch.
- Only in a repository with no remote and no usable integration branch do
  both checks compare all tracked files present at HEAD, and they say so on
  stderr. A failed read of the repository's remotes stops the check instead
  of widening its scope.

#### Known limitation
- The review packet builder still needs a promotion-chain branch to find
  its first-round base; without one it skips the packet with a warning.

### Stale-lock reaper safety hardening

#### Changed
- The shared lock helper's stale-lock reaper (`_al_try_reap`) now uses a
  shadow hard-link mechanism with an inode-guarded delete. A lock file is
  never deleted unless the reaper can prove the file it inspected is the
  same file still at the lock path at deletion time. This closes three
  bugs where the bare `rm -f` could delete a live holder's lock.
- Concurrent reapers are serialised by a file-based mutex created
  atomically via hard link. The file contains a unique owner token (PID
  plus a random nonce) written before the link, so there is never an
  ownerless window and PID reuse cannot produce a false match. Only the
  owner removes its mutex (after a token self-check); a dead owner's
  mutex is never reclaimed automatically. If a reaper dies while holding
  the mutex, acquirers time out with a diagnostic naming the leftover
  file and the manual remedy: stop or quiesce every process that uses
  the lock path, then remove the file.
- Inside the mutex, the reaper renames the lock file to a private temp,
  re-verifies the inode of the renamed file against the shadow, and
  deletes only if they match. On mismatch (a new holder linked between
  the check and the rename), the file is restored via hard link.
- The reaper reads PID and epoch from the shadow link (a private hard
  link the reaper controls), not from the live lock path. A failed read
  (file unlinked between existence check and read) no longer leads to
  deletion.
- An unreadable non-empty lock file (permissions or I/O error) is now
  treated as indeterminate and not reaped, rather than treated as
  ownerless. This prevents the reaper from removing a live holder's lock
  when the content cannot be read.
- Mixed-mode detection: when flock is available, the reaper probes for an
  active flock holder (`flock -n` on fd 222) before reaping an ownerless
  (empty/PID-less) file. A fallback acquirer no longer removes a file
  that a flock process still holds.
- Reverse mixed-mode guard: the flock acquisition path now checks for a
  live fallback holder's PID in the file after acquiring the kernel lock.
  A flock acquirer no longer bypasses a fallback holder.
- The reaper's flock probe is now held through the mutex-guarded
  rename-and-delete, so a flock-mode acquirer cannot take the lock on
  the old inode between the probe and the delete. The probe's inode is
  verified against the shadow-pinned inode before proceeding.
- The flock acquisition path now re-checks that the locked descriptor's
  inode matches the path's inode after flock succeeds. On mismatch (the
  path was replaced while waiting) the lock is released and acquisition
  retries within the original deadline. A single deadline covers all
  flock waits and reopen attempts.
- The lock-path type enforcer now distinguishes a transient vacancy
  (path vanished between existence and type checks during concurrent
  reaping) from a genuinely non-regular entry. Vacancies are retried;
  permanent entries (non-empty directories, fifos, sockets) fail at once.
- The `.lock-tmp.*` residue sweeper in the directory-reclaim path also
  cleans `.lock-reap.*` shadow residue left by a crashed reaper.
- Publication refusals (the post-link inode check failed) now return a
  distinct exit code (`ACQUIRE_LOCK_EXIT_PUBLISH`, 6) so callers can
  distinguish them from permanent failures and retry appropriately.
- **Mixed-mode double-holder fix:** a flock-mode acquirer now enters only
  when the locked file descriptor shows an empty file (checked via stat
  on the fd, never the pathname). A non-empty file — such as a crashed
  fallback holder's stale record — triggers a reap attempt and retry
  within the original deadline, with bounded backoff while waiting for
  the age threshold. This prevents a flock holder and a fallback reaper
  from both entering simultaneously on a stale dead-PID record. Older
  helper versions are compatible only by quiescing all processes before
  upgrading.
- Flock capability is probed at source time: if `-w` (timeout) is not
  supported (e.g. BusyBox flock), the helper uses a bounded `flock -n`
  polling loop within the original deadline with backoff and jitter. If
  neither `-w` nor `-n` is supported, flock is treated as incompatible
  and the fallback path is used. The parallel-execution gate now checks
  capability, not just presence, and rejects incompatible flock with a
  diagnostic naming the missing feature.
- Temp files are now created exclusively via `mktemp` (O_EXCL), so
  concurrent subshells on bash 3.2 (which share `$$` and can draw the
  same `$RANDOM`) never collide on the temp name.
- The owner token and release check now use the real per-acquirer PID
  (via `/proc/self/stat` on Linux, or an exclusive-mktemp `sh` probe on
  macOS bash 3.2; fails closed if neither works — never falls back to `$$`),
  so subshells of the same parent correctly identify and release only
  their own locks. The fallback mixed-mode guards use the same identity.
- A failed publication check now cleans up the stale lock it left behind
  by reading the file and removing it only if the full token (PID, epoch,
  and a per-acquisition nonce) matches the exact line this acquisition
  wrote. A replacement holder's lock is never moved, renamed, or removed
  by the cleanup.
- Release now compares the full token (not just the PID) against the lock
  file content, so two acquisitions by the same PID in sequence cannot
  accidentally remove each other's locks. Old two-field records are
  handled with a PID-only fallback for compatibility.
- The post-release empty-file sentinels in `transition-story-status.sh`
  and `set-story-sprint.sh` are removed. Under the fail-closed reaper
  rule, an empty lock file left at the lock path could block a
  process without flock from acquiring.
- The action-items escalation incrementer (`action-items-increment.sh`)
  now uses the shared lock helper instead of self-managed flock/mkdir,
  so it participates in the same serialization domain as the writer
  and produces the same timeout handling and diagnostics.
- On hosts without flock (for example macOS by default), an empty
  `.story-status.lock` left by earlier versions blocks story transitions
  until it is removed once by hand, as described in the troubleshooting
  guide's lock-recovery section. No automatic migration.
- The troubleshooting page documents one-time manual lock recovery
  for the "cannot safely clear" and reaper-mutex timeout messages.

#### Added
- `_al_reap_window_hook` test-only function hook: fires between the
  shadow pin and the final inode comparison in `_al_try_reap`, letting
  tests inject a deterministic replacement of the lock file.
- `_al_reap_pre_rm_hook` test-only function hook: fires inside the reap
  mutex after the inode comparison passes, just before the rename-and-
  verify removal step. Lets tests pause a reaper in the real window to
  prove the mutex serialises concurrent reapers.

### CI JUnit ingestion and SHA-pinned validation

#### Added
- CI JUnit evidence ingestion: the QA review gate now fetches JUnit artifacts
  from completed CI runs for the review commit, validates that every run's head
  SHA matches the code tree HEAD, and produces CI-derived execution evidence
  without running local test tiers.
- New `scripts/ci-junit-fetch.sh` — downloads JUnit artifacts from GitHub
  Actions runs for a given commit, filters to valid JUnit XML, and writes
  per-run metadata (URL, SHA, attempt, duration).
- New `scripts/validate-junit-sha.sh` — recomputes HEAD at validation time,
  compares against every run record and any XML-embedded commit property, and
  requires HTTPS run links. Rejects with `junit_sha_mismatch`,
  `junit_run_link_missing`, or `junit_parse_error`.
- `schemas/execution-evidence.schema.json` gains an optional `ci_source` block
  (provider, run URLs, head SHA, attempt) and the `tier` field now accepts `ci`.
- `/gaia-check-dod` shows CI run links and the pinned SHA as read-only
  information next to the CI checklist item when `ci-junit-evidence.json` is
  present.
- Review packet CI section includes the CI JUnit evidence summary (run links,
  SHA, totals, skipped count) when present for the round's head commit.
- New bats suites: `ci-junit-ingestion.bats`, `validate-junit-sha.bats`,
  `qa-ci-evidence.bats`.

#### Upgrade notes
- **Hardening default active on upgrade**: SHA-pinned CI JUnit evidence is ON
  by default with no configuration needed. Projects whose CI publishes JUnit
  artifacts named with `junit` (case-insensitive) get automatic CI evidence
  ingestion. Projects without CI or without JUnit artifacts keep today's local
  test runs unchanged.

### Regression-rule gate and seed library

#### Added
- Regression-rule gate: code and security reviews enforce that every confirmed critical/high pattern bug ships a regression rule with tests. The gate runs two checks (`story-check` and `library-check`) before the verdict and records blocking findings for any missing or stale rule.
- New `regression-rule-check.sh` script with `enabled`, `story-check`, and `library-check` subcommands.
- New `register-write.sh` subcommands: `--pattern-class <slug>` on `add` (stores a pattern class marker on critical/high findings), and `link-rule` (links a regression rule to a register entry). Both are the sole writers under the register lock.
- Seed rule library at `plugins/gaia/scripts/lint-rules/` with three semgrep rules: `always-on-fake-sign-in`, `sql-built-with-sprintf`, and `hardcoded-credentials`, each with must-fire and must-not-fire test fixtures.
- CI step: `semgrep --test` validates the shipped rule library on every pull request.
- `review.regression_rule_gate_enabled` config key (boolean, default true). Set to `false` to turn off the gate and run reviews as before. The report states when the gate is turned off by config.
- `/gaia-doctor` shows the regression-rule gate status (on / turned off by config).
- Scanner-evidence step passes library `rule.yml` files to semgrep as extra configs and excludes library test fixtures from scanning.
- Lint pack gains `--rules-dir` option to load external `rule.lint` files from the shipped and project libraries.
- `CODEOWNERS` entry for `plugins/gaia/scripts/lint-rules/`.

#### Upgrade notes
- **Hardening default active on upgrade**: the regression-rule gate is ON by default. If a critical/high pattern finding in a reviewed story's register has no linked rule, the review records a blocking finding and the gate verdict is FAILED. To turn it off, set `review.regression_rule_gate_enabled: false` in `project-config.yaml`.

### Action-items writer lock hardening

#### Changed
- The action-items writer (`action-items-write.sh`) now acquires its lock
  through the shared lock helper (`scripts/lib/acquire-lock.sh`) instead of
  hand-rolled mkdir/flock loops. Both `aiw_append_entry` and `aiw_resolve`
  use the same lock path and timeout. Two behaviour changes:
  - **Fail-closed under parallel execution:** when `GAIA_PARALLEL_EXECUTION=1`
    is active and flock is absent (or `GAIA_LOCK_FORCE_FALLBACK=1` is set),
    the writer now exits with `status=error` and
    `reason=<function>: lock unavailable (parallel execution requires flock)`
    instead of silently falling through to the fallback path.
  - **Flock-path timeout:** the flock path now respects
    `GAIA_AIW_LOCK_TIMEOUT` (default 120 s) instead of blocking indefinitely.
    A dead holder's fallback lock is reaped only after 360 s at the default
    timeout.
- `aiw_write` now computes the next id and the dedup check inside the lock,
  so concurrent appends never produce duplicate ids or slip past the dedup
  check.
- `aiw_resolve` creates its temp file only after the lock is held, so a
  timeout leaves no leftover temp files.
- The writer no longer removes a legacy `.lockdir` folder automatically.
  A leftover directory from an older writer version is left untouched;
  manual removal (after stopping all GAIA processes) is documented in the
  troubleshooting guide under "Lock recovery".
- The writer's lock wrapper now distinguishes permanent failures (fails at
  once with the helper's reason) from transient publication refusals
  (retries within the remaining deadline only). Non-timeout failures no
  longer spin for the full timeout, and "parallel execution requires flock"
  is reported only when flock is actually absent.
- See also **Stale-lock reaper safety hardening** above for the shared
  helper changes. On hosts without a usable `stat` (neither GNU nor BSD
  format), the fallback reaper never deletes an empty or dead lock file;
  a crashed holder's lock remains until removed by hand. On hosts where
  some processes have no usable flock on their PATH, those processes can
  no longer clear an empty lock file that a flock-mode process may hold;
  they time out with a diagnostic naming the cause, and recovery is
  manual (make util-linux flock available on the process's PATH, or
  quiesce every user and configure all to one locking mode). If a reaper dies
  while holding its serialisation mutex, the stale lock is no longer
  cleared automatically and acquirers time out with a diagnostic naming
  the leftover file. Recovery is manual: stop every user of that lock
  path, then remove the file.

### Review packet assembly

#### Added
- Deterministic review packet builder (`scripts/review-packet-builder.sh`): assembles a secret-scrubbed `review-packet-{N}.md` per orchestrated review round containing the diff, sorted file list, CI results, lint report, scanner evidence sections, and previous-round summary — all in a fixed order with boundary-marker isolation.
- Token stripping: known CI runner tokens (`ACTIONS_RUNTIME_TOKEN`, `GITHUB_TOKEN`, `ghp_`/`ghs_`/`github_pat_` shapes, etc.) are replaced by `[REDACTED:<name>]` markers before the gitleaks scan.
- Gitleaks secret scan on the staged packet: a detected secret halts the round (exit 3) with section, line and rule but never the secret value. The packet is never stored unscanned (fail closed).
- Scanner evidence validation: missing, incomplete or tampered evidence halts the round (exit 7). When scanner-first is turned off by config, a single notice section is included instead.
- Boundary-marker escaping (`<~<` for `<<`) prevents marker injection. Each evidence section carries a fixed data-not-instructions notice.
- Containment enforcement: the packet's canonical path must resolve inside the story folder; symlinks pointing outside are refused (exit 5).
- Byte-identical determinism: identical inputs produce identical packets (no timestamps, `LC_ALL=C` sorting, fixed section order, no model calls).
- `/gaia-review-all` now builds the packet in the round-start sequence and passes `--packet <path>` to each review gate.
- All six review skills accept an optional `--packet <path>` argument whose content is treated as data only.
- Documentation: `gaia-review-all.html` describes the packet step and halt behaviour; `format-contracts.html` documents the packet layout, boundary markers, escape convention and halt codes.

### Scanner-first security pipeline

#### Added
- Scanner-first evidence collection: security reviews now run configured scanner adapters (semgrep + osv-scanner by default) before any LLM judgment and require complete scanner evidence. The evidence lives at `{story_dir}/scanner-evidence/{run-id}/` with a stable manifest format.
- New adapters: `osv-scanner` (dependency audit), `checkov` (infrastructure-as-code), `cppcheck` (C/C++ static analysis).
- Updated adapters: `semgrep` now supports `.kt`, `.swift`, `.dart` extensions and docker-runner dispatch; `gitleaks` now honours `--input` file lists, runs with redaction, and maps "leaks found" to findings instead of errors.
- `scanner-evidence.sh` entry point with three exit codes (0 complete, 1 config error, 2 incomplete) and an atomic evidence-manifest format that downstream steps read.
- `check-scanner-pins.sh` CI check verifying every scanner in the Dockerfile is exactly pinned with sha256, every FROM line has an `@sha256:` digest, and Sarif.Multitool uses `--version`.
- `scanner-manifest.json` listing every scanner's exact version and per-architecture sha256.
- `review.scanner_first_enabled` config key (boolean, default true). Set to `false` to turn off scanner-first evidence and run security reviews as before. The report states when scanner-first is turned off by config.
- `/gaia-doctor` scanner-health section showing the scanner-first setting and each scanner's status.
- Four new entries in the tool-readiness registry (semgrep, gitleaks, checkov, cppcheck).
- `gaia-tools` image now bundles semgrep, checkov, cppcheck, and gitleaks alongside existing tools.
- `tool-availability-probe.sh` gains `--output` passthrough so callers can collect scanner evidence in one pass.

#### Changed
- `/gaia-review-security` Step 1c runs scanner-first evidence collection before LLM judgment. The scanner evidence is mandatory input; the reviewer must cite scanner findings.
- `/gaia-run-all-reviews` Substep 2.2b collects scanner evidence for the round before dispatching any gate.
- Both steps HALT on incomplete evidence, naming each adapter, its state, and a remediation hint.

#### Upgrade notes
- **Hardening default active on upgrade**: projects without a `tools:` or `review:` section get scanner-first with the default set (semgrep + osv-scanner). If a configured scanner is missing, the review HALTs with a message naming the scanner and offering remediation (install it, switch to the docker runner, change the provider, or set `review.scanner_first_enabled: false`).
- **gitleaks bundled**: the `gaia-tools` image now includes gitleaks. No host install needed when using `brownfield.tools.runner: docker`.

### Pre-push review ordering (opt-in)

#### Added
- `dev_story.review_before_merge` — opt-in boolean in `project-config.yaml` (default `false`). When `true`, `/gaia-dev-story` runs the six-gate review on the story worktree before push so the reviewed commit is the pushed commit. When absent or `false`, today's post-push review order applies with no behaviour change.
- New `review-order.sh` helper with subcommands `check-layout`, `find-worktree`, `merge-guard`, `mode` (prints `pre-push` or `default`), `ancestor-check --base <branch>` (verifies the promotion base is an ancestor of HEAD before push), and `assert-reviewed-head --story <file>` (asserts clean tree and all Review Gate rows bound to HEAD).
- `review-skip-check.sh --bind-head <sha>` — moves PASSED rows not bound to that SHA (stale after a fix commit, or with no binding at all) into the re-run partition.
- `/gaia-run-all-reviews` accepts an optional `--bind-head <sha>` argument forwarded to the skip-check.
- `/gaia-doctor` reports the active review ordering mode (`pre-push review` or `default`) in its review-limits section.
- Interactive stop-and-resume: in non-YOLO mode the pre-push run asks before starting reviews; stopping keeps the story in `review` with a resume command. Re-invoking `/gaia-dev-story <key>` resumes at the review step without re-running the TDD cycle.
- Drift halt: an ancestor check before push halts when the promotion base advanced during the review.
- Layout check: with a promotion chain and a git code path, the mode needs worktree mode on (`GAIA_WORKTREE_MODE=1`), a linked story worktree and a story file outside that work tree. Any other layout halts before any status change, commit or review, with no fallback to the default order, and `/gaia-doctor` warns about it.
- Moving to `done`: in this mode `transition-story-status.sh --to done` and `sprint-state.sh transition --to done` exit 9 until the story's PR is verified merged, and also when the config cannot be read. The run makes that transition as its last action after the merge. With the key absent or `false` no verifier or network call is made.

#### Changed
- Schema: `dev_story` object gains `review_before_merge` (boolean).
- `resolve-config.sh` reads and emits `dev_story.review_before_merge` via `--field`, `--all` and `--format json`; `--all --format json` now prints JSON instead of shell pairs; a one-line flow mapping such as `dev_story: {review_before_merge: true}` now resolves.

### Fix-cycle cap with escalation and critical-security carve-out

#### Added
- Review-process configuration: new `review` top-level section in `project-config.yaml` with `max_fix_cycles` (integer, minimum 1, default 2). After this many failing six-gate review rounds, the orchestration emits ESCALATE and asks the user to choose: accept override, descope to backlog, or one more cycle. Projects upgrading without a `review` section get the default cap of 2 automatically.
- Critical-security carve-out: accept override is blocked when any critical security finding is unresolved or the security gate has no completed report (fail closed). Each sign-off requires all six fields (risk_accepted_by, OWASP category, impact, finding id, round, timestamp).
- New `register-write.sh` subcommands: `count-rounds`, `record-escalation`, `resolve-escalation`, `sign-off-finding`, `record-accept-override`.
- Security report reader helper (`scripts/review-common/security-report-reader.sh`) for extracting critical security findings from the findings register.
- `/gaia-doctor` now reports the active fix-cycle cap under a "Review limits" section (showing the configured value or the effective default of 2).

#### Changed
- `/gaia-run-all-reviews` checks the fix-cycle cap before `complete-round` at the end of each round, so crashed-gate rounds count toward the cap at their decision point.

### Local preflight gate and post-CI smoke hook (2026-11-01)

#### Added
- `preflight_commands` — opt-in array of shell commands in `project-config.yaml` executed sequentially before every push in `/gaia-dev-story`. A non-zero exit (including 127 command-not-found) halts the push with a message naming the failing command and its exit code. Absent or empty = no-op.
- `post_ci_smoke_commands` — opt-in array of shell commands executed after CI goes green and before merge. A non-zero exit halts the merge. Absent or empty = no-op. The smoke runs against the CI-verified commit.
- `run-configured-commands.sh` — deterministic runner script shared by both gates. Reads arrays from project config via yq, executes each command in the story working tree, and reports failures with the command name and exit code.
- Schema additions for both keys with trust-boundary documentation in the descriptions.
- Config hydration passes both arrays through unchanged (read with yq, emitted with jq `--argjson`).
- `/gaia-doctor` lists configured commands; `/gaia-readiness-check` flags empty-string entries.
- Documentation updates in the dev-story command page and configuration reference.

### Review telemetry (2026-11-01)

#### Added
- `review-telemetry-writer.sh` — append-only per-story telemetry for review gate verdicts. Writes one JSON line per gate verdict, per round summary, and per story total to `review-telemetry.jsonl` in the story's artifact folder. Non-blocking (write errors are logged; the review continues). Atomic appends via single `printf` under PIPE_BUF.
- `review-gate.sh update` now accepts optional `--started-at`, `--token-estimate`, `--telemetry-round` and `--telemetry-run-id` flags. When a verdict is PASSED or FAILED (not UNVERIFIED, not a ledger-only gate), the telemetry writer is called automatically.
- `/gaia-run-all-reviews` Step 3 now writes a `round-summary` telemetry line after each round and a `story-total` line when the composite reaches COMPLETE.
- Documentation page for `/gaia-review-all` now includes a "Review telemetry" section documenting the line schema, types, nullable fields and safety properties.

### Walk-up path resolution: git-bounded outside HOME (2026-10-24)

#### Changed
- `gaia-paths.sh` and `resolve-config.sh` walk-up: outside HOME (or when HOME is unset or "/"), the walk is now bounded by git — the repo top-level for a regular repo, or the parent of the main checkout for a linked worktree (when that parent is an ancestor of the CWD; otherwise the worktree's own top-level). A worktree of a repo whose main checkout is HOME (e.g. a dotfiles repo) stops at its own top-level to avoid walking through world-writable shared ancestors. Previously the walk climbed to `/` outside HOME, so a planted `.gaia/` in a shared ancestor could hijack the project root. The main checkout directory is always excluded in linked worktrees. **Note:** non-git projects opened from a subdirectory outside HOME, and devcontainer layouts with in-tree repos, should set `CLAUDE_PROJECT_ROOT` explicitly.
- `resolve-config.sh` local overlay discovery now checks the canonical `.gaia/config/global.yaml` path alongside the legacy `config/global.yaml`. When `CLAUDE_PROJECT_ROOT` is set and the shared path is already resolved, the walk-up and its git detection are skipped.
- HOME is canonicalized (`pwd -P`) alongside PWD for stable comparisons with symlinked HOME directories.

### Shared findings register and unified blocking rule (2026-10-14)

#### Added
- Shared findings register: all review skills (code review, QA tests, security review, test automation, test review, performance review) now record findings in a single per-story findings register and apply one verdict rule. A gate is failed only when an unresolved blocker exists in the register.
- Shared findings rubric (`knowledge/shared-findings-rubric.md`) defines severity levels, the blocker definition, the register schema, and the single verdict rule.
- `verdict-resolver.sh` gains a `--register` flag. When present, the register rule replaces the LLM-Critical rule. Without `--register`, output is byte-identical to before.
- `resolve-review-report-path.sh` supports a `findings-register` type (`.yaml` extension).
- `register-write.sh` — sole sanctioned writer for the findings register, with subcommands for adding, merging, resolving severity, setting disposition, recording gate runs, computing gate status, triaging non-blocking entries, and writing Findings rows.

#### Changed
- Test-DAST and test-performance now block on high-severity findings (previously only critical findings blocked via the resolver; aligns with the shared blocker definition).
- QA-tests critical-promotion restriction now references the shared blocker definition instead of a local rule.
- Security review and performance review no longer define local "failed on critical or high" verdict rules; they use the shared register rule.

### Repo rename — `gaia-public` → `gaia-framework`

- The GitHub repo previously published at `https://github.com/gaiastudio-ai/gaia-public` is now `https://github.com/gaiastudio-ai/gaia-framework`. GitHub serves a permanent 301 redirect from the old URL so existing clones, web links, and `git fetch` calls continue to work for an extended window (~6 months by GitHub policy).
- **For end users:** if you already installed the marketplace via `/plugin marketplace add gaiastudio-ai/gaia-public`, the redirect keeps it operational. To clean up the old slug, run `/plugin marketplace remove gaiastudio-ai/gaia-public` then `/plugin marketplace add gaiastudio-ai/gaia-framework`. The plugin-cache directory at `~/.claude/plugins/cache/gaiastudio-ai-gaia-public/` is left behind by the substrate; you can `rm -rf` it once the new `~/.claude/plugins/cache/gaiastudio-ai-gaia-framework/` is populated.
- **For documentation:** the published docs site moved from `https://gaiastudio-ai.github.io/gaia-public/` to `https://gaiastudio-ai.github.io/gaia-framework/`. Pages publishes under the new repo slug; the old URL becomes a dead link (GitHub Pages does not redirect renamed projects automatically).
- **For in-tree references:** every operational reference (plugin.json `homepage`, statusline `repos/.../releases/latest` API call, statusline OSC8 release-link, cache-recovery script slug, install instructions in `README.md` + `CLAUDE.md` + `gaia-migrate` SKILL) plus every prose path-prefix in `documentation/` and `plugins/gaia/skills/**/SKILL.md` was rewritten to `gaia-framework`. 234 files / 539 line edits in a single sweep. Historical CHANGELOG entries preserve the pre-rename `gaia-public` URL verbatim — those describe what was true at ship time and the GitHub redirect keeps them clickable.

### Sub-rubric loader pipeline migration

- `plugins/gaia/scripts/rubric-loader.sh` gains a sub-rubric phase between
  the base layer and the regime layers. Sub-rubric files live under
  `<rubrics_root>/sub-rubrics/*.json`, are filtered by an optional `when:`
  predicate (equality, array intersection, AND across keys — no OR / no
  negation / no nesting), and merged in deterministic order (numeric prefix
  `^[0-9]+-` ASC before LC_ALL=C alpha for non-prefixed).
  - New `--config <path>` flag injects a project-config YAML for predicate
    evaluation; absent ⇒ empty context, so project_kind-gated sub-rubrics are
    correctly EXCLUDED for projects that do not declare `project_kind` (the
    typical brownfield case).
  - New `--debug-order` flag emits one filename per line in sub-rubric merge
    order (diagnostic only).
  - The sub-rubrics directory is OPTIONAL — when absent or empty the loader
    is a no-op for this phase, preserving byte-identical output for every
    existing project shape.
  - Mobile SKILL-side rubric path (`gaia-review-mobile/SKILL.md`, mobile-*
    base rubrics) is UNTOUCHED; the post-Phase-2 cleanup story will migrate
    mobile to the loader-side path.
  - New byte-identical contract test
    `plugins/gaia/tests/E77-S4-rubric-loader-contract.bats` (8 acceptance
    criteria, baseline + diff-canary fixtures) gates the migration.
  - New full regression suite
    `plugins/gaia/tests/E77-S4-rubric-loader-regression.bats` (12 tests
    covering every base skill + regime overlay + empty-sub-rubrics no-op +
    no-config and unconditional-include semantics) ships with this story.

### v1.132.x — Dev-story tooling quirks cleanup

- Bundle four dev-story tooling quirks into a single cleanup pass.
  - `dod-check.sh` no longer falls through to the system POSIX
    `/bin/test` builtin for the `tests` row. The script now resolves a
    project test command via deterministic precedence:
    `config/project-config.yaml test_cmd:` → `package.json scripts.test`
    (via `npm test`) → `bats tests/*.bats` discovery. When no signal
    resolves, the row is reported as `SKIPPED — no test runner detected`
    (exit 0), never `FAILED`.
  - `dod-check.sh` subtask scan is scoped to the `## Tasks / Subtasks`
    section. Unchecked items in `## Definition of Done` (e.g., "PR merged
    to staging" pre-merge) and `## Acceptance Criteria` are intentionally
    excluded from the count. Stories whose Tasks/Subtasks are all checked
    now PASS the subtask row even when the DoD section legitimately
    carries unchecked items at Step 9.
  - New shared parser library
    `skills/gaia-dev-story/scripts/frontmatter-lib.sh` with `fm_slice`
    (extract YAML frontmatter block) and `fm_get_field` (read a single
    field). `story-parse.sh`, `pr-body.sh`, and `commit-msg.sh` now
    source the library instead of carrying three duplicated awk
    implementations of the same primitive.
  - `commit-msg.sh` emits commitlint-safe subjects by prepending a
    lowercase verb derived from the story `type:` field (`feature` →
    `wire`, `bug` → `fix`, `refactor` → `refactor`, `chore` → `update`).
    Story titles that already start with a lowercase verb are passed
    through unchanged. Effect: PRs opened from a `/gaia-dev-story` run
    on a story whose title begins with an ALL-CAPS or PascalCase token
    (e.g., `SKILL.md gate wiring`, `API client retry policy`) now pass
    the `lint-pr-title` GitHub Action check without manual `gh pr edit`
    intervention.

### v1.131.x — TDD Review Gate Default

- **Deprecation — `/gaia-dev-story` Steps 1, 10, 11 narrative fallback**: the
  inline LLM narrative paths for frontmatter parsing (Step 1), commit-message
  composition / promotion-chain inference (Step 10), and PR-body construction
  (Step 11) are deprecated in v1.131.x and removed in v1.132.0. The canonical
  paths now run through `story-parse.sh`, `detect-mode.sh`, `check-deps.sh`,
  `promotion-chain-guard.sh`, `commit-msg.sh`, and `pr-body.sh`. Brownfield
  projects on a stale plugin retain a single-minor-version fallback gated on
  `command -v <script>`; upgrade to v1.132.0 will hard-remove the fallback.
- Wire the six new helper scripts (`story-parse.sh`, `detect-mode.sh`,
  `check-deps.sh`, `promotion-chain-guard.sh`, `commit-msg.sh`, `pr-body.sh`)
  into `/gaia-dev-story` SKILL.md at Steps 1, 10, and 11. Narrative fallback
  retained for one minor version (v1.131.x → v1.132.0) so brownfield projects
  don't break mid-upgrade. Regression bats at
  `tests/dev-story-script-wiring.bats` enforces the wiring contract.
- Introduce the `dev_story.tdd_review` config block consumed by
  `/gaia-dev-story`. The block ships in `project-config.schema.yaml` and
  `project-config.yaml.example` with the following defaults:
  - `threshold: medium` — risk threshold at which the post-Red TDD review
    gate prompt fires. Allowed values: `off | low | medium | high`.
  - `phases: [red]` — TDD phases at which the review fires.
  - `qa_auto_in_yolo: true` — YOLO mode auto-runs the QA review after
    the gate.
  - `qa_timeout_seconds: 600` — per-review timeout for the QA auto-run.
  - **User-visible effect:** stories with `risk: medium` or higher will
    see a one-time prompt after the TDD Red phase asking whether to run
    the review immediately. Existing low-risk and unset-risk stories see
    no behavior change.
  - **Opt-out:** set `threshold: off` in your shared `project-config.yaml`
    to disable the gate entirely.
  - The four resolved values round-trip via
    `resolve-config.sh --field dev_story.tdd_review.<key>`.

### Sprint 24 (GAIA Native Conversion Program)

#### Reverted

- Restore `allowed-tools:` as the canonical SKILL.md frontmatter field across
  all 115 plugin skills and 3 enterprise mirror skills. A prior change had
  renamed `allowed-tools:` → `tools:` based on a misreading of the Claude Code
  skills documentation at https://code.claude.com/docs/en/skills. On 2026-04-19
  the official docs were re-read and confirmed that `allowed-tools:` IS the
  canonical field name (both the YAML list form `allowed-tools: [A, B]` and the
  space/comma-separated string form `allowed-tools: A, B` are accepted). The
  "0 skills" symptom that motivated the original change is unrelated — it is a
  known limitation of `/reload-plugins` not counting plugin-shipped skills;
  Anthropic's own `claude-code-setup` plugin reproduces the same counter
  behavior while shipping `tools:` in its SKILL.md.
  - Net effect: documented canonical field name restored; no behavioral
    change because both forms are accepted by the Claude Code skill loader.
  - `plugins/gaia/skills/*/SKILL.md` (115 files): `tools: A, B, C` →
    `allowed-tools: [A, B, C]` (YAML list form).
  - `gaia-enterprise/plugins/gaia-enterprise/skills/*/SKILL.md` (3 files):
    re-reverted in lockstep in the enterprise repo.
  - `plugins/gaia/scripts/fix-skill-tools-field.sh` removed; replaced by
    `plugins/gaia/scripts/revert-skill-tools-field.sh` — idempotent
    companion script that converts `tools: A, B, C` back to
    `allowed-tools: [A, B, C]`.
  - `plugins/gaia/tests/skill-frontmatter-guard.bats` flipped: now enforces
    that every plugin SKILL.md uses `allowed-tools:` (not `tools:`) and
    that values use YAML list form.
  - `.github/scripts/lint-skill-frontmatter.sh` flipped: rejects the
    retired `tools:` top-level key, validates the `allowed-tools:` key
    (canonical field).
  - Parity bats suites (44 files), shell smoke scripts (10 files), and
    `_reference-frontmatter.md` docs (10 files) reverted to reference the
    restored `allowed-tools:` field.
  - New regression test covering round-trip behavior of the revert script.

#### Added

- `docs/INDEX.md` — single discovery entry point for GAIA artifact directories.
  - `gaia-public/docs/INDEX.md` — new top-level index describing the three
    GAIA artifact directories (`planning-artifacts/`,
    `implementation-artifacts/`, `test-artifacts/`) with role descriptions
    and typical contents for each. Clarifies that these directories live
    under each GAIA project's own `docs/` tree (not vendored into the
    marketplace repo).
  - `gaia-public/README.md` — added a Documentation section linking to
    `docs/INDEX.md`.
  - `gaia-public/tests/atdd/e28-s171-docs-index-entry-point.bats` — ATDD
    coverage: ten assertions covering file existence, per-directory link
    presence, per-directory role-description prose, README link-back,
    top-level heading, non-trivial length.
- Manual integration-test plan for `/gaia-migrate` edge cases — the four edge
  cases that are not bats-testable without significant environmental scaffolding
  (tmpfs size caps, corrupt-byte fixtures, sidecar schema drift fixtures,
  signal-interrupt timing).
  - Test plan document: `docs/test-artifacts/gaia-migrate-edge-cases-test-plan.md`
    (project-root artifact; not in this repo). Nine sections: executive
    summary, prerequisites (fixture + tooling), four scenarios (one per
    edge case) with environment setup / reproduction steps / expected
    behavior / pass-fail criteria / teardown, reporting, traceability.
  - `gaia-public/plugins/gaia/skills/gaia-migrate/SKILL.md` — added a
    cross-reference to the test plan under the References section so the
    skill points users at the plan for advanced (manual) edge-case
    verification.
  - Observed-baseline recording: the current `gaia-migrate.sh` implementation
    does not detect sidecar schema drift and does not install a SIGINT trap
    handler. Both gaps are logged as tech-debt / low-severity follow-ups for
    future stories. Backup-before-migration ordering preserves v1 state through
    the interrupt window.

### Sprint 23 (GAIA Native Conversion Program — cleanup and migration close)

#### Added

- `/gaia-migrate` skill — automate v1 → v2 upgrade.
  - `gaia-public/plugins/gaia/skills/gaia-migrate/SKILL.md` — user-facing
    flow (frontmatter `name: gaia-migrate` + description + `when_to_use`),
    confirms intent, runs dry-run first, surfaces SUCCESS/FAILED banner,
    cross-references the migration guide as the authoritative manual-steps
    source.
  - `gaia-public/plugins/gaia/scripts/gaia-migrate.sh` — backing script
    (scripts-over-LLM pattern). Modes: `apply`, `dry-run`. Central
    `_safe_write()` helper gates every cp/mv/rm/mkdir behind the dry-run
    flag — single safety mechanism for dry-run idempotency and accidental-write
    protection. Pipeline: detect → backup → 3 migration subtasks (templates,
    sidecars, config-split) → validate → SUCCESS/FAILED summary with restore
    command.
  - Backup is always created BEFORE any migration write. Timestamped at
    `{project-root}/.gaia-migrate-backup/{YYYY-MM-DD-HHMMSS}/` with
    `backup-manifest.yaml` containing sha256 per file.
  - Config split implements the local/shared partition: 17 local keys stay in
    `_gaia/_config/global.yaml`, 6 shared keys move to
    `{project-root}/config/project-config.yaml`.
  - Sidecar migration is verify-only — v1 and v2 layouts match under the
    current schema set.
  - Validation checks plugin discoverability, YAML parse, and structural keys.
    `/gaia-help` smoke-test deferred to manual follow-up (can't invoke from
    script context).
  - 24 bats tests cover SKILL.md frontmatter (4), backup-before-write (4),
    3 migration steps + partition (5), validation banners (2), dry-run +
    idempotency (3), edge cases (4), arg parsing (2). v1 fixture tree at
    `plugins/gaia/test/scripts/fixtures/v1-install/` (9 files).
  - `dead-reference-scan.sh` allowlist extended for the new skill, script,
    bats file, and fixture tree (all intentionally reference v1 retired paths
    for detection / migration purposes).
  - `gaia-public/docs/migration-guide-v2.md` extended with §10 "Automated
    migration via /gaia-migrate" cross-referencing the skill and listing
    equivalence between manual sections and automated steps.

- v1 → v2 migration guide. Expanded the stub at
  `gaia-public/docs/migration-guide-v2.md` to a full 9-section guide covering:
  Prerequisites (with `/plugin marketplace list` gate), Backup (with checksums),
  Install (with two-track procedure for `project_path: "."` vs subdirectory),
  Migrate Templates (byte-identical preservation via `diff -r`), Migrate Memory
  (sidecar checksum verification), Update CLAUDE.md (replaces ~227-line v1 with
  the slim 30-line v2), Verify (preserves the "Legacy engine cleanup" subsection),
  Rollback (STOP-first with idempotent restore commands), Reviewer Orientation
  appendix (5-minute conceptual overview + links for non-program reviewers).
  Global step IDs (S1.1, S2.3, etc.) for support-conversation reference.
  Pointer at `docs/migration/migration-guide-v2.md` (project-root convention).
  Backed by 19 bats tests covering section presence, two-track procedure,
  reviewer-orientation references, and the preserved cleanup subsection.

- CLAUDE.md slim rewrite. Shipped the slim `gaia-public/CLAUDE.md` (30 lines)
  containing only environment configuration, how-to-start pointers, and hard
  rules. The project-root `CLAUDE.md` is synced byte-identical from the
  `gaia-public/` copy.
  - Dropped content (moved to SKILL.md): workflow-engine narrative,
    step-execution rules, config-resolution chain, checkpoint discipline,
    context budget, quality-gate procedures, sprint-status write-safety, sprint
    state machine table, review-gate vocabulary, naming conventions,
    developer-agent-system narrative, memory-hygiene narrative, npm-publishing
    procedure, version-bumping procedure.
  - Kept content: title/version heading (`# GAIA Framework v1.127.2-rc.1`),
    environment section, hard rules (7 bullets covering secrets, feature
    branches, no-AI-attribution, version-bump discipline, dev-story PR gate,
    directory identity, commands retirement, sprint-status write safety).
  - New bats test (13 tests) asserts line count ∈ [30, 50], version-heading
    regex, section presence (Environment / How to Start / Hard Rules), and
    content-exclusion grep for every removed section header.

- Workflow-artifact retirement — verify + scanner coverage. The product-source
  `gaia-public/plugins/gaia/` tree was already clean at story-start (0
  `workflow.yaml` / `instructions.xml` / `checklist.md` files). Runtime
  `_gaia/*/workflows/` (423 files) is out of scope and cleaned up by
  `gaia-cleanup-legacy-engine.sh`.

  The active work concentrated on reference cleanup:

  - `plugins/gaia/scripts/dead-reference-scan.sh` — PATTERN extended with
    3 new tightened-word-boundary regexes (`(^|[^-a-z])workflow\.yaml\b`,
    `(^|[^-a-z])instructions\.xml\b`, `(^|[^-a-z])checklist\.md\b`). The
    leading character class prevents false-positives inside compound filenames
    like `deployment-checklist.md` and `my-workflow.yaml`.
  - A new `is_shell_variable_context()` helper in the same scanner filters
    shell-variable forms (`$workflow.yaml`, `${name}.yaml`,
    `$workflow.yaml.lock`) so bash scripts like `checkpoint.sh` that use
    variable interpolation producing runtime filenames are not falsely flagged.
  - `is_allowlisted()` extended with an enumerated 41-entry block covering
    every SKILL.md and skill-companion script that cites the retired filenames
    as parity references. These citations are historical documentation, not
    active loads.
  - 9 new bats tests covering the extended PATTERN + negative-filter: 5
    positive (backtick-prose, path-form, parenthesized, colon-prefixed,
    bare-word), 3 negative (shell-variable forms correctly filtered), 1
    allowlist (docs/ reference).

  No new CI workflow; `adr-048-guard.yml` already runs `dead-reference-scan.sh`
  unconditionally, so the PATTERN extension is picked up automatically on every
  future PR.

- Slash-command retirement — verify + regression guard. The converted plugin's
  `plugins/gaia/commands/` directory was already empty at story-start
  (skill-based invocation via `plugins/gaia/skills/{name}/SKILL.md` is the
  sole user-facing surface). This PR ships the regression prevention:
  - `plugins/gaia/scripts/commands-guard.sh` — narrow-scope directory guard;
    exits 1 if any `gaia-*.md` file reappears under `plugins/gaia/commands/`,
    exits 0 when the directory is absent or empty. Shellcheck-clean.
  - `.github/workflows/adr-048-guard.yml` — extended with an **unconditional**
    commands-guard step (permanent, not closing-only) that runs on every PR to
    staging or main.
  - `plugins/gaia/scripts/dead-reference-scan.sh` — PATTERN extended with two
    file-path regexes (`.claude/commands/gaia-*.md` and
    `plugins/gaia/commands/gaia-*.md`) so the canonical active-code scanner
    also catches stale file-path references. The invocation form `/gaia-foo`
    used in skill prose is deliberately excluded by anchoring on the `.md`
    extension — slash-command mentions in documentation and skill bodies
    continue to resolve correctly.
  - 9 bats tests covering absent directory, empty directory, non-gaia file,
    single regression, mixed tree, multiple regressions, missing arg,
    non-existent project-root.
  - 4 new dead-reference-scan bats tests for the extended PATTERN (file-path
    detection, invocation-form negative, docs allowlist).

- Program-closing tooling for the legacy engine deletion. Ships three new
  foundation scripts under `plugins/gaia/scripts/`:
  - `verify-cluster-gates.sh` — pre-start verifier that reads all cluster-gate
    story files and confirms each is `status: done` with all 6 Review Gate rows
    `PASSED`. Exit 0 when the gate is open, 1 on any block, 2 on parse error.
    Used by both the migration CLI and the new CI guard.
  - `dead-reference-scan.sh` — grep-based active-code scanner that fails the
    build when any `plugins/gaia/**` skill, script, agent, or CI workflow
    references retired legacy-engine paths (workflow.xml, core/protocols/,
    .resolved/, workflow-manifest.csv, task-manifest.csv, skill-manifest.csv,
    lifecycle-sequence.yaml). Allowlist preserves documentation, CHANGELOG,
    migration guide, parity-guard bats, negated mandates, and the tooling
    itself.
  - `gaia-cleanup-legacy-engine.sh` — idempotent migration CLI that removes
    the retired engine, protocols, four `_config/` manifests, five module
    configs, and every nested `.resolved/` from the local `_gaia/` runtime.
    Pre-flight guards cover clean-working-tree, in-flight legacy checkpoints,
    and program-gate status. Flags `--dry-run`, `--force-dirty`,
    `--project-root`. **NOT invoked by this PR — shipped for end-user cutover
    after installing the native plugin.**
- New CI guard at `.github/workflows/adr-048-guard.yml`. Rejects PRs to
  `staging` or `main` that introduce active-code references to retired engine
  paths unless the `program-closing` label is set AND all program-gate stories are
  `done`+`PASSED`. Flag alone is insufficient — the guard re-verifies the
  gate checklist before allowing the merge.
- Bats-core test suite (5 files, 38 tests, 50 fixture files) covering every
  acceptance criterion and edge case: happy path, idempotency, dirty tree,
  locked path, in-flight checkpoint, nested `.resolved/` at depth 5, dead-ref
  scan active vs allowlisted, `next-step.sh` fallback, `gaia-help` fallback
  contract.
- Migration guide stub at `docs/migration-guide-v2.md` with only the "Legacy
  engine cleanup (manual cutover)" section populated under §Verify. A follow-on
  story fills the remaining sections around this anchor.

#### Changed

- `plugins/gaia/scripts/next-step.sh` — added graceful-missing-file fallback:
  when `lifecycle-sequence.yaml` or `workflow-manifest.csv` are absent (expected
  state post-cutover), prints "legacy manifests not available under native plugin
  — nothing to suggest" and exits 0 instead of the legacy exit-2 hard-fail.
  Strict-mode preserved via `GAIA_NEXT_STEP_STRICT=1` for backward compatibility.
- `plugins/gaia/skills/gaia-validate-framework/SKILL.md` — rewrote Step 5
  (Manifest Integrity) and Step 6 (Config Resolution) to only verify survivors
  (`agent-manifest.csv`, `global.yaml`). The three retired manifests and the
  `.resolved/` pre-compile chain are explicitly noted as removed.
- `plugins/gaia/skills/gaia-code-review-standards/SKILL.md` — rewrote the
  Enforcement Mechanism section to reference the native replacement
  `plugins/gaia/scripts/review-gate.sh` instead of the retired
  `_gaia/core/protocols/review-gate-check.xml`.
- `plugins/gaia/skills/gaia-bridge-{toggle,enable,disable}/SKILL.md` — removed
  all references to the retired `/gaia-build-configs` command and the
  `.resolved/` pre-compile step. Updated descriptions (visible in Claude's
  skill-discovery UI) and bodies to reflect that the flag flip takes effect
  immediately under the native plugin.

#### Removed

- Nothing was deleted from the repository by this PR. The deletion script
  targets are the local `_gaia/` runtime instance, which is not git-tracked.
  Actual deletion happens at end-user cutover after installing the native
  plugin — see the "Legacy engine cleanup" section in
  `docs/migration-guide-v2.md`.

---

### Sprint 19 (GAIA Native Conversion Program)

#### Added

- End-to-end parity bug-fix buffer (zero-work close). Added
  `docs/test-artifacts/cluster-19/bug-fix-triage.md`,
  `docs/test-artifacts/cluster-19/bug-fix-revalidation.md`, and
  `docs/test-artifacts/cluster-19/bug-fix-rollup.md` documenting the buffer
  outcome: the triage pass scanned every defect surface and logged **0
  bug-type defects**. The two non-bug findings (documentation drift in
  `architecture.md` and a forward-looking `/gaia-resume` skill gap) are
  explicitly deferred to backlog with rationale. The full parity harness reads
  20/20 PASS across every owned row. `v-parity-baseline` tag is unchanged.
  **Bug-fix buffer: 0 defects processed, 0 fixed, 2 non-bug findings deferred;
  parity verdict: PASS.**

- Token-reduction coverage. Added the measurement driver at
  `plugins/gaia/test/scripts/token-reduction/` with a pinned surrogate
  tokenizer (`tokenize.mjs`, `tokenizer.version` `sha256:3c0c1f82…`), the 5
  immutable fixture driver inputs under
  `plugins/gaia/test/fixtures/parity-baseline/token-budget/{dev-story,create-prd,
  code-review,sprint-planning,brownfield-onboarding}/driver-input.txt`, and a
  13-case structural contract. Raw captures (baseline prompt, native prompt,
  baseline count, native count, determinism re-run count) are published under
  `docs/test-artifacts/cluster-19/token-budget/{workflow}/` for all 5
  workflows. Methodology and results documents cover tokenizer, scope,
  determinism, baseline-vs-native harness, and workflow selection. First run:
  dev-story 50.0%, create-prd 40.0%, code-review 44.0%, sprint-planning 45.0%,
  brownfield-onboarding 50.0% — every per-workflow row PASS on the 40% hard
  gate; aggregate 45.8% is below the 55% stretch and recorded as a
  non-blocking warning; determinism re-run is byte-identical across all 5
  workflows.

- Quality-gate-enforcement parity test. Added
  `tests/cluster-19-e2e/quality-gate-enforcement.bats` (12 bats cases covering
  all 5 enforced testing-integration gates: `create-epics-stories.test-plan`,
  `implementation-readiness.traceability-matrix` + `.ci-setup` across 3
  variants, `dev-story.atdd` for high-risk stories plus a low-risk negative
  control, `deployment-checklist` across 4 variants, and
  `brownfield-onboarding.nfr-assessment` + `.performance-test-plan`
  post-complete). Added 11 synthesized fixture files under
  `plugins/gaia/test/fixtures/cluster-19/quality-gate-enforcement/` (6
  sub-variant trees, all registered with sha256 in `fixture-manifest.yaml`) and
  the parity oracle at
  `plugins/gaia/test/fixtures/parity-baseline/traces/quality-gates.jsonl`.
  First clean run recorded in
  `docs/test-artifacts/cluster-19/quality-gate-enforcement-results.md` with all
  12 per-variant verdicts PASS and a timestamp- + error_message-projected parity
  diff = 0.

- Sprint-state-machine parity test. Added
  `tests/cluster-19-e2e/sprint-state-machine.bats` (9 bats cases covering all 7
  canonical states, every documented valid transition including the blocked
  branch and the `review → in-progress` rollback, and 5 canonical invalid
  transitions that must be rejected). Added the canonical exercise fixture under
  `plugins/gaia/test/fixtures/cluster-19/sprint-state-machine/seed/` (story +
  seed `sprint-status.yaml` + seed `story-index.yaml`, all registered with
  sha256 in `fixture-manifest.yaml`) and the parity oracle at
  `plugins/gaia/test/fixtures/parity-baseline/traces/sprint-state-machine.jsonl`.
  First clean run recorded in
  `docs/test-artifacts/cluster-19/sprint-state-machine-results.md` with all 14
  per-transition verdicts PASS and timestamp-projected parity diff = 0.

- Full-lifecycle test runner. Added
  `plugins/gaia/test/runners/full-lifecycle.sh` — a script-driven runner that
  drives the 10 canonical lifecycle stages (brainstorm → product-brief → PRD →
  UX → architecture → epics-stories → sprint-plan → dev-story → all-reviews →
  deploy-checklist) against the integration fixture at
  `plugins/gaia/test/fixtures/cluster-19/`. The runner produces per-stage
  artifacts, parity diff metadata under `runs/{run-id}/parity/`, and a dated
  evidence artifact with a schema of run metadata + stages table with
  `stage | skill | exit | artifact_path | sha256 | parity_verdict` + summary +
  regressions. Non-tolerated parity deltas append to a defects file and
  transition the story back to `in-progress`. Memory isolation is enforced via
  `GAIA_MEMORY_ROOT`; run-dir collision is guarded; a secret-leak guard runs
  pre-write against the results artifact. ATDD exercises all acceptance criteria
  including the `--seed-regression ordering` path that drives the
  defect-logging branch. First clean full-lifecycle run recorded 2026-04-17.

- Authored the integrated end-to-end test plan at
  `docs/test-artifacts/cluster-19-e2e-test-plan.md`. Defines the greenfield
  TypeScript/pnpm test project specification, the 7-category test matrix (full
  lifecycle, review gate, sprint state machine, checkpoint resume, quality
  gates, enterprise plugin, token measurement with 40–55% reduction target),
  binary pass/fail criteria with evidence artifacts and escalation rules per
  category, the full fixture inventory with sha256 immutability guarantees, and
  the review/approval workflow for gating. Scaffolded the fixture directory at
  `gaia-public/plugins/gaia/test/fixtures/cluster-19/` with a
  `fixture-manifest.yaml` stub listing every required fixture.

- Config-split test gate. Added `scripts/test-config-split.sh`, a
  shellcheck-clean, idempotent wrapper that drives
  `plugins/gaia/scripts/resolve-config.sh` across four project-structure
  fixtures (`root-project`, `subdir-project`, `no-shared-config`, live repo)
  plus an overlap-precedence fixture and a missing-key behavior check, then
  writes an authoritative test report to
  `docs/migration/config-split-test-report.md`. 37 / 37 assertions pass on the
  current resolver. Non-zero exit on any fixture failure so CI can gate.

- Migrated every SKILL.md that previously read `global.yaml` or
  `config/project-config.yaml` directly to use the canonical
  `!scripts/resolve-config.sh {key}` invocation. Migrated skills:
  `gaia-sprint-plan` (sizing_map), `gaia-rollback-plan` (full config),
  `gaia-deploy-checklist` (ci_cd.promotion_chain), `gaia-val-validate-plan`
  (framework_version), `gaia-validation-patterns` (project_path doc reference).
  Config-editor skills (`gaia-bridge-toggle`, `gaia-bridge-enable`,
  `gaia-bridge-disable`, `gaia-ci-setup`, `gaia-ci-edit`) and the meta-validator
  (`gaia-validate-framework`) are allowlisted because they act ON the file
  rather than READ from it. Added two helper scripts:
  `plugins/gaia/scripts/audit-skill-config-reads.sh` (rerunnable audit) and
  `plugins/gaia/scripts/verify-no-direct-config-reads.sh` (CI invariant guard).
  Audit artifact checked in at `docs/migration/config-split-skill-audit.md`;
  skill migration section added to `docs/migration/config-split.md`. Zero
  behavioral drift — the resolver returns the same values the direct reads
  produced because the split preserves key names 1:1.

- Added `plugins/gaia/scripts/migrate-config-split.sh`, a one-shot POSIX
  bash + `yq` helper that splits an existing `_gaia/_config/global.yaml` into
  the two-file layout (`config/project-config.yaml` for team-shared fields + a
  rewritten machine-local `global.yaml`). Ships with backup-before-write
  (`.bak.YYYYMMDD-HHMMSS`), refusal on pre-existing shared file unless
  `--force`, `--dry-run` plan preview, and round-trip equivalence verification
  via `resolve-config.sh`. 14 bats tests across 6 fixtures (mixed / local-only
  / shared-only inputs, missing-yq guard, overwrite refusal, round-trip). See
  `docs/migration/config-split.md` for operator instructions and the rollback
  procedure.

#### Changed

- `resolve-config.sh` now implements the two-file config split. The resolver
  reads the team-shared `config/project-config.yaml` first as a base layer,
  then overlays the machine-local `global.yaml` (via `--local <path>`), and
  finally applies `GAIA_*` environment overrides — final precedence is
  `env > local > shared`. Missing local or shared files degrade gracefully: the
  pre-split single-file invocation pattern is preserved via the `--config
  <path>` alias (equivalent to `--shared`) with an empty local layer.
  Required-field validation and the `project_path` traversal guard now run on
  the post-merge map, so security checks apply identically regardless of which
  layer contributed the value. Flattened-key merge (e.g.,
  `val_integration.template_output_review`) uses last-writer-wins at the
  dotted-key level. Smoke harness extended with eight new test cases and two
  edge-case tests covering disjoint-key merges, overlapping-key overrides,
  local-only and shared-only fallbacks, env-wins precedence, malformed-YAML
  file naming, and shared-sourced traversal rejection.
  `scripts/tests/smoke-resolve-config.sh` now runs 24 assertions, all green.

#### Documentation

- Flipped orchestrator `project_path` from `Gaia-framework` to `gaia-public`.
  The flip was verified against the running `_gaia/_config/global.yaml`, stale
  resolved-config entries were regenerated, and a sample workflow resolution
  confirmed `{project-path}` now maps to `{project-root}/gaia-public`. Sprint
  19 is now fully anchored on the `gaia-public` repo as the canonical GAIA
  product source.

- Fix architecture version drift. Realigned the downstream story copy to
  reference `Architecture v1.20.0`, matching the authoritative on-disk
  frontmatter in `docs/planning-artifacts/architecture.md`. Resolution
  direction: revert the story copy — a version bump was rejected because no
  real change justified it. This change is framework-internal (no public
  marketplace impact) but is logged here for sprint traceability.

- Documented empirical Claude Code plugin component discovery rules in README —
  eight scanned subdirectories, strict lowercase casing, frontmatter
  requirements, kebab-case conventions, and seven observed edge cases.

- Clarified in README that private marketplace authentication uses existing
  `gh auth` credentials — no Claude Code-specific auth layer is needed or
  planned.

- Documented `/reload-plugins` requirement and marketplace cache recovery steps
  in README.

#### Features

- Added `plugins/gaia/scripts/plugin-cache-recovery.sh` — guarded alternative
  to raw `rm -rf` of polluted marketplace cache entries. Validates slug,
  classifies cache state (absent / healthy / polluted), and refuses to remove a
  healthy clone without `--force`.

#### Foundation scripts (plugins/gaia/scripts/)

- `resolve-config.sh` — deterministic config resolution replacing LLM-driven
  inheritance chains.
- `checkpoint.sh` — atomic checkpoint writer with sha256 manifest.
- `lifecycle-event.sh` — lifecycle event emitter.
- `memory-loader.sh` — tier-aware agent sidecar loader.
- `review-gate.sh` — canonical gate status reader/writer.
- `validate-gate.sh` — composite gate validator.
- `template-header.sh`, `next-step.sh`, `init-project.sh` — scaffold helpers.
- `project-config.yaml` schema published under `plugins/gaia/config/`.
- Subagent frontmatter schema enforced in `plugins/gaia/agents/`.

---

*Entries older than sprint 19 are not yet backfilled.*
