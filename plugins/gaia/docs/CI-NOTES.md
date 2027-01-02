# CI Notes — bats Sharding and Wall-Clock Budget

> **Why this file exists.** The `bats-tests` gate in `plugin-ci.yml` is the
> framework's primary integration gate. The full suite (~18000 tests across
> ~890 top-level .bats files) is split into 7 parallel shards to keep
> CI wall-clock under 12 minutes per shard. This runbook tells contributors
> how the sharding works, how to add new tests, and when to rebalance.

## PR-vs-promotion split

Feature-to-staging PRs gate on **plugin-ci.yml** only: the 7 bats shards
(covering every top-level .bats file), the `bats-tests` rollup gate
(public-function coverage check, plugin validate, plugin mod tests), the
skills-bats-tests job, the component-subdir-tests job, and the various
lints. This keeps the critical-path wall clock around **15 minutes**.

The `selective-tests.yml` workflow still runs on feature PRs, but its
`test (gaia-core)` job detects that it is not a promotion and emits a
skip message instead of running the full suite — the shards already
provide identical top-level-file coverage.

Staging-to-main **promotion PRs** additionally run the full core suite
with the public-function coverage gate via `selective-tests.yml`. The
promotion detection mechanism (`is_promotion` plan-job output, derived
from the promotion-chain config) triggers the full suite. Expected
wall clock: **15 min (plugin-ci) + full suite** (varies with runner
core count; `BATS_JOBS` defaults to `nproc`, capped at 8).

A `workflow_dispatch` trigger on `selective-tests.yml` with
`force_full_suite=true` simulates a promotion run for measurement on
any branch.

## Shard-level retry

Each bats shard wraps its `bats` invocation with
`.github/scripts/bats-shard-retry.sh`. When a shard fails, the script
identifies the failed test files from the JUnit XML and re-runs only
those once. A file that fails again still fails the shard. Every retry
is logged by test name in the job summary. The script never retries
when the failure is a signal kill (exit >= 128, indicating a timeout or
cancellation). The repeat writes its report into the subfolder `retry`, so
the recorded times are those of the first run, for every file of the shard.

A file that passes only in the second run leaves the shard green, but the run
shows a warning with the file, its first failed test and the error. Read it:
the fault is still there, often two tests that get in each other's way.

A file that broke off, because its process or one of its tests was killed,
leaves no failed test in the report. So after a red first run the script compares
the ended tests of every file with its plan (`bats --count`, about 10 seconds for
a shard), and does the same for the second run. If tests are missing, the shard
fails and an error names the file, also when all repeated files pass.

## Tests leave the checkout unchanged

A shard runs two test files at the same time in one checkout. A test that moves
a script away, even for some milliseconds, makes the other test fail. So
`.github/scripts/checkout-watch.py` watches the checkout through the kernel
while the tests run, and fails the shard when a file or folder is created,
written, moved or deleted or gets other rights, also when everything is put
back at once. The message names the path and the test files that ran then.

- A test that needs a changed or missing file works on a copy below
  `$BATS_TEST_TMPDIR`.
- Paths that may change stand in `.github/checkout-watch-allow.tsv`, each with
  its reason.
- To check a test file before a push (Linux):
  `.github/scripts/checkout-watch.py --allow .github/checkout-watch-allow.tsv . -- bats <file>`

For the promotion-time full-suite run via `selective-tests.yml`, the
coverage wrapper (`run-with-coverage.sh`) passes `--report-formatter
junit` to bats and hands the JUnit output directory to
`bats-shard-retry.sh`. The retry script parses `report.xml` to
identify which files failed and re-runs only those files once. A
quarantine list at `.gaia/flaky-tests.txt` marks stacks for retry
eligibility at the `run-with-retry.sh` level.

## TL;DR

- **Architecture:** 7 parallel shard jobs (`bats-shard-1` through
  `bats-shard-7`) feed into a `bats-tests` gate job that runs the
  static public-function coverage check and plugin validation.
- **Per-shard timeout:** 15 min (expected ~10 min, up to ~13 min on a slow runner).
- **Fast feedback:** `bats-fast-feedback` runs diff-selected tests and
  reports within minutes, independently of the full regression suite.
- **Superseded runs:** cancelled automatically via workflow `concurrency`.
- **Required check:** `bats-tests` (the gate job) is the branch-protection
  required status check.  It passes only when all 7 shards pass.
- **Escalation triggers:** see the bats-scaling ADR Appendix B.

## Shard architecture

The monolithic `bats-tests` job was replaced by a 7-shard matrix.  Each
shard runs on its own runner, so temp directories, fixtures, and state
files are inherently isolated (no shared `/tmp/gaia-*` paths).

### CI job names

| Job | Purpose | Timeout |
|-----|---------|---------|
| `bats-fast-feedback` | Diff-selected tests for early signal | 5 min |
| `bats-shard-1` .. `bats-shard-7` | Parallel regression shards | 15 min each |
| `bats-tests` | Gate: coverage check + plugin validate (needs all shards) | 10 min |

### The two tables

| File | Holds | Written by |
|------|-------|------------|
| `.github/bats-file-timing.tsv` | the measured time of every top-level `.bats` file: `file<TAB>wall_seconds`, first line `#file<TAB>wall_seconds` | `refresh-bats-file-timing.sh` |
| `.github/bats-shard-assignments.tsv` | the shard of every file: `shard<TAB>file<TAB>wall_seconds` | `rebalance-shards.sh` |

Times are whole seconds, at least 1, and the same in both tables.  The
quick job `bats-fast-feedback` reads the timing table too.

`validate-shard-assignments.sh` is the only reader of both tables; the other
scripts and the shard step call it.  A line is valid or the script stops and
names it.  In CI it fails when a file has no time or no shard, stands in two
shards or in one the workflow does not start, when a line belongs to no file,
or when the times differ.  It prints the commands that repair the tables.

Each shard starts its longest file first, whatever the order of the table.
A long file at the end would run alone and add its whole time to the shard.

### Adding a new .bats file

1. Create the file under `plugins/gaia/tests/`.
2. No CI run has measured it yet, so measure this one file, then spread:

   ```bash
   .github/scripts/refresh-bats-file-timing.sh --measure my-new-file.bats
   .github/scripts/rebalance-shards.sh
   ```

   A file that fails gets no time.  Instead of the second command you can add
   one line with the same time to the shard with the smallest sum by hand.
3. Register it in `plugins/gaia/tests/component-manifest.tsv` as usual.
4. Push.  The shard check fails if you forget step 2; the component-manifest
   drift guard fails if you forget step 3.

CI runners are often slower than a developer machine, up to about twice.  The
job summary of a shard therefore names every file that took more than 20
seconds and more than half as long again as its time in the table.  This is
only a notice.  Correct the time with the next refresh from a CI run.

After removing a file, run `refresh-bats-file-timing.sh --prune` and
`rebalance-shards.sh`.

### Bringing the times up to date

When one shard is much slower than the others, or the summaries name slower
files, take the times from complete runs of `plugin-ci.yml` and commit both
tables:

```bash
.github/scripts/refresh-bats-file-timing.sh <run-id> <run-id> <run-id>
.github/scripts/rebalance-shards.sh
```

Three runs are better than one: the script takes the middle time of each file,
so one slow runner does not decide.  A file without a result, because its shard
was cancelled, keeps its old time and is named.

After a merge conflict in the tables, take either side of the timing table,
measure the files the check names, and run `rebalance-shards.sh`.  Never
merge the shard table by hand.

The number of shards stands in the workflow (`matrix.shard`) and in
`rebalance-shards.sh` (`N_SHARDS`).  Change both; a test compares them.

**Measured 2027-01-01** (four runs with six shards, one with seven): all files
together take about 7470 s one after the other.  A shard job took 527 to 852 s
with six shards and 527 to 701 s with seven.  With seven shards each one holds
about 1067 s of test files.  Two files run at a time, so a job is expected to
take about 580 s, and about 755 s on a runner that is 30 % slower.

### macOS bash 3.2 coverage

The macOS bash 3.2 job is a separate dimension, not
a shard of the Linux suite.  It runs a curated subset of
bash-3.2-sensitive tests on a macOS runner with the system `/bin/bash`
3.2 and BSD tools.  It is orthogonal to the 7 Linux shards.

| Job | What it runs | Time limit |
|-----|--------------|------------|
| `macos-bash32-suites` (parts 1 to 3) | Every macOS test file except the race runs, each in exactly one part | 70 min each |
| `macos-bash32-race` (parts 1 and 2) | The mixed parallel race test, 25 runs in each part, 50 in total | 70 min each |
| `macos-bash32` | No tests. Successful only when all parts succeeded, or when the change is docs-only | 5 min |

- `macos-bash32` is a required check on `staging`.  Keep the name, and keep
  `if: always()`: GitHub counts a required job that was skipped as passed.
- `.github/scripts/macos-bash32-tests.txt` records every test file that must
  run there.  The table in `macos-bash32-suites` says how: seconds, `flock`
  word, test file, optional name filter.  `macos-bash32-part.sh` divides the
  table by the seconds; its header explains the columns.
- To add a file, add a line to the table and one to the list in the same pull
  request.  You do not choose a part.  For the seconds, take the local time
  times 3; each part ends with its measured seconds as lines for the table, so
  correct yours from the log of the first run.  A new file in the
  `scripts-lib` or `scripts-sprint` component needs only the line in the list.
- `macos-bash32-job.bats` fails and names the file when the two differ.  Run
  `.github/scripts/check-macos-bash32-tests.sh` for the same check, or add
  `--print` to see what the jobs run.  Run it again after merging `staging`.
- A part that needs more than 60 percent of its limit ends with a warning that
  names its three longest test files.  The warning does not change the result.
- When a part gets close to its time limit, add another one: change
  `part: [1, 2, 3]` in `macos-bash32-suites` to `part: [1, 2, 3, 4]`.  Do not raise
  the limit.

## How to add new bats fixtures

1. **Reuse `test_helper.bash`.** Source it from every new `.bats` file
   (`load 'test_helper.bash'`) and use `common_setup` / `common_teardown`.
   That alone saves 50–100 ms per test by avoiding redundant `mktemp`
   and `mkdir -p` calls. Most importantly, never `cd` into the working
   tree — write everything under `$BATS_TEST_TMPDIR`.
2. **Prefer pure-shell assertions over subprocess calls.** Each
   `bash -c` or `git` invocation costs 5–20 ms. A `@test` that runs 10
   of them costs you 100 ms; 50 such tests cost 5 s. Use bash builtins
   (`[[ ... ]]`, `printf`, parameter expansion) where possible.
3. **Avoid `apt-get` and other network calls inside `@test` blocks.**
   Anything network-touching belongs in the workflow's `Install <foo>`
   step or behind a `skip "not in CI"` guard.
4. **Don't `sleep`.** A `sleep 1` in 30 tests is 30 s of pure dead
   time. If you need to test timing-sensitive logic, mock the clock or
   use a much smaller increment (`sleep 0.05`).
5. **Co-locate cluster tests under `tests/cluster-N/`** when the test
   targets a specific skill cluster. The cluster-{4,5,6,7,8,9} jobs
   pick those up directly and run them in their own 5-minute budget,
   keeping the main `bats-tests` job lean.

## When to escalate

Open a follow-on story when **any** of these fire:

- Any shard consistently exceeds 10 minutes (66% of the 15-minute
  timeout). Bring the times up to date first; escalate if that does not help.
- The `bats-tests` critical path exceeds 12 minutes.

## Local repro

```bash
# Run a single shard locally:
SHARD=1
FILES=$(.github/scripts/validate-shard-assignments.sh --list "$SHARD" \
  | sed 's|^|plugins/gaia/tests/|')
bats --jobs 2 --no-parallelize-within-files $FILES

# Run the full suite with the coverage wrapper (same as pre-sharding):
bash plugins/gaia/tests/run-with-coverage.sh

# Run the public-function coverage check alone (static, no bats):
.github/scripts/check-public-function-coverage.sh .

# Validate shard assignments:
.github/scripts/validate-shard-assignments.sh .

# Show the spread for another number of shards without writing it:
.github/scripts/rebalance-shards.sh --shards 8 --dry-run
```

## Related artifacts

- The bats-scaling ADR memo under `.gaia/artifacts/planning-artifacts/`.
- `gaia-framework/.github/workflows/plugin-ci.yml` — the wired-in
  `bats-tests` job (lines around the "Run bats suite with coverage
  wrapper (budget-watched)" step).
- `plugins/gaia/scripts/bats-budget-watch.sh` — the wrapper script.
- `plugins/gaia/tests/e45-s6-bats-budget-watch.bats` — the unit /
  black-box suite for the wrapper.

## Cross-tree script-reference sweep linter

The plugin ships **two** bats trees, both exercised by CI:

- `tests/` (legacy) — cluster-4-e2e, cluster-5-parity,
  cluster-6-e2e, cluster-7-chain, cluster-8-sprint-cycle, and
  skills-bats-tests jobs.
- `plugins/gaia/tests/` (canonical, ~890 top-level .bats files) —
  `bats-shard-{1..7}` (sharded regression suite) and
  cluster-9-run-all-reviews.

The two trees are **disjoint** (zero filename or relative-path overlap),
hosting architecturally distinct surfaces (cluster parity / e2e vs
plugin-internal unit). Both are intentionally kept in place — the path
(a) consolidate vs (b) lint trade-off was weighed when the linter was added.

### Why the linter exists

When a script is deleted from `plugins/gaia/scripts/` or
`plugins/gaia/skills/*/scripts/`, an engineer can easily miss a stale
reference in the other tree. A prior finding surfaced this exact
gap: an update touched only `plugins/gaia/tests/` and missed two
references under `gaia-framework/tests/`. The sweep linter catches that
class of regression at PR time.

### What it checks

`plugins/gaia/scripts/lint-bats-script-refs.sh` walks every `.bats`
under `tests/` and `plugins/gaia/tests/`, extracts script references
matching `plugins/gaia/scripts/<name>.sh` and
`plugins/gaia/skills/<skill>/scripts/<name>.sh`, and verifies each one
resolves to an existing file at the repo root. Stale references print
one `STALE: <file>:<line> -> <path>` line to stdout and the linter
exits 1. The script:

- skips comment lines (`^\s*#...`).
- skips heredoc bodies (e.g., `cat > ... <<EOS ... EOS`) so fixture
  content embedded inside test setup does not produce false positives.
- skips matches preceded by `$VAR/` so shell-variable rooted paths
  (e.g., `$FIXTURE_ROOT/plugins/gaia/scripts/...`) do not register as
  canonical repo-root references.
- accepts `--ignore-pattern <regex>` (repeatable) for documented
  fixture cases that intentionally reference non-existent scripts.

### CI wiring

The `bats-script-refs-lint` job in `.github/workflows/plugin-ci.yml`
runs on every PR touching `plugins/gaia/**`. It is pure bash + awk
(no bats install, no apt install) and completes in well under a
second. Failure surfaces every stale reference at once so the author
can fix them all in one push.

### Local invocation

```bash
plugins/gaia/scripts/lint-bats-script-refs.sh --root .
# or with allowlist
plugins/gaia/scripts/lint-bats-script-refs.sh --root . \
  --ignore-pattern "intentional-fixture"
```

### Related artifacts

- `plugins/gaia/scripts/lint-bats-script-refs.sh` — the linter.
- `plugins/gaia/tests/lint-bats-script-refs.bats` — the bats suite.
- `gaia-framework/.github/workflows/plugin-ci.yml` — the
  `bats-script-refs-lint` job.

## Release pipeline — promote-PR merge strategy

The release workflow (`release.yml`) auto-opens a `release/vX.Y.Z` PR
when it detects a commit on `main` whose subject matches a Conventional
Commit type that classifies as `minor` or `major` (`feat:` or `fix:`).
Anything else — including `chore:`, `docs:`, and any non-conventional
subject — yields `bump_size=none` and **no release PR is opened**.

### Pitfall: squash-merging a `promote:` PR collapses the type

When a `staging → main` promote PR is squash-merged with title
`promote: staging → main (...) (#NNN)`, GitHub generates a single
commit whose subject is `promote: ...` and whose body is a bullet list
of the squashed `feat:` / `fix:` commits. The classifier reads only
the subject, sees `promote:` (not a recognized type), and skips. The
12 properly-typed `feat:` lines in the body are ignored.

### Two ways to avoid the trap

1. **Merge promote PRs with a default merge-commit, not squash.**
   `gh pr merge <pr> --merge` preserves the individual `feat:` /
   `fix:` commits — each contributes to the classifier range.

2. **If a squash already happened, push a follow-up `feat:` commit.**
   Either a no-op CHANGELOG note or a small doc touch with a
   `feat(scope): ...` subject will land on `main` via the standard
   promote flow and re-trigger the release workflow on next push.

### Related artifacts

- `.github/workflows/release.yml` — the workflow.
- `plugins/gaia/scripts/lib/resolve-release-anchor.sh` — BEFORE anchor
  resolution (most-recent `v*` tag).
- `plugins/gaia/scripts/classify-commits.js` — subject-line classifier.
