# Changelog

All notable changes to this project will be documented in this file.
The format is based on [Keep a Changelog](https:/keepachangelog.com/en/1.1.0).

## [Unreleased]

### Fixed

- (run-sprint) The parallel orchestrator no longer removes a worktree with new files in it when the git setting `status.showUntrackedFiles=no` hides them. When a run ends, its teammates are shut down also if a helper command fails on the way or `ps` is missing. A teammate is named in a message when its shutdown fails or when its record could not be written. A run that is stopped by Ctrl-C or `TERM` while a story is being worked on now ends with exit code 0, as it already did between stories; before, that was 1

## [1.232.2] — 2027-01-02

Known limits of this version: <https://gaiastudio-ai.github.io/gaia-framework/troubleshooting.html#known-limits>

### Changed

- (qa-tests, test-automate) A refused listed test now names the line of the story file it stands in and the form to write, so the author can find and correct it in one step. A test whose runner GAIA does not know is still refused without its line number, and so are some patterns; that message can show more of the line. A listed `.bats` file that is in the commit but missing on disk now stops the QA run instead of being left out

### Fixed

- (run-sprint) **A parallel run could delete your whole repository.** At its start, `/gaia-run-sprint` in parallel mode clears worktrees that an old version left on branches named `feat/<KEY>-slug`, with the word `slug` itself. It did not leave out the main repository. When that had no uncommitted changes and was on a branch with such a name, for example `feat/K1-slug`, it was deleted together with its `.git` folder, without a message; commits that were not pushed and ignored files were lost. Versions 1.222.0 to 1.232.1 are affected; up to 1.229.0 uncommitted changes were no protection, they were deleted too. A worktree on such a branch was also deleted when a person had locked it, when it held ignored files such as `.env`, or new files that `status.showUntrackedFiles=no` hides, and when git refused to remove it. After a story that failed to start, the same could happen to the worktree just made for it. Now only a linked worktree with nothing to lose is removed, and only by git. Everything else stays and is named with the reason (`event=worktree_preserved_...`)
- (review-security) Every scanner finding has its own entry in the findings register. Before, two findings of one rule in one scan shared an entry that named only the first place, and so did all findings of the dependency check: after that entry was resolved, the review could approve although nobody had looked at the other finding. An entry now names what the report of the scanner holds: file and line for semgrep, gitleaks and cppcheck; the lock file, the package and its version for osv-scanner; the file and the package for the dependency check. When a scanner says exactly the same twice in one scan, each has its own entry too, and the text gives the number from the second one on. That includes two files whose names the scanner writes in the same way: each finding has its entry, but both show the same name. In a git repository the same evidence again changes nothing, so a resolved finding keeps its reason. In a new commit or a new review round, a finding that is still there is open again, and normally also after a new scan of the same commit; when such a scan broke off, findings that were already resolved for this commit can stay resolved. The message gives the number of new entries and of those already there. After the update the evidence of an older version is not used again: the commit is scanned anew and each of its findings gets a new open entry; the old entries stay as they are. So after the update you are asked once more about findings that are still there, also about resolved ones. When a run was ended while it wrote the entries, the next call writes the missing ones. A path is no longer cut too far: gitleaks loses only the temporary folder of that scan and semgrep only the container folder, and the dependency check names the folder of a file. Known limit: the secret that gitleaks finds is never written, but a secret in a file name, or in a line of code that the message of a scanner quotes, does reach the register
- (scanner adapters) cppcheck runs again. It was started with an option that it does not know (`--`), so every scan failed. It gets only the C and C++ files of the change, now also `.c++`, `.C`, `.hh`, `.hxx`, `.ipp`, `.tpp`, `.txx` and endings in capitals such as `.CPP` and `.H`, so a README or a script in the same change gives no finding. A C or C++ file that cppcheck did not open makes the scan a failed one; the message names it, but not when cppcheck could open no file at all or may not read the file. Known limit: cppcheck reads a `.h` file as C, so a C++ header with that ending can give a false finding of high severity
- (scanner adapters) checkov is not supported in this version. A project that names it under `tools:` gets a failed scan, as before, when the change holds a `.tf`, `.yaml`, `.yml` or `.json` file, and the message now says why; without such a file checkov is not applicable. Take it out of `tools.<category>.provider` or name another scanner there
- (scanner adapters) A cppcheck report that is missing, not complete or cannot be read is a failed scan now, and a backslash in a message no longer loses the findings
- (review-security) A finding with a very long text no longer stops the review; its entry holds the beginning and the end of the text. A dependency finding is left out as a copy of an osv-scanner finding only when package and advisory are equal, and the version too when both name one
- (rubrics) The rubric loader no longer writes a temporary file into the plugin's own folder, so it also works when that folder is read-only.
- (review-security, doctor) The security review works with osv-scanner 2.x as well as with 1.7.4. Until now it stopped with 2.x as soon as there was a lock file to scan; 2.x is what `brew install osv-scanner` installs. The reason was that an option has another name there. Another major version is named and stops the review. 2.x is kept from sending package names to a second service (deps.dev), so packages that a `pom.xml` brings in are still not looked up. With 2.x a `go.mod` without dependencies counts as scanned with 0 packages, a filter file that 2.x read is always named, and a lookup that broke off makes the evidence incomplete. So does a package or a part of a file that 2.x passes over with only a message, when that message holds a word such as `skip`, `failed` or `invalid`; it is named. That includes a GitHub action or a Terraform module in a component list (SBOM). With 2.x a package without a fixed version does not stop the review: state, review packet and report name it as not looked up. The same goes for what 2.x passes over in a `pom.xml` (a dependency with a value from the parent), a `requirements.txt` (a line with a variable, an address or a folder) and a .NET project file (an entry whose name is a variable); a file with such entries is no longer called "scanned, 0 packages". A Go project that 2.x cannot load is scanned without call analysis, and the message says when a lock file was left out because it is a link or because of a `.gitignore` above the repository. Packages that a filter file took out of most lock files are named; of others, such as a `uv.lock` or `bun.lock`, only the filter file is. With both versions, a Composer name with a capital is looked up in small letters, a folder that an npm or pnpm project depends on is always named, and a lock file further down that is a link is looked up or named, in a project without git too. A link to nowhere that is the only lock file of a story stops the review and is named; until now the scan was skipped as "no known lock file found". The install hint for Linux names the address of version 2; the old one gave 1.9, which asks deps.dev for a `pom.xml`
- (config-brownfield) The text of `/gaia-config-brownfield` and the README of the tools image name all 15 tools of the image. The tool for Python component lists is called `cyclonedx-py` there

## [1.232.1] — 2027-01-02

Known limits of this version: <https://gaiastudio-ai.github.io/gaia-framework/troubleshooting.html#known-limits>

### Fixed

- (review-security) The scanner evidence now counts the packages of every lock file and compares them with the report of osv-scanner. Packages that are not in the report are looked up in a second scan. When some are still missing, or an entry of the file cannot be read, the evidence is incomplete and the message names the file, their number and up to three of them; this can stop a review that passed before. The packages of `requirements.txt` and `pom.xml` are not counted, and manifest, review packet and status say so; they also name packages that come from a folder, an address or a code repository, or that have no version in the file. The comparison is made for lock files as a package tool wrote them; it does not find a file that somebody changed to hide a package. The findings register names the lock file of each finding. Evidence of an older version is collected again. `scanner-evidence-status.sh` shows which passed security reviews have such evidence
- (review-security) The privacy check finds IP addresses, card numbers and, with the GDPR patterns, bank account numbers with every common `awk`. With mawk, the default on Debian and Ubuntu, IP addresses and most card numbers were missed and the check said `passed`. A number of 20 or more digits is no longer cut into card numbers, and a MAC address, also with a label in front, an EUI-64 or a fingerprint is no longer read as an IPv6 address
- (review-security, test-review) A privacy or flakiness check that could not run one of its rules is `errored` and names the rule, and the verdict is BLOCKED. Before, it said `passed`. The findings of the other rules are kept
- (review-security) A path that does not exist or cannot be read makes the privacy check `errored` and is named; the other files are still scanned. **For your own file lists:** leave out files that the change deletes. A call without any path is refused
- (review-security, test-review) A file that is removed, loses its read permission or changes during the scan makes the privacy or flakiness check `errored` and is named. Before, it was passed over and the check could say `passed`
- (review-security, test-review) A folder given as a link is scanned. A link in a folder that leads out of it or to nothing, a pipe with the name of a source file, and for the flakiness check a listed file that does not exist, are named by a finding `not-scanned`, which does not block. Before, they were passed over
- (review-security, test-review) A folder whose name begins with a minus sign is scanned like any other. Before, `find` read such a name as an option
- (review-security, test-review) Very long lines and long test blocks are scanned in seconds, not minutes
- (review-security) The page asks for single quotes around each path, so a file name cannot start a command, and it stops when the analysis document cannot be written. Before, the document of an earlier review could be used
- (test-review) A story key with more than the key in it, or a model name with a quote, is refused with a clear message. A mutation check that is set up and prints nothing is `errored`
- (review-security) The verdict now takes the privacy checks into account, also for a review without a story. Before, only the findings register was read, and an `errored` check stopped nothing
- (review-security) A declared compliance regime whose patterns were not used is named by the finding `regime-not-used` (medium, not blocking), so that the result does not look like a full check. That is the case for GDPR when only the project configuration declares it, and for a regime without a regime file. A configuration whose regimes cannot be read makes the check `errored`
- (test-review) The analysis document is always whole. A scanner that fails or gives no valid check becomes an `errored` check with its name; before, the review got no document at all. The command on the skill page now gives the file list as a file, which all four scanners can read
- (independence-check) A re-pointed directory link is now caught on every run, also when the cache is used. A damaged, truncated or half-written cache entry is re-read instead of trusted. The number of started programs no longer grows with the number of stories, also when they refer to keys that only an epic shard or a story file has, name folders, or name sections of the configuration file
- (independence-check, resolve-config) The overlap check of concurrent sprints takes less time. `resolve-config.sh` starts no program for a configuration section that the files do not have, and the check asks once for the place of the sprint files instead of once per sprint. Answers and messages are the same
- (independence-check) Two sprints that plan the same new file, written with the same path, are refused also when none of the planned files exists yet. Before, the check compared nothing in that case and said PASS. When an `awk` step that builds the lists of planned files fails, that is a refusal now, not an empty list
- (ci-setup) The rename of workflow files by `--regenerate` never writes over a file that exists. Before, `ci.yml` replaced an existing `user-ci.yml` or `gaia-ci.yml`, or the overlay files with your own jobs and steps, without a word, and the backup did not hold them. Now the file stays as it is, the message names both files before anything is renamed, and you choose another new name (`GAIA_MIGRATE_NEW_NAME_<file>`) or leave it. Names that differ only in capital and small letters count as taken, as do folders and links. Every run has a backup folder of its own, and a file without a checked backup, for example without `shasum`, is not renamed. Files that are in the way are not touched and not in the backup. A file that another program saves during the rename keeps its name and the new content, and after a rename to `gaia-*.yml` the message names the copy. The script now ends with 3 when a new name is taken and with 1 when a file could not be backed up or renamed; before, it ended with 0
- (ci-setup) Generating a pipeline no longer replaces files that are yours. Before, a project with two or more stacks lost its own `selective-tests.yml` and `gaia-release.yml` at every run, also a release command that you had put into the generated file, and changed scripts in `.gaia/ci-scripts/`; a changed placeholder `gaia-pre-merge.yml` was lost too. Now a file that GAIA did not write always stays. A generated file that differs stays and is named; after your yes the command replaces it with the new option `--replace <name>`, with a copy in `.gaia-backup/`. Links and folders stay. **After an update or a change of the configuration, generated workflows are therefore refreshed only when you agree**
- (ci-setup) `--regenerate` always makes a copy before it replaces a workflow file, also with the answer `f`. Two copies in one second no longer replace each other, a comment directly below the header counts as an edit, and the user-steps file is not written through a link. `--project-slice --out` and `gen-ci-config.sh --out` replace only an earlier slice, after a copy when it differs; for any other file they stop with exit 1
- (init) `/gaia-init` no longer replaces an existing `Jenkinsfile`, `.gitlab-ci.yml`, `.circleci/config.yml`, `azure-pipelines.yml`, `bitbucket-pipelines.yml` or `gaia-pre-merge.yml`. The file stays, and the message says what was not written and how to go on

## [1.232.0] — 2027-01-01

Known limits of this version: <https://gaiastudio-ai.github.io/gaia-framework/troubleshooting.html#known-limits>

### Added

- (qa-tests) The local test run of `/gaia-review-qa` runs the story's Go, vitest, jest and pytest tests by themselves, beside `.bats` files, with the runner that the owning stack or a test tier names. A tier with a whole-project command such as `pnpm test` no longer stops the review: the story's tests run in its place, and the evidence says so.
- (qa-tests, test-automate) pytest is a known runner, also for `/gaia-test-automate --check-merged`. Simple forms of the command are followed (`pytest`, `python3 -m pytest`, `.venv/bin/pytest`, with folders and `-c`); every other form is refused with a way out. pytest is not installed for you. The project's own call runs, with only the tests of the listed file, so pytest itself decides about settings and collected files.
- (qa-tests) pytest is asked about every other listed Python file, and what it collects runs. A name that can be a test (`tests.py`, `test.py`, `_test` or `.test` in the name, `_spec` or `.spec` at its end) needs its answer: without one the run stops (exit 3), also for a script such as `run_tests.py` and in a story with only `.bats` files. Name a pytest command that the check can use, or record UNVERIFIED. A file such as `check_login.py` then stops nothing; the evidence names it when its text defines tests.
- (qa-tests, test-automate) `app/test_*.py` is refused, and so are `app/test_*` and `app/test_login` when they stand for a test that did not run. Other patterns are refused beside Go, vitest, jest or pytest tests (`--check-merged` only names `app/*.py`), and named beside `.bats` files. A folder stops nothing. Some forms can stay silent although a test did not run, such as `app/test_[ab]` or `app/test_a:3`; the QA skill page lists them. List the test files themselves. The first path of a line of the File List is an entry; a missing file that only a remark behind it names is noted, not refused.
- (qa-tests, test-automate) A note says when `PYTEST_ADDOPTS` is set and not passed on, and the `--check-merged` report names tests that the settings of pytest leave out.
- (test-automate) `--check-merged` and `--check-worktree` now run Go, vitest and jest tests that a story's File List names, not only `.bats` files. The runner comes from the test command of the stack that owns the file, else from the first `test_execution` tier that names one; every runner gets its own suite in the evidence. Go files run from the folder of their own `go.mod` with the build tags they need. Evidence and report say for every listed file whether it was part of the run and how many tests were executed, and a file that was left out, or of which no test was executed, stops a PASSED. Nothing is downloaded. A listed test without a usable runner stops the check before anything runs and is named. The same now goes for a listed file that is named like a test but has no known runner, such as `login-test.ts`, also beside `.bats` files
- (test-automate) A vitest, jest or Go test that skips itself in the run stops a PASSED in `--check-merged`. A Go skip counts as intended only as the first statement of its test, without a condition; a vitest or jest skip only when it is written into the file. Tests left out by `.only` stop a PASSED too. The message shows the skip and the way out
- (test-automate) For vitest, jest and Go tests `--check-merged` follows only simple test commands: `cd`, vitest, jest, `go test` and package scripts, joined by `&&`. Any other command, option or variable in front of a call is refused before anything runs, and so are a step that can change the tested files, such as `cp` or `git`, and a `.npmrc` that sets `node-options`, `script-shell` or `workspaces`. No tier takes the place of a stack command that the check cannot follow; the message names the setting and never shows a value. The config is read with `yq` in every form YAML allows; when it, or one of its stacks, cannot be read, every such test is refused and the message names the stack. So is a file that belongs to more than one stack, depending on how its path is written. The config needs a tier for the place of the check, also when a stack names the test command; `placement: local` is enough. The messages say which lines are missing, how one `test_cmd` covers several packages, and to which stack setting the folder of an unowned file belongs. A `go test` command that does not run from the folder it starts in, a tier whose build tag steps in for the command of a stack, and a folder name without `/**` in the paths of a stack are named in the report. A file filter and the packages of `go test` must surely hold the listed file. A tier or stack that is passed over because it names no runner is named in the report. `nodeOptions` and `scriptShell` in a `pnpm-workspace.yaml` are refused for pnpm. `--config` and the build tags of `go test` are used. Options of `go test` such as `-race` and preparing steps such as `npm ci` or a `pretest` script are not run, and a note in the report names them
- (qa-tests, test-automate) Control characters in test names, skip texts and file names no longer reach terminal, report or evidence of the test check
- (reviews) `register-write.sh set-disposition --disposition resolved` now needs `--reason`: one line, at most 500 characters. A resolved finding no longer blocks, and until now the findings register did not say why. Without a reason the command is refused and the register stays as it is; the register keeps the reason with its date and gates, and `round-info` prints it. Registers of older versions stay readable. A project script that resolves findings must pass the option
- (review-security) New read-only command `scanner-evidence-status.sh`: for every story with a PASSED Security Review, or for one story, it prints what the scanner evidence proves: scanned, scanned without call analysis, skipped, turned off, failed scan or no evidence
- (test-automate, run-all-reviews) In projects that review before push, Test Automation can run a story's listed tests before merge, in a temporary clean copy of the story worktree's last commit (`--check-worktree`). Its evidence can back a PASSED Test Automation and Test Review row for that commit. Files that are not committed stop the check, and the copy is removed after a pass, a failure or an interrupt. Projects on the default order see no change
- (run-all-reviews) A selected gate in an open round can be turned into a carry with `register-write.sh carry-gate`, reusing an earlier round's report with an applicability rationale, without abandoning the round
- (ci-setup) New mode `--docs-only` for `/gaia-config-ci`, for a CI pipeline that you maintain by hand: it reads your workflow files and writes only `ci-setup.md`. The document lists the workflows with their triggers, the jobs, the secrets they use, and for each branch whether a job blocks a pull request. You give the required checks with `--required-checks`, and with `--required-workflow` and `--other-app-check` the workflows a rule requires as a whole and the checks of other apps. A job is called blocking or non-blocking only when that is certain, otherwise unknown with the reason. No workflow file is changed: a call that is not clear, or a target that is a link or leads into `.github/`, is refused before anything is written. A workflow file that cannot be read is named, and what may depend on it is unknown. A file of required checks holds one name per line; JSON objects, one per line, are taken as names and give wrong answers
- (qa-tests) record-ac-evidence.sh can now record a macOS CI run of a single .bats file (`--kind ci-bats-file`). The script reads the job log section whose group label is the full repository-relative path, parses its TAP output and records the pass, fail and skip counts. It refuses a file inside a component partition (no individual section), a section without an executed test, a failed test and a non-macOS runner
- (qa-tests) The coverage analyzer and collector accept `--stack` more than once, so a story with tests in several languages is checked in one run. Test files are discovered per stack, a file counts once, and one failed stack fails the whole check. The collector's `--print-stacks` mode reads the story's map and File List to infer which stacks are needed, and names files whose stack cannot be decided

### Changed

- (qa-tests) **A listed file that is clearly a test now stops the local QA run before it starts (exit 3) when it does not exist or no runner fits it.** Before, it was passed over, and the review could pass without it. Correct the path in the File List, or name a test command for the file in a stack.
- (qa-tests) A story that lists only sources also gets the Go, Python, TypeScript and JavaScript tests named like them, when each name exists once. When it does not, or no runner fits, the run stops (exit 3): list the tests in the File List.
- (qa-tests, test-automate) Listed Go, Python, TypeScript and JavaScript tests below a `fixtures`, `fixture` or `testdata` folder are not run, also by `--check-merged`; the run names them.
- (review-gate) `review-gate.sh` refuses a PASSED for QA Tests when a listed Go, vitest, jest or pytest file was not part of the run, had all its tests skipped, or skipped a test in the run, and when no test ran at all. A Go, vitest, jest or pytest file, or an entry such as `app/*.py` or `app/test_*`, that came into the File List after the run is refused by name: run the tests again. The gate can miss a folder, a test of another kind, or a file such as `check_login.py` that only imports its tests, when it came later. Evidence taken over from CI has only totals and is not asked per file.
- (qa-tests, test-automate) A listed shell file (`.sh`, `.bash`) of a test folder counts as a helper, also by `--check-merged`: a note names it.
- (qa-tests, test-automate, test-review) A PASSED verdict for QA Tests, Test Automation and Test Review is refused when a .bats file of the story's File List has no executed test in the execution evidence. Skipped tests are not counted as passed. The execution evidence must contain per-file entries and a code_tree field; evidence from an older version that has neither must be captured again before a PASSED can be recorded. A listed file that is not in the reviewed commit is let through only when the history of that commit proves its deletion; a path that is not found, lies outside the project or cannot be read is refused with the reason and what to do. Every File List line that mentions a .bats path counts, in any form. A bare file name in a remark is settled when exactly one listed path has this name and no other file of the repository could be meant; otherwise write the path from the project folder there, or remove the mention. The word .bats alone, or a pattern with * in a remark, is passed over with a notice; a pattern as the entry itself is refused. A story without a File List section is not checked, and the gate prints a notice. A file that only runs on macOS is accepted when a valid macOS CI record of the same repository covers it
- (qa-tests) A PASSED QA Tests needs execution evidence that names the reviewed commit in `head_sha`, as Test Automation and Test Review do already. **For stories under way:** evidence without it, or from an earlier commit, has to be captured again at the reviewed commit, with `--code-tree`; evidence built from CI results needs the field too. Rows that are recorded already stay as they are. Outside git nothing changes

### Fixed

- (test-automate) The run of an approved plan now reads the plan's test list and source list completely, on one line, over several lines or as a block list. Before, a list over several lines, a comment or a key without double quotes could drop entries without a message: the row said PASSED although a listed test never ran or a source file had changed. A path with a comma, bracket or brace is used as it is. When a list cannot be read completely, the run stops with `plan_unreadable` before anything is written. It also stops when the frontmatter holds a YAML alias, a merge key (`<<`), a written tag such as `!!null` or a key that is empty, a list or a map, because these could hide an entry. The run now needs `yq` (version 4) besides `jq`
- (test-automate) The run of an approved plan no longer passes over a list that stands behind a carriage return, U+0085, U+2028 or U+2029 in a comment at the start of the frontmatter. Before, such a source list was never compared, or a listed test never ran, and the row could say PASSED. The run now stops with `plan_unreadable` and the number of the line. It also stops when the plan does not begin with its `---` line or holds a byte order mark or a control character up to the end of the frontmatter. Messages about a tag no longer print control characters of the plan, U+0080 to U+009F are refused in paths, and a source file whose name begins with `-` is compared by its content
- (test-automate) The run of an approved plan also stops at DEL, at U+0080 to U+009F, at U+FFFE and U+FFFF, and at bytes that are no valid UTF-8, up to the end of the frontmatter. Before, one of these in front of a list or an entry could hide it, and the row could say PASSED. Only characters that YAML allows pass now; text in any language is fine. A tab in a key name or right beside it stops the run too
- (qa-tests, test-automate) At the time limit the test command is ended with all its child processes, also those that ignore the first signal. A `.bats` run that reaches its limit now always records exit code 124; before it was 143 on hosts with the `timeout` command
- (review-security) A folder whose lock file osv-scanner cannot read is no longer left out without a message. `uv.lock`, `bun.lock`, `Podfile.lock`, `Package.resolved` and similar files now make the scanner evidence incomplete, and the message names the file and the way out, for example an exported `requirements.txt` beside `uv.lock`. This can stop a review that passed before: a Flutter project with `ios/Podfile.lock` stops as soon as a story changes a file below `ios/`, and a Swift project stops with `Package.resolved` or `Podfile.lock`. For these no export is known that osv-scanner reads. `npm-shrinkwrap.json`, `gems.locked`, `requirements*.txt` and `*-requirements.txt` are now scanned
- (accessibility) A pa11y report counts only when each entry has the code, type and message that pa11y writes
- (findings-register) `resolve-severity` checks its rationale like the reason of a resolved finding: one line, at most 500 characters, not blank. Both now refuse hidden and control characters. A merge keeps the reasons and the history of the entry that goes away
- (qa-tests, test-automate) When the time limit was used up between two `.bats` files, `--check-merged` could report that the tests passed although the last file was never started. It now gives no evidence for a PASSED and names the limit, the setting and the files that were not started
- (qa-tests, test-automate) On a host without a `timeout` command, such as macOS, the time limit of a test tier now ends the tests. Before, only the outer shell ended, the tests kept running in the background and the evidence did not say that the time was up. The evidence now has `timeout: true` and exit code 124
- (qa-tests, test-automate) A .bats file without a test no longer counts as a failed test with bats 1.14 or later, which ends with an error for such a file. The gate still refuses the PASSED, and its message now names the file and the reason with every bats version
- (review-security, scanner adapters) A scanner that crashed or left no readable report is now an error, never a clean result. Exit 1 of osv-scanner and gitleaks means "found something" as well as "crashed", and exit 2 of pa11y was read the same way; semgrep, checkov and owasp-dependency-check passed when they ended with exit 0 and no report. All six now use one check: only a valid report counts. The evidence manifest records the tool's exit code and the end of its error output, and the HALT message shows them. Older evidence of a crashed scan is no longer reused or accepted in a review packet
- (review-security) osv-scanner now scans every folder of a story that has a lock file, not only the first one. The evidence names the lock files that were expected and those that were scanned, and a missing one makes it incomplete. This can stop a review that passed before, for example when one lock file cannot be read
- (review-security) When osv-scanner leaves no report, it is tried once more with `--no-call-analysis=all`. The evidence records the first failure, and the review packet, the report and each finding say that the code may never be called; severity and blocking do not change
- (review-security) Files and folders whose names hold accents or other non-ASCII letters are now scanned. Git wrote such names as number codes, so gitleaks and osv-scanner left the files out and the evidence was still called complete. A listed file that does not exist now stops the evidence run, before any scanner starts, and is named; this also covers a name with a quote, a backslash, a tab or a line break
- (review-security) osv-scanner also counts `gradle.lockfile`, `buildscript-gradle.lockfile`, `conan.lock`, `mix.lock`, `packages.lock.json`, `pdm.lock`, `pubspec.lock` and `renv.lock`. A story with only one of these was skipped before. This can stop or block a review that passed before
- (review-security) A result file that is damaged, belongs to another scanner or does not say passed no longer counts as a scan, for the status command, the review packet and a second run. A project's own adapter named after a shipped one must write that name into its result
- (review-security) Evidence is collected again when the configured scanners changed, and a result left by an earlier commit no longer counts for an adapter that writes none
- (review-security, scanner adapters) A valid scanner report over 128 KB is no longer lost on Linux. It was passed to jq as one argument, so osv-scanner, semgrep, gitleaks, checkov and pa11y ended with "Argument list too long" and the evidence said that the scanner had crashed. Reports, findings and long lists of files now go through files, also in the evidence manifest. In a story with thousands of changed places, findings on old lines are again left out of the register, and an advisory that osv-scanner already reported is again not repeated
- (review-security) `build.gradle` and `build.gradle.kts` now need a lock file of Gradle in the same folder. Before, any other lock file that osv-scanner reads stood in for them, so a Java service with a frontend in one folder counted as scanned although no Java package was checked. This can stop a review that passed before: Gradle with a frontend in one folder, and Maven beside Gradle. The way out is a `gradle.lockfile` (switch on dependency locking, then `gradle dependencies --write-locks`)
- (review-security) Evidence of an older version that does not say which lock files were scanned is collected again. A lock file that a `.gitignore` rule covers is named with the cause when osv-scanner finds nothing to scan. The error output of a scanner is shown without hidden characters
- (review-security) Only the JSON report of osv-scanner now shows which lock files were scanned. The report now names every package (option `--experimental-all-packages`), about 157 bytes more for each. A lock file without packages counts and is named "scanned, 0 packages"; before, a project with nothing else ended as a failed scan. An osv-scanner that does not know the option ends as a failed scan with the reason
- (review-security) The manifest, the review packet and the status command name findings that a filter file of the project took out: "N findings filtered by osv-scanner.toml"
- (review-security) A line of the change that starts with `++ b/` and a file name was read as the start of another file. Scanner findings on later lines of the same file then counted as old and did not reach the findings register. They are registered now
- (review-security, scanner adapters) The last line of a file list counts also without a line break at its end. owasp-dependency-check gets the full path of the folder: docker took a relative one for a volume and scanned nothing; a folder that does not exist is an error. A failed semgrep scan names the reason that only its report holds.
- (review-security, scanner adapters) A scanner report counts only when each of its entries has the fields that name a finding or a scanned file. Before, a report of another tool, or a list with an empty entry, could end as a clean scan
- (findings-register) A merge no longer ends a block. A finding raised with `resolve-severity --blocking true` lost it when it was merged into another one, or for its own gate when another gate rated it. The merged finding now blocks for the same gates, has the higher severity, and its reason names the finding that was merged in
- (findings-register) The reason of a resolved finding and the rationale of a new severity need at least one letter or digit, in any script. A rationale of signs that nobody sees was accepted before
- (ci-setup) The rename step of `/gaia-config-ci --regenerate` also offers workflow files whose name starts with a dot, such as `.ci.yml`, and names the workflow files that it does not rename. Before, both were left out without a word
- (review skills) A review skill started with several arguments, as /gaia-run-all-reviews does, now receives them and reads the right round number. The skills held an awk command with positional fields, which Claude Code replaces with the skill's arguments: the reviewer got no story key, and the report of a later round could overwrite the round 1 report. The round number now comes from the new `register-write.sh round-info --field round_ordinal`; a skill stops when there is no valid number, or when all rounds were abandoned and the report already exists. The same fault is fixed in /gaia-dev-story, /gaia-create-story and /gaia-ci-setup, and a test now checks every skill for it
- (review register) **Changed exit code:** `register-write.sh round-info` exits 1 only when no round is recorded. Every error, such as a bad argument or an unknown run id, now exits 2; these exited 1 before and could be taken for "no round"
- (test-automate) Phase 2 now records its Review Gate row through the review-gate helper instead of editing the story file directly with sed. The row write gets the same proof-of-execution, evidence-contract and reviewed-commit checks as every other gate. A PASSED row can only be backed by a committed test file without the generator line; generated and uncommitted files are refused. Every listed file is run, also when an earlier test reads its input, and a listed file without a test result refuses the PASSED and is named. The evidence of a refused run can no longer back a PASSED in a separate review-gate call
- (qa-tests, brownfield) The acceptance-criteria coverage analyzer no longer stops at random with "Interrupted system call" on a large test tree under macOS bash 3.2, which left an errored check that blocked the QA review. It now writes the list of test names to a file before sorting it, and stops with a clear message when that list cannot be written, sorted or fully read. The brownfield per-stack file lists are built the same way, and an incomplete list is removed instead of being left for the scanners
- (qa-tests) The acceptance-criteria coverage analyzer now stops with an error that names the test file when it cannot read it, for every stack. Before, it left out that file's tests without a message and reported their criteria as not met. A readable file without tests is still valid
- (qa-tests) The acceptance-criteria coverage analyzer now stops with an error that names the test file when that file holds a NUL byte, for every stack. Before, it could leave out some or all of the file's tests with exit code 0, so the check could pass on an incomplete list. A map entry that names such a file at a commit is refused with its own reason

## [1.231.0] — 2026-12-26

### Fixed

- (review) A review of a merged commit now diffs the commit against its first parent, so the review packet and scanner evidence are no longer empty.
- (review-gate) A passed Test Review uses the Test Automation evidence of the same commit, and the gate checks the head commit. Review reports of earlier rounds are kept, round-suffixed, instead of being overwritten.
- (qa-tests) The QA coverage analyzer can read a test-to-criterion map from the story folder, can name a test file from the integration branch, and counts a criterion verified by recorded evidence bound to a merged commit. The new record-guard-run.sh writes the recorded guard run that an integration-branch entry needs, and the new record-ac-evidence.sh writes the reproduction or CI-run evidence. The collector no longer crashes on large test trees and fails closed.
- (qa-runner) The QA and Test Automation runner no longer leaks the paths helper state into the spawned suite, so listed tests give the same result as a direct run.
- (dev-story) Commit titles keep a title word when cut, the cut is UTF-8 safe, and an unsupported or missing stack language is named on stderr.
- (guard) A new guard test fails when a change publishes internal story keys or requirement ids in scripts, pages or changelog entries.

## [1.230.0] — 2026-12-22

### Fixed

- (sprint-state) Concurrent sprints no longer lose updates: the lock wait is bounded and retries, the sprint-state writers, goal setters and layout migrations all take the sprint lock, and story-status transitions are locked.
- (git-push) git-push.sh retries a locked remote ref and classifies push failures, so a hook decline is not retried.
- (review-gate) Review gates record verdicts for fix/ branches and merged commits, a Test Automation PASSED is tied to the tested commit, and an empty test file is reported as no executed test on macOS.
- (orchestrator) The phase-parallel orchestrator exports its session directory and keeps pre-existing worktrees on admission failure; a sprint run with several stacks and no file marker stops with the dev-story message.
- (sprint-review) The sprint review runs the changed suites.

## [1.229.0] — 2026-12-16

### Fixed

- (dev-story) Activating the story sprint in concurrent mode now works, and finalize no longer fails when there is no remote; commit titles are cut on a word, not mid-word (#2652, #2657).
- (dev-story) dod-check.sh --help and unknown flags stop before any check runs; the PR-merge Definition of Done item is not applicable when there is no remote or promotion chain; the declared stack in project-config.yaml is honoured (#2655, #2657).
- (code-review) The File List check ignores status annotations after file names (#2654).
- (review) Scanner results are registered only for the lines a story changed; review verdicts are scoped per gate with the resolver authoritative (#2651, #2658).
- (review-test) The test review is invoked from the main turn only, with one reviewer (#2653).
- (test-automate) A pending test plan now says how to approve it, and stays UNVERIFIED until then (#2658).

## [1.228.0] — 2026-11-18

### Added

- (independence-check) The direct-overlap rule in independence-check.sh now de-duplicates paths before comparing them, so a file shared by stories inside one active sprint no longer blocks a concurrent sprint whose touch set does not include it, while genuine overlaps still fail with a single diagnostic naming both owners (#2493)
- (ci-wait) ci-wait.sh no longer reports passed while the latest run of any required check is still pending; it keeps polling until every required check's newest run has finished (#2474)
- (design-review) The design delta sync now skips fenced code blocks when it scans for sections and tables, and finds the target table without mistaking pipe-bearing bullets for table rows (#2466)
- (lifecycle-overrides) lifecycle-overrides.sh now opens its lock file descriptor in a way that works under bash 3.2, so recording a lifecycle bypass succeeds on macOS with or without flock (#2469)
- (design-record) Design records now accept an Artifact surface for the design-system project, gain a rebind verb with dry-run and execute modes, and require an explicit reason before a stale design returns to review (#2450)
- (triage-findings) extract-findings.sh now emits high and critical bug rows and documentation rows from story Findings tables, so the triage skill sees them (#2451)

### Fixed

- The ATDD readiness checks now find a story's ATDD file through the per-story resolver and exact file names only, so a sibling or longer story key can no longer satisfy the gate (#2473)
- (security-invariants) The PR-target check now finds the project config under .gaia/config, including from a worktree subdirectory, while still supporting the legacy config path (#2467)
- (review-gate) The review verdict resolver now fails closed when execution evidence is malformed or missing, treating only a true boolean as skipped and rejecting invalid entries with a diagnostic (#2449)

## [1.227.0] — 2026-11-14

### Added

- (dev-story) add opt-in pre-push review ordering (#2380)
- (qa) add CI JUnit ingestion (#2408)
- (ci) run full core suite at promotion only (#2406)
- (mutation) add Go mutation adapter (#2409). Generates mutants via go-mutesting with a capture hook that produces unified-diff patches. Runs covering Go tests with timeout enforcement and process-group isolation. Requires `go-mutesting` on PATH; when it is absent the adapter reports the missing tool and the gate is never `passed`. The shared contract harness picks up the adapter automatically.
- (mutation) add stack-neutral mutation runner and bash adapter (#2381). Opt-in via `test_execution.mutation_thresholds` in project config (P0..P3 integer thresholds, 0-100). `/gaia-test-automate --mutation` is the sole producer; QA and test-review consume the score but never generate mutants. The bash adapter runs tests under both bash 5 and macOS bash 3.2, with parallel execution and timeout enforcement. `/gaia-doctor` reports mutation-testing status and leftover temp directories. A run refuses to score when the covering tests are red on unmutated code. A run that cannot produce a score records `blocking_failure: runner_unavailable`. `execution-evidence.json` gains an optional `mutation_check`, which `verdict-resolver.sh` honours. Review gate telemetry for QA and test review carries the score. When the config key is absent, no behaviour changes on upgrade.
- (review) add deterministic secret-scrubbed review packet builder (#2401)
- (review) add regression-rule gate and seed library (#2400)
- (ci) expand bats-shard matrix to five shards (#2404)
- (security) add scanner-first evidence pipeline and close scanner gaps (#2393)
- (lint-pack) add deterministic lint runner for known bug types (#2372)

### Fixed

- (sprint-status) pin hotkey-9 band ordering for host 2.1.323+ (#2433)
- (dev-story) fix-forward for the opt-in pre-push review mode (#2419)
- (lock) shadow hard-link reap with inode-guarded delete (#2410)
- (action-items-write) replace fallback lock with shared helper (#2390)

## [1.226.0] — 2026-11-05

### Added

- (review) add heavy-reviewer counting semaphore (#2371). It caps concurrent test, mutation and property-test subprocesses system-wide (`review.max_concurrent_heavy_reviewers`, default 4). On upgrade the default takes effect immediately; no config change is required.
- (review) add fix-cycle cap with escalation and security carve-out (#2358)
- (dev-story) add preflight gate and post-ci smoke hook (#2362)
- (review) add per-story review telemetry (#2355)

### Fixed

- (release) harden per-sprint release against path traversal, stray staging, and crash recovery (#2373)
- (session-binding) harden binding read/write and sprint-close edge cases (#2360)
- (merge-ledger) add locking, atomic writes, input validation (#2359)

## [1.225.0] — 2026-11-01

### Added

- (release) add per-sprint release with cherry-pick flow (#2329)
- (merge) add merge ledger, ci-wait-ref, merge-tail, detach and parent-exec (#2321)
- (merge) pre-merge review gate with operator bypass (#2320)
- (concurrent-sprint) per-sprint lifecycle scoping and carry-over safety (#2318)
- (review-gate) commit-bound SHA, dual-shape parser, carry-forward, non-destructive init (#2317)

### Fixed

- (test) stop per-sprint release test writing into the plugin tree (#2351)
- (merge) drop invalid --no-delete-branch flag from gh pr merge call (#2328)
- (sprint-close) harden binding validation, env bypass, and triage resolver (#2314)
- (action-items-write) reject NEL, non-characters, invalid UTF-8 and harden dedup (#2315)
- (worktree) harden reap safety for vanished and detached records (#2316)

## [1.224.0] — 2026-10-27

### Added

- (sprint-close) wire close.sh to the shared sprint resolver (#2293)

### Changed

- migrate 159 bats suites onto test_helper.bash (#2292)
- (sprint-close) cover the holder-sidecar diagnostic for a waiting close (#2284)

### Fixed

- (paths) dotted worktree path handling in sarif-merge and config resolver (#2305)
- (paths) val sentinel and test-artifact path resolution in worktrees (#2304)
- (triage) accept sprints in review status in the story resolver (#2303)
- (forbidden-sentinel-scan) scan only added diff lines, not whole files (#2298)
- (paths) git-bounded walk-up outside HOME, main-checkout exclusion (#2295)
- (sprint-state) align init story-list key with readers (#2294)
- (action-items-write) handle unquoted ids, any-indent dedup, indent-preserving append (#2289)
- (scripts) harden argument separators, fixed-string matching, input validation (#2300)
- (review-gate) filter optional suites, pass report path, discover pass-suffixed reports (#2299)
- (merge) read pr head branch from github api instead of local HEAD (#2286)
- require age threshold before reaping a sibling worktree (#2291)
- (dev-story) verify-pr-merged.sh checks actual PR merge status via gh api (#2290)
- (rubric) cap sgr-velocity-003 per-goal floor so total never exceeds 100% (#2287)
- (verdict-resolver) honour required:false and reject malformed llm-findings (#2296)
- (git-branch) detect worktree branch and apply slug cap (#2288)

## [1.223.0] — 2026-10-20

### Added

- (independence-gate) add continuous re-check gates and runtime drift halt (#2274)
- (sprint-close) add close writer with two-phase protocol and release ordering (#2278)
- (sweep) route sprint-status writes through the per-sprint resolver (#2273)
- (ci) replace fast-feedback file-count cap with cost-based selection (#2272)
- (concurrent) per-sprint status cache, multi-sprint surfaces and +N indicator (#2267)
- (independence-check) add touch-set overlap and artifact exclusivity (#2263)
- (binding) add --sprint argument resolver for sprint-scoped commands (#2254)

### Changed

- back-merge main into staging after v1.222.1
- back-merge main into staging after v1.222.0

### Fixed

- (tests) plant sweep-guard fixtures in a temp tree, never the plugin tree (#2279)
- (tests) pin root-resolving suites to temp dirs and add hygiene guards (#2261)
- (lock) side-effect-free sourcing, migrate inline sites, harden tests (#2256)
- (ci,publish) cap fast-feedback selection and read released commit in publish gate (#2266)
- (review-summary-gen) separate stderr in tests and guard empty array on bash 3.2 (#2268)
- (statusline) write context-window snapshot at session project root only (#2258)
- (transition-story-status) harden gh calls with --repo, block YAML, branch search (#2259)
- (sprint-status-mod) drop unreachable waiting-agent rule and threshold config (#2257)
- (transcript-writer) covering-directory matching and CWD isolation in gitignore fallback (#2255)
- (ci) harden ci workflow -- locale guard, action pinning, measured shard rebalance (#2253)
- (register-write) resolve 6 review findings in round lifecycle (#2252)
- (register-write) harden round lifecycle against concurrency, reuse and fail-open gaps (#2248)

## [Unreleased]

### Fixed

- (statusline) write context-window snapshot at the session's project root only, preventing stray `.gaia/memory/` trees under subdirectories; run `/gaia-statusline-refresh` after upgrading so the installed runtime picks up the fix

### Added

- (doctor) detect stray context-window snapshot files and print removal commands

## [1.222.1] — 2026-10-19

### Fixed

- (review-summary-gen) separate stderr in tests and guard empty array on bash 3.2 (#2268)
- (register-write) resolve 6 review findings in round lifecycle (#2252)
- (register-write) harden round lifecycle against concurrency, reuse and fail-open gaps (#2248)

## [1.222.0] — 2026-10-18

### Added

- (independence) add rules (a) and (b) independence check (#2240)
- (binding) add session-to-sprint binding and environment propagation (#2241)
- (sprint-state) add per-sprint state file layout, resolver, and migration (#2237)
- (transition) block done transition with untriaged findings (#2236)
- (merge) serialize promotion merges via L3 lock in concurrent mode (#2234)
- (ledger) add cross-session resource ledger for concurrent sprint budgets (#2233)
- (ci) add macOS bash 3.2 job, diff-based selection, extended lint (#2219)
- (concurrent-sprint) add catch-all epic flag parser (#2229)
- (glossary) add concurrent sprints and phase-parallel execution entries (#2226)
- (merge) add pre-merge guards for checks, stale base and trailers (#2222)
- (create-story) add predicted_touch_set field and population pipeline (#2228)
- add sanctioned checkbox writer for story task ticking (#2227)
- (transition) close traced github issues when a story reaches done (#2220)
- (config) add sprint.max_concurrent_active property (#2221)
- (lock) add flat non-nested lock architecture with five independent locks (#2224)
- (review) bind each review round to its commit and freeze scope and evidence (#2217)

### Changed

- (tick-story-checkbox) add integration test using real snapshot script (#2242)
- shard bats suite into 4 parallel jobs for faster CI feedback (#2235)

### Fixed

- (transition) match the issue close comment wording to the spec (#2243)
- (review) close injection, unfinished-gate listing and evidence-tamper gaps in round records (#2238)
- (orchestrator) resolve five defects in phase-parallel-orchestrator next (#2225)
- (tests) isolate root variables in sprint-state bats suites (#2223)
- (sprint-review) use git check-ignore and relative path in gitignore pre-flight (#2218)

## [1.221.0] — 2026-10-16

### Added

- status line shows sprint progress percentage from cache, with a warning prefix when something needs your attention (a manual test is due, an action item is assigned to you, or every story in the sprint is done); the self-heal mechanism copies the updated runtime automatically after a plugin update, or run `/gaia-statusline-refresh` as a manual fallback
- (sprint-status) add agent activity mapping and dispatch description convention (#2190)
- (sprint-status) sidebar layout improvements per user ruling
- (sprint-status) add sidebar dashboard, band, toggle, and auto-open (#2182)
- (review) add one shared findings register and blocking rule for review gates (#2173)
- (sprint-status) add tasks, gates and phase grouping to the sprint status dashboard (#2144)
- (hooks) wire Mod shell, registration, and graceful degradation (#2143)
- (statusline) wire Status line sprint progress segment (#2142)
- (sprint-state) add sprint progress snapshot cache and post-transition hook (#2130)
- (config) add sprint status mod config section (#2124)

### Changed

- (hooks) cover hotkey 9 placement in the band and 50+ agents
- (scan) replace bash filter loop with grep -z and add missing report types
- (hooks) cover the sidebar fallback outside a project and in the band
- (sprint-status) add sprint status mod feature page and sync doc site (#2194)
- (sprint-status) assert colour props on leaf Text elements
- reword two section comments in the stranded-ready scan suite
- (scanner) eliminate per-file forks in stranded-ready scan
- (config) harden sprint-status-mod-config test suite (#2126)
- (config) add type-constraint rejection tests for sprint status mod (#2125)

### Fixed

- (scan) exclude reviews and non-story markdown from stranded-ready find
- (sidebar) add drift line under readiness pills and show fallback for missing cache
- (review) close multi-document and non-object findings bypass in verdict.sh (#2200)
- (scan) restore root flat layout and add suffix-based report filter
- (docs) align phase matrix example with code rendering
- (review) close fail-open in verdict.sh and correct step 3 paths (#2198)
- (docs) show NOW rows as the sidebar renders them
- (tests) replace racy printf pipe with here-strings
- (docs) align sprint status mod page with code behaviour
- (sprint-status) assert banner render order via findAll leaf positions
- (review) close round-two register gaps in sanitising, merge, run ids and gate rows (#2191)
- (sprint-status) clear agent data on failed list and add render/convention tests
- (review) wire the findings register into the review gates and close writer gaps (#2183)
- (sprint-status) sanitise cache values once at load instead of in the render handler
- (sprint-status) fix sidebar dashboard rendering and sanitising issues
- (snapshot) key no-project guard on .gaia/state instead of .gaia
- (scanner) handle malformed candidates and use NUL-safe path iteration
- (tests) register no-stray-gaia-dir suite in the component manifest
- (tests) use fixture-based golden output and regenerate manifest
- (dev-story) mirror sprint-state.sh reconcile guard to dev-story copy
- (dashboard) prevent stray .gaia/ creation outside a GAIA project
- (dashboard) use whole-string regex match in numeric and key validators
- (hooks) harden the sprint mod shell timers, snapshot flow and sanitizer (#2146)
- (statusline) harden the sprint progress segment and its tests (#2145)
- (sprint-state) keep the progress snapshot bash 3.2 safe and test it there (#2141)
- (sprint-state) bound reap wait, linear warm link check, test re-run marker (#2140)
- (sprint-state) skip non-file story links, tighten snapshot lock and cap the wait threshold (#2136)
- (config) cap waiting-agent threshold at one hour (#2135)
- (sprint-state) harden snapshot sidecar trust, lock exclusion and allowlist tests (#2134)
- (sprint-state) keep snapshot reads and writes in the project root and close its test gaps (#2133)
- (sprint-state) harden progress snapshot assembly, refresh and locking (#2132)

## [1.220.2] — 2026-10-12

### Fixed

- ship commit classifier inside the plugin for user-project resolution (#2118)

## [1.220.1] — 2026-10-11

### Fixed

- find past retrospectives in the nested folder and harden the protected guard jobs (#2108)

## [1.220.0] — 2026-10-11

### Added

- route republish scope per project, check review coverage, split republish (#2075)
- bound availability extraction and prove the identity tests with mutants (#2068)
- create-ux discovers, creates and publishes to both design projects (#2032)
- design-review reads back both design projects and routes the delta sync (#2033)
- resolve the stakeholder roster once per run without following symlinks (#2024)
- keep publication state per design project and partition the manifest (#2018)
- route design-fidelity consumers to the right design project (#1998)
- add design record schema v2 with separate design-system and product design references (#1993)
- use the pull-request title as given and keep the story reference in the body (#1989)

### Changed

- drop leaked review labels, lint them, and close scope-path edge cases (#2092)
- fix coverage, approval, example and troubleshooting (#2081)
- correct two-project doc details and pin each fact in its sentence (#2078)
- describe the two-project design model on the documentation site (#2077)
- remove sigpipe races from grep -q pipelines over large text (#2072)
- use the identity helper at every site and pin the helper and boundary with mutants (#2069)
- map and validate design tokens in a single pass (#2066)
- make the scaling, empty-name and pathological-name checks real (#2049)
- drop doc re-read, make reconciliation linear, close review warnings (#2040)
- pin the roster fast path and the dangling-parent refusal (#2034)
- verify the design record hash chain in a single pass (#2000)

### Fixed

- read the published record's file key and count root token files (#2094)
- bound the override reason before trimming and test the sanitised cap (#2093)
- keep every interior byte, show trailing controls, cap raw length first (#2091)
- never drop an edited screen, own scope per skill, stated remediation (#2086)
- neutralise control characters in the design gate override reason (#2082)
- add-feature surface halt and scope line, path normalisation, per-line rule tests (#2080)
- one table locator so pipe prose never breaks delta sync (#2079)
- general round-trip rules for block markers, separator, table end (#2076)
- harden delta-sync table edges and stop at the section end (#2074)
- round-trip escapes, line endings and pipe-less tables in delta sync (#2071)
- protect designer files per file, close a header bypass, harden the publish record (#2067)
- protect existing projects on bind, resize frames, fix review paths and heading (#2062)
- send the canvas index only on layout changes and reject unknown publish outcomes (#2058)
- accept the read tool's trailing notice and keep all canvas index keys on merge (#2057)
- accept real canvas version ids and judge empty canvases by their own files (#2051)
- rewrite the product-design resolve and canvas index flow as one procedure (#2050)
- match tokens literally, fix adjacent and nul cases, test the exit wrapper (#2047)
- keep existing canvas boards on bind, fix record-first references, pin name mapping (#2046)
- fast first fill, nul-safe and order-stable reconciliation, guard fixes with tests (#2045)
- reach the canvas read-back on re-runs, list before reading, pin token-name checks (#2042)
- treat any empty canvas as creation, check token names, allow non-ascii values (#2039)
- pass the specs directory, verify first publish at creation, reject unsafe tokens (#2038)
- fail on stray markers, scope absent report (#2037)
- close the create-ux binding, publication and test gaps from review (#2036)
- close the design-review provenance, sync and test gaps from review (#2035)
- pin the roster fail-closed paths and report the real refusal reason (#2031)
- check the real Claude Design response shapes before a write (#2023)
- fail closed on a wrong-shape publication state and drop quadratic discovery (#2021)
- close review findings in the leak guard tests and two reworded skill lines (#2019)
- treat an undecodable or non-string digest as a chain break (#2017)
- remove internal traceability identifiers from the review and test skills (#2016)
- reject an emptied audit trail and keep newline digests on the fast path (#2015)
- escape ux-scope detector keys and add design-fidelity severity tiers (#2006)
- apply the dev persona's design routing to any design record (#2001)
- close design record review findings (#1997)
- refuse a mismatched sprint id in every sprint-state writer (#1995)
- make ci-wait report success, wait for every required check and take its timeout from project config (#1988)
- harden ci-wait required-check polling and timeout handling (#1992)
- tighten commit-subject key stripping and the pr wiring tests (#1991)
- keep sprint-close and other suites out of the real project root (#1990)

## [1.219.0] — 2026-09-29

### Added

- (design-lifecycle) check claude design availability in create-ux and design-review (#1949)
- (design-lifecycle) republish changed specs to claude design when the design goes stale (#1941)
- (create-ux) list published specs in claude design and persist the publication manifest (#1925)
- (design-lifecycle) register the design review and document the design lifecycle (#1883)
- (retirement) remove the retired design integration stub (#1882)
- (design-stale) propagate stale on design-affecting change and gate dev-story on design approval (#1879)
- (design-gate) enforce design approval at every phase-three entry point (#1875)
- (design-review) add the design review loop with verdicts, iteration and escalation (#1870)
- (design-gate) add the shared design gate and its audited override (#1867)
- (create-ux) rebuild /gaia-create-ux on Claude Design (#1865)
- (design-record) add the design record and its sole locked writer (#1859)
- (design-probe) probe the design substrate and name the remedy (#1841)
- (review-rubrics) rebind the review surfaces to the design reference (#1838)

### Changed

- (retirement) retire the old design provider from the docs, changelog and tests (#1854)
- tighten republish and delta-sync tests after review (#1944)
- (design-review) process delta sync screens with a constant number of jq calls (#1942)
- (design-record) assert the symlink guard's own diagnostic in the init symlink test (#1864)
- (review-rubrics) guard against a contradicted mandate and cover the persona (#1840)
- (review-rubrics) close four coverage gaps the test review found (#1839)

### Fixed

- (design-review) place synced components inside the components table (#1958)
- (design-review) match the delta sync baseline path literally and widen the scale gate (#1943)
- (design-review) sync the real component section and report screen changes (#1940)
- (setup) resolve the project root from the working directory in eight skill setup scripts (#1935)
- (create-ux) strip the specs directory prefix literally in the manifest card builder (#1934)
- (create-ux) match manifest cards exactly, write via mktemp, and scan specs in one pass (#1933)
- (design-record) match stakeholders literally and automate the fail-closed mutant tests (#1924)
- (design-record) fail closed when no design approver exists (#1923)
- (design-gate) surface the design override to the developer and audit its sprint scope (#1922)
- (design-integration) attest design availability and stop the gate misdiagnosing it (#1913)
- (design-record) refuse symlinked records on write and clean stale-driver temp files (#1881)
- (design-gate) treat every YAML spelling of true as a UI project (#1877)
- (design-review) fail closed on unexpected comparison output and normalise unicode (#1874)
- (design-review) make the provenance check linear and harder to evade, batch the sync (#1873)
- (design-gate) harden the gate and add a reopen verb for projects that gain a UI (#1869)
- (create-ux) harden the publication planner and mark read-back content as data (#1866)
- (design-record) refuse re-initialising the design record and close four test gaps (#1861)
- (design-probe) isolate the probe's verdict from the bridge it runs (#1842)

## [1.218.2] — 2026-09-22

### Fixed

- Meeting artifacts survive a change to the runtime tree's layout. The meeting scripts composed their output paths from a hard-coded tree name rather than resolving through the shared path helper, which is why the previous layout change broke every fixture asserting the old locations. They now resolve the tree and contribute only their own leaf (#1833)
- The meeting write-through helper honours the root it is given. It accepted a root argument and ignored it, taking the location from the environment instead — so with nothing set it wrote relative to the working directory and left a sidecar tree wherever it happened to run (#1833)
- The release job no longer points at a repository setting that cannot be changed here. When it cannot open its own pull request it already pushes the branch and hands over a one-click link; its guidance offered a permissions toggle the enterprise disables, so following it only revealed that it could not be followed (#1833)

## [1.218.1] — 2026-09-22

### Fixed

- A meeting yield now records where to resume from. The session field that `--resume` reads was validated against one vocabulary and written with another, so every write was rejected and the rejection discarded — leaving no re-entry point after any yield. Yield boundaries now have their own field, the resume field receives the phase the meeting is about to enter, and a rejected write says so on stderr instead of passing silently (#1827)
- The citation check no longer halts a correctly cited turn. Its matcher had been rewritten into an invalid expression, so a cited line matched nothing and was treated as uncited, and the message explaining how to recover had been overwritten mid-sentence (#1827)

### Changed

- The skill test suites now run in continuous integration. 60 files covering the meeting workflow and story creation were previously executed by no job: 71 cases were failing against locations the runtime had moved away from, and the case names described internal bookkeeping rather than behaviour. The failures are repaired, the names describe what each case asserts, and every file is gated — so a change that breaks one of them is caught (#1826, #1827)

## [1.218.0] — 2026-09-21

### Added

- UX-scope detection now keys on the story's design reference rather than the legacy design-tool frontmatter block (#1817)
- Sweep-authoritative retirement contract for design-provider surfaces, applied to the paid tree first (#1816)

### Fixed

- Review execution evidence now describes the run it reports on: the tier command no longer inherits the caller's project-root variables, the pass/fail tally reads the whole result stream instead of a fixed tail window, story-scoped narrowing applies to a compound command that runs the same test runner, and a summary line beginning at column zero is counted rather than silently recorded as zero (#1822)
- Skill test files in subdirectories are no longer invisible to CI: the workflow, the coverage sentinel and the identifier gate all reach the whole tree, and a file added at any depth must be classified before it can land (#1822)
- An epic key carrying regex metacharacters is matched literally in UX-scope detection, so a story is no longer pulled into design scope by a document that never mentions its epic (#1822)
- A pull request that merges but fails the local checkout afterwards — the default arrangement when the base branch is checked out in another worktree — is reported as merged rather than failed, and the branch deletion the aborted run skipped is completed (#1822)
- The selective-test matrix reaches test subdirectories: manifest entries carry a path rather than a bare name, so files sharing a name at different depths route to their own component, and an entry that does not resolve on disk fails the run instead of silently shrinking the set (#1822)

## [1.217.0] — 2026-09-14

### Added

- Slot-based phase-parallel sprint execution: a re-entrant step engine (`plan` / `next` / `record` / `status` / `report`) that the run-sprint skill drives one turn at a time, with a configurable slot budget, same-phase backfill, a phase barrier that waits out failures, merge-not-done handling through the sprint-progress audit, and sequential degradation that always names its reason (#1809, #1810)
- Per-story linked git worktrees for the dev-story chain scripts, with a working-directory contract and full lifecycle (create, attach, preserve, teardown; ignored files are never destroyed except after a successful merge) (#1800)
- `parallel_execution` config section: `max_parallel_dev_slots`, a configurable teammate dispatch ceiling and a per-story timeout, with a change-site sweep (#1803)
- Phase-derivation helper and phase-sorted sprint-plan output; phases persisted by the sprint-state writer (#1798, #1795)
- Parallel-safe teammate dispatch: story-keyed handles, relay attribution and a programmatic fallback signal (#1793)
- Shared lock-acquisition helper with a fail-closed parallel locking policy (#1790)
- git-workflow skill: worktree section, `feat/` branch prefix, doc-site sync (#1805)

### Changed

- Orchestrator tests pin the engine lock under concurrent admission and teammate shutdown on the failure paths (#1811)
- Two timing-budget tests and the sidecar latency threshold test are tagged hardware-dependent (#1808, #1797)
- Documentation tests pin claims rather than vocabulary; phase output ordering, soft-dependency parsing and plan rendering are pinned by contract (#1806, #1799)
- Sprint-state phase reader row scoping and the set-phase lock are pinned (#1796)
- Canonical-root resolvers gain behavioural collapse coverage and real-script tests (#1789)
- The monolithic CI test job's wall-clock cap is raised to 25 minutes

### Fixed

- Ceiling cache is content-stamped; ceiling digits are bounded; the bridges guard the saturated-ceiling status; the ceiling resolve is hoisted (#1807, #1804)
- Worktree teardown never reaps or removes a worktree holding gitignored files; killed-run orphans are reaped with an EPERM-aware liveness check (#1802, #1801)
- Dispatch validates story keys at the boundary and hardens its metadata parsers (#1794)
- Lock helper refuses non-regular lock paths, closes the symlink race, and fixes trap-window, exit-status and temp-name findings (#1792, #1791)
- Canonical-root resolvers seed from an explicit root only, walk upward from their own cursor, and reject inverted chains; path gates are falsifiable (#1788, #1787, #1786, #1785)

## [Unreleased]

### Added

- **`/gaia-run-sprint` — run a sprint phase by phase.** Stories that share a
  dependency phase have no ordering constraint between them, so the new command
  runs them together up to the configured dev-slot budget, each in its own
  worktree, and holds a barrier until every story of a phase has finished before
  the next one starts. A failing story never stops its siblings, a saturated
  agent ceiling queues the story instead of failing it, and a stalled story is
  bounded by a per-story budget (`parallel_execution.story_timeout_minutes`,
  90 by default) that frees the slot while preserving the worktree.
  Concurrency is opt-in and, when unavailable, the sprint still runs one story
  at a time with the reason stated rather than refusing.
- **Opt-in discard of ignored-only worktree state.** After a story merges, its
  worktree can now be removed along with build output and other ignored files
  that previously left a locked directory behind on an otherwise clean run.
  Memory and checkpoint state is never discarded, and a worktree holding
  uncommitted or untracked work is still kept and reported — now with a
  recovery command that works against a locked worktree.

### Changed

- **Configurable teammate dispatch ceiling.** The Agent Teams ceiling is no longer
  a hard 8. A new `parallel_execution` section in project config carries
  `max_parallel_dev_slots` (default 8) and `teammate_dispatch_ceiling`
  (default 12); omitting the section keeps the default budget. Configuration is
  validated so the ceiling always leaves headroom above the dev-slot budget for
  gate agents, and a spawn that reaches the ceiling is retried with bounded
  backoff (four retries over roughly 15-19 seconds) and reported as a capacity
  condition rather than a failure — it exits
  with status 8 and no handle, which callers should queue and retry once a slot
  frees rather than treat as a failed unit of work.

## [1.216.2] — 2026-07-13

### Changed

- (init) cover the drift guard's hard_rules extractor

### Fixed

- (brain,retro,ci) close two fail-open guards that CI reported as green
- (init) sync the shipped CLAUDE.md template and guard it against drift (#1776)

## [1.216.1] — 2026-07-07

### Changed

- back-merge main (v1.216.0) into staging

### Fixed

- use far-future expiry in knowledge-refresh test seed to defuse date time bomb
- resolve story files recursively in spawn-guard collision/verify/cleanup

## [1.216.0] — 2026-06-30

### Added

- (security) pipeline-wide SARIF-merge + dedup + DefectDojo aggregation
- (config) tiered / multi-provider scanners for tools.<category>

### Fixed

- (tests) trailing AC labels + non-col-0 tools example (full-CI guards)

## [1.215.0] — 2026-06-30

### Added

- (sprint-review) functional-vs-visual manual-test surface class with fail-closed coverage gate
- (create-story) make manual verification a first-class authoring step

### Changed

- (manual-test) add unit coverage for manual-verification-scan public functions
- (tests) tag the new manual-test bats in the component manifest
- (manual-test) consolidate the manual_verification frontmatter reader

### Fixed

- (manual-test) derive frontmatter-reader quote chars via sprintf, not -v

## [1.214.0] — 2026-06-30

### Added

- (review) dispatch and require manual-test in the per-story review
- (sprint-review) functional api smoke command for Track B manual-test

### Changed

- report required contexts on non-plugin PRs via skip shim

### Fixed

- (test-manual) strip inline comments in block-style platforms parser

## [1.213.0] — 2026-06-29

### Added

- (config) explicit deployment_model config key
- (deploy) declarative per-stack environment targeting

## [1.212.0] — 2026-06-29

### Added

- (brownfield) add an end-of-run 'what did I actually get?' fidelity summary
- (brownfield) ship a canonical gap-entry fixture to scan subagents

### Fixed

- (brownfield) align canonical fixture gap_ids to schema short-names + guard bats

## [1.211.0] — 2026-06-29

### Added

- (adapters) add a gosec SAST adapter for Go projects
- (init) add an embedded platform token for firmware projects

### Fixed

- (init,adapters) address adversarial-review findings on the sprint-74 batch
- (init) yaml_quote force-quotes and escapes newlines

## [1.210.2] — 2026-06-29

### Fixed

- (init,retro) address adversarial-review findings on the 2 defect fixes
- (retro) cross-retro-detect scans the canonical retrospective/ subdir
- (init) coerce scalar ci_platform to object form in generate-config.sh

## [1.210.1] — 2026-06-26

### Fixed

- (framework) 9 highest-severity GitHub-issue bug fixes (sprint-72)
- (framework) bundle of 9 highest-severity GitHub-issue bug fixes

## [1.210.0] — 2026-06-26

### Added

- (brownfield) deterministic finding-content vs tooling-error CRITICAL classifier (#1722)
- (sprint-state) documented advance-to-next-sprint subcommand (#1720)

### Fixed

- (sprint-review) reconcile the YOLO fallback contract for the Step 4a gate (#1721)
- (brownfield) require token-anchored evidence lines and claim_type on negative findings (#1719)
- (test-strategy) docs-only default + project-root path anchoring (#1718)
- (config-brownfield) document defectdojo_api_token as an env-var name, not a literal secret (#1717)
- (config-brownfield) expose the full schema-declared brownfield.* flag set (#1716)
- (ground-truth) exempt same-session materialized artifacts from the staleness gate (#1715)
- (lifecycle-event) resolve memory path from the project root, not a CWD-relative literal (#1714)
- (resolve-config) synthesize project-root-anchored memory_path and checkpoint_path defaults (#1713)

## [1.209.1] — 2026-06-25

### Fixed

- (create-story) document the checkbox-AC requirement in the validator message + template (#1709)
- (sprint-close) repair the dead direct-yq fallback + document the dual terminal event (#1708)
- (qa-runner) scope single-story QA review to story-relevant tests (#1707)
- (action-items) unify the registry path on .gaia/state via the shared tier resolver (#1706)
- (sprint-state) rollover resolves story files via the canonical 3-tier resolver (#1705)
- (config-ci) generate multi-stack selective-tests + per-component release workflows (#1704)
- (version-bump) add per-component scoping + monotonic no-downgrade guard (#1703)
- (scripts) lower cross-refs-walk + firewall-guard to Bash 3.2 + add portability lint (#1702)
- (review-gate) make sprint-scoped verdicts record + read from the canonical ledger (#1701)
- (leaked-ids) scrub concrete internal-IDs from published prose + add a prose leaked-ID gate (#1700)
- (backlog-select-lint) parse hard deps from detail-block bullets, not just pipe-table rosters (#1699)
- (sprint-state) source the shared story-state-machine SSOT instead of an embedded adjacency table (#1698)
- (sprint-close) enforce sprint-review sentinel unconditionally + add audited --force bypass (#1697)

## [1.209.0] — 2026-06-24

### Added

- (E119-S5) discovery-id leak gate + lifecycle docs + doc-site sync (#1684)
- (E119-S4) graduation tracks + --from-discovery bridge (#1682)
- (E119-S3) sprint-decoupling firewall guard + required CI check (#1680)
- (E119-S2) /gaia-discover skill + board render + prioritize gesture (#1678)

### Changed

- (E119-S5) widen leak-gate scan to py/js/ts + case-insensitive + bite-proof carve-outs (#1685)
- (E119-S4) tighten graduate path-traversal + AC5 ordering assertions (#1683)

### Fixed

- (E119-S3) close firewall fail-open gaps from security review (#1681)
- (E119-S2) use US separator in field-rewrite to stop pipe truncation (#1679)
- (E119-S1) single-quote YAML scalars to close source-field injection (#1677)

## [1.208.1] — 2026-06-23

### Fixed

- degrade Mode B honestly when the teammate reply leg is absent

## [1.208.0] — 2026-06-23

### Added

- drive Mode B teammate round-trip across the non-meeting commands

## [1.207.1] — 2026-06-23

### Fixed

- (meeting) reliable Mode B reply-routing + session-isolated registry (#1666)

## [1.207.0] — 2026-06-23

### Added

- implement the orchestrator-driven Mode B teammate turn loop (#1663)

## [1.206.1] — 2026-06-23

### Fixed

- (meeting) make Mode B dispatch mandatory under team mode (#1660)

## [1.206.0] — 2026-06-22

### Added

- (meeting) dispatch persistent teammates under Mode B (#1657)

## [1.205.0] — 2026-06-22

### Added

- make the Mode B substrate probe honor the experimental opt-in (#1654)

### Fixed

- stop a config-less .gaia directory from shadowing the project root (#1653)

## [1.204.0] — 2026-06-22

### Added

- (selective-tests) bats-to-component tagger + carve component stacks from core (#1648)
- (selective-tests) repair statusline suite and carve out its component stack (#1645)
- (selective-tests) partition the plugin into component test stacks (#1644)
- wire Behavioral parity and backward-compat verification (#1636)
- wire MANDATORY user documentation for Mode B (#1635)
- wire HP batch 3 — research/testing/infra/misc Mode B m (#1634)
- make 9 execution/sprint skills Mode B-ready (#1633)
- make 10 planning-lifecycle skills Mode B-ready (#1631)
- wire Remaining 7 conversational skills Mode B migration (#1630)
- wire /gaia-meeting Mode B migration (PILOT) (#1629)
- wire Transcript fidelity contract for Mode B (#1628)
- wire Reviewer clean-room enforcement under Mode B (#1626)
- Mode B Teammate Lifecycle Protocol documentation (#1625)
- wire Dispatch-provenance gate extension for teammate disp (#1624)
- wire Shared Mode B dispatch library lib/dispatch-teammate (#1623)
- wire Stack-dev expansion doc/parity follow-ons (bash-dev (#1621)

### Changed

- guard component test commands against the empty-plan trap (#1650)
- (ci) wire the never-run test subdirectories into CI + guard against new ones (#1647)
- add component-level selective-tests tutorial (multi-language) (#1642) (#1643)
- add component-level selective-tests tutorial (multi-language) (#1642)
- promote CI fixes to main (PR-only triggers + real ci_checks names) (#1641)
- run test workflows on PR only (drop duplicate post-merge runs) (#1640)
- (E116) de-fork clean-room gate hot path (~30x/~66x) (#1632)

### Fixed

- correct component-tagger reference resolution and carve sprint-lifecycle stack (#1649)
- make reviewer clean-room gate fail-closed + bypass-resistant (#1627)
- harden parity guard + correct knowledge-doc inaccuracies (#1622)

## [1.203.0] — 2026-06-20

### Added

- **Agent Teams (Mode B) foundation.** A shared persistent-teammate dispatch library lets skills spin up teammate subagents with a uniform lifecycle — spawn, drive, relay, shutdown — under an 8-teammate ceiling, with dispatch provenance recording. Documented in the new "Mode B" page on the documentation site (Mode A vs Mode B comparison, how to enable, windowed-teammates UX, and known limitations).
- **Reviewer clean-room enforcement under Agent Teams.** Reviewer personas can never be spawned as teammates — a fail-closed runtime gate plus static lint and call-site scans keep reviewers judging from a clean context. Persona names are normalised (case / whitespace / namespace-prefix) so the guard cannot be bypassed.
- **Transcript fidelity contract.** An Agent-Teams transcript is guaranteed to be a superset of the equivalent single-agent transcript, with teammate identity metadata; a fail-safe captures teammate output even when a relay step is skipped (never fail-silent).
- **Mode B readiness across the skill set.** `/gaia-meeting` is migrated as the pilot (with the legacy agent-turn dispatcher preserved as a thin backward-compatible shim), and the conversational, planning, execution, and research/testing/infra skill families are made Mode B-ready. An opt-in `mode: A` per-skill override pins any skill to single-agent dispatch, and a verification pass confirms behavioural parity + backward compatibility.
- New **bash** knowledge guides (patterns, POSIX portability, bats testing, CI scripting) and **embedded** knowledge guides (ESP-IDF, FreeRTOS, drivers, conventions) for the bash and embedded developer agents, plus a stack-detection namespace reference.

### Changed

- Releases are now **command-driven**: the release workflow is manual-dispatch only (it no longer auto-fires on merge to the default branch), so version bump + tag + publish are driven explicitly by the release commands.

### Note

- Agent Teams ships with a transparent fallback: when the runtime substrate for persistent teammates is unavailable, every Mode B-ready skill automatically runs in single-agent mode and emits a `MODE_B_FALLBACK` signal. Live persistent-teammate behaviour activates when the substrate exposes it.

## [1.202.0] — 2026-06-19

### Added

- (config) per-service config-slice projection for multi-repo layouts (#1612)

### Fixed

- (ci) resolve config from a tracked in-repo CI slice when config lives above the checkout (#1615)

## [1.201.0] — 2026-06-19

### Added

- documentation sync for the two new developer agents (#1602)
- tag-conformance patterns + closed-set bats 7→9 expansio (#1601)
- embedded-dev agent (Nils) + canonical-stack wiring + high (#1600)
- bash-dev agent (Shay) + canonical-stack wiring (#1599)

### Fixed

- (framework) yolo session-binding, squash under-bump, config walk, release-PR signal (#1608)

## [1.200.0] — 2026-06-19

### Added

- New **bash-dev** developer agent (Shay) for Bash/shell-scripting work, with shellcheck-based review tooling. The `bash` stack is resolved explicitly (via `--stack` / project config / story frontmatter); it is not auto-detected.
- New **embedded-dev** developer agent (Nils) for C/C++/ESP-IDF/FreeRTOS firmware, with high-specificity auto-detection from `sdkconfig`, `idf_component.yml`, `platformio.ini`, or a FreeRTOS-referencing `CMakeLists.txt` (a bare `CMakeLists.txt` is not misclassified).
- Tag-conformance patterns and per-stack test discovery for the two new stacks, plus documentation across the developer/review skills and the documentation site.

## [1.199.0] — 2026-06-19

### Added

- add sprint-progress audit for merged-but-not-done stories (#1590)
- add skill-rename pre-flight checklist helper (#1582)
- harden deploy/release with flag + path-traversal guards (#1581)
- add optional per-stack test_cmd schema field (#1579)
- cover hooks/rubrics/tools plugin subtrees with stack globs (#1577)
- per-component smoke results + category-first deploy skill rename (#1575)
- partial-deploy best-effort with HOLD, manifest snapshot, crash recovery (#1574)
- dependency-ordered per-stack deploy with health gate (#1573)
- post-merge promotion trigger — release then per-env component deploy (#1572)
- affected-set data contract with artifact, trailer, and full-deploy fallback (#1571)
- add release.strategy config (conventional-commits/manual/calendar) (#1570)
- rebuild gaia-release project-generic with config-driven version-bump (#1569)
- wire selective-test pipeline driver + CI workflow (#1568)
- map files to stacks via paths glob-list in cross-stack edge detector (#1567)
- add test_policy config section with per-trigger scope rules (#1562)
- always-run set, flaky retry/escalate, force-full-run (#1561)
- stale cross_refs graph reconciliation with full-suite escalation (#1560)
- generate-pipeline.sh per-stack CI matrix from affected-set (#1559)
- cross_refs inverted index + transitive DAG walk (#1558)
- detect-affected.sh changed-path-to-stack resolution (#1557)
- spike detect-affected prototype + go/no-go report (#1556)

### Changed

- batch dead-reference-scan grep via xargs instead of per-file fork (#1589)
- harden leaked-ID lint, sprint-state doc-rot, deprecated-mirror test (#1587)
- deprecate the legacy implementation-artifacts sprint-status mirror (#1585)
- document + regression-pin reconcile glob depth semantics (#1584)
- scrub leaked internal-ID prose from selective-test bats headers (#1583)
- extract shared file-to-stack resolution helper (#1578)
- scenario-driven versioning + per-component deploy tutorial (#1576)
- pin config-path-to-stack mapping in detect-affected (zero false-negative) (#1566)
- scrub internal-ID prefixes from shipped bats names; exempt documentation/ from scan (#1565)

### Fixed

- (ci) wire promotion-push wildcard into selective-tests reference workflow (#1596)
- make dead-reference-scan deterministic and scratch-insensitive (#1588)
- (write-checkpoint) close TOCTOU race on concurrent same-step writes (#1586)
- make triage finding extraction idempotent for all types (#1580)
- register test_policy in reconciler managed-elsewhere list (#1563)

## [1.198.0] — 2026-06-19

### Added

- spike detect-affected prototype + go/no-go report (#1556)
- detect-affected.sh changed-path-to-stack resolution (#1557)
- cross_refs inverted index + transitive DAG walk (#1558)
- generate-pipeline.sh per-stack CI matrix from affected-set (#1559)
- stale cross_refs graph reconciliation with full-suite escalation (#1560)
- always-run set, flaky retry/escalate, force-full-run (#1561)
- add test_policy config section with per-trigger scope rules (#1562)
- map files to stacks via paths glob-list in cross-stack edge detector (#1567)
- wire selective-test pipeline driver + CI workflow (#1568)
- rebuild gaia-release project-generic with config-driven version-bump (#1569)
- add release.strategy config (conventional-commits/manual/calendar) (#1570)
- affected-set data contract with artifact, trailer, and full-deploy fallback (#1571)
- post-merge promotion trigger — release then per-env component deploy (#1572)
- dependency-ordered per-stack deploy with health gate (#1573)
- partial-deploy best-effort with HOLD, manifest snapshot, crash recovery (#1574)
- per-component smoke results + category-first deploy skill rename (#1575)
- cover hooks/rubrics/tools plugin subtrees with stack globs (#1577)
- add optional per-stack test_cmd schema field (#1579)
- harden deploy/release with flag + path-traversal guards (#1581)
- add skill-rename pre-flight checklist helper (#1582)
- add sprint-progress audit for merged-but-not-done stories (#1590)

### Changed

- add selective test execution tutorial and sync doc site (#1564)
- scrub internal-ID prefixes from shipped bats names; exempt documentation/ from scan (#1565)
- pin config-path-to-stack mapping in detect-affected (zero false-negative) (#1566)
- scenario-driven versioning + per-component deploy tutorial (#1576)
- extract shared file-to-stack resolution helper (#1578)
- scrub leaked internal-ID prose from selective-test bats headers (#1583)
- document + regression-pin reconcile glob depth semantics (#1584)
- deprecate the legacy implementation-artifacts sprint-status mirror (#1585)
- harden leaked-ID lint, sprint-state doc-rot, deprecated-mirror test (#1587)
- batch dead-reference-scan grep via xargs instead of per-file fork (#1589)

### Fixed

- register test_policy in reconciler managed-elsewhere list (#1563)
- make triage finding extraction idempotent for all types (#1580)
- (write-checkpoint) close TOCTOU race on concurrent same-step writes (#1586)
- make dead-reference-scan deterministic and scratch-insensitive (#1588)


## [1.197.0] — 2026-06-17

### Added

- pixel-diff visual regression + baseline lifecycle (#1545)
- advisory manual-test review gate on the ledger tier (#1544)
- run manual testing in the sprint-review execution track (#1543)
- 4-surface manual-test adapter, dormant when unconfigured (#1542)
- manual-tester agent (Reese) + /gaia-test-manual command (#1541)

### Changed

- reconcile staging with main (v1.196.1 release commits) before promotion
- document the brain for users + gitignore the obsidian vault chrome (#1549)
- manual-testing user documentation + doc-site sync (#1546)

### Fixed

- (dev-story) wire context-window snapshot into per-step token telemetry (#1553)
- harden observability reports + replace bubble sort with external sort (#1548)
- harden the brain lesson layer + backfill test coverage (#1547)

## [1.196.1] — 2026-06-17

### Changed

- promote staging to main (sprint-61) (#1550)

## [1.196.0] — 2026-06-16

### Added

- per-story step report joining timing and token rollup (#1533)
- best-effort per-step token capture with privacy guard (#1531)
- emit per-step boundary events and derive step durations (#1528)
- add gaia-unfeed sanctioned removal of an ingested brain document (#1527)
- wire event-driven brain freshness hooks into lifecycle paths (#1526)
- add partitioned update-brain-index.sh lesson/edge writer (#1525)
- emit first-class retro lesson entries to the brain index (#1524)
- consult dedup + governing brain context at add-feature entry (#1518)
- consult per-story brain context at run-all-reviews entry (#1516)
- consult governing brain context at create-story entry (#1515)
- consult governing brain context at dev-story entry (#1514)
- safe-fetch SSRF mitigation + slug write-boundary containment (#1512)
- gaia-knowledge-refresh hash-gated re-fetch lifecycle (#1511)
- wire `gaia-feed` one-gesture external-document ingestion (#1510)

### Changed

- promote staging to main (v1.195.0)

### Fixed

- reject non-allowlisted snapshot keys and guard the tokens flag (#1532)
- strengthen step-timing tests and harden step_name JSON (#1530)
- (brain) make unfeed awk fallbacks robust to the structured-writer format (#1529)
- (brain) ingest strip, refresh expiry/stale lifecycle, and feed docs (#1521)
- use GNU-first stat idiom in the file-mode test for Linux CI (#1513)
- (scripts) emit state_transition lifecycle event on unified status writes (#1508)

## [1.195.0] — 2026-06-16

### Added

- **GAIA Brain lesson layer (epic E110, sprint-60):** retrospectives now emit
  first-class tagged `lesson` entries to the brain index; a net-new partitioned
  `update-brain-index.sh` lesson/edge writer with an explicit single-writer
  boundary; event-driven freshness hooks wire the writer into the story→done and
  review-write lifecycle paths (idempotent, with reindex carry-forward); and a
  sanctioned `gaia-unfeed` command removes a previously-ingested document
  (the inverse of `gaia-feed`) with two-layer deletion containment.
- **Dev-step observability (epic E112, sprint-60):** per-step `step_boundary`
  lifecycle events at each principal `/gaia-dev-story` boundary with per-step
  wall-clock derivation; best-effort per-step token capture from the
  context-window snapshot, guarded so only numeric counts (never prompt or
  response text) reach the telemetry; and a read-only per-story report that
  joins timing and token estimates into per-step rows plus per-story totals,
  surfaced at sprint close and review.

## [1.194.1] — 2026-06-15

### Changed

- promote staging to main (v1.194.0) (#1519)
- (sprint-lifecycle) add E107 end-to-end chain integration test (#1505)

### Fixed

- (sprint-plan) gate backlog activation, resolve story path, honor --yolo (#1504)

## [1.194.0] — 2026-06-14

### Added

- harvest reviewed-in and designs edges in the reindex sweep (#1498)
- val envelope writer accepts the agent's returned shape directly (#1496)
- auto-set completion-pass shape for sweep sprints at plan time (#1497)
- retire the legacy capacity_points sprint field (#1495)
- wire brain-context loader into planning skills with guards (#1494)

### Fixed

- anchor forbidden-sentinel scan to word boundaries (#1492)

## [1.193.0] — 2026-06-14

### Added

- add brain-blind CI gate audit-skill-brain-load.sh (#1489)
- add reliance-map schema and workflow-entry brain-context loader (#1488)

## [1.192.2] — 2026-06-14

### Fixed

- (brain) reindex filename overflow + unquoted-target YAML break
- (brain) prevent reindex filename overflow and unquoted-target YAML break
- (gaia-dev-story) bind TDD-gate WARNING fixes to the stack developer

## [1.192.1] — 2026-06-13

### Fixed

- (gaia-dev-story) bind TDD-gate WARNING fixes to the stack developer (#1480)

## [1.192.0] — 2026-06-13

### Added

- add gaia-brain-query governance-envelope traversal with read-only boundary (#1475)
- wire `brain-index.md` MOC render + brain-health (unlinked (#1474)
- add gaia-brain-reindex sweep with content-hash and atomic write (#1473)
- wire Seven-edge harvester + four-source unlinked predicat (#1471)
- wire Brain store + `brain-index.yaml` schema (entry / sou (#1470)

### Changed

- (brain) add coverage capstone + read-only-boundary & single-writer static guards (#1476)

## [1.191.2] — 2026-06-12

### Fixed

- (skills) load validator memory in validate-story and sprint-review (#1467)

## [1.191.1] — 2026-06-12

### Changed

- re-scrub leaked epic-story keys re-introduced by the v1.191.0 changelog
- back-merge main (v1.191.0 release) into staging
- scrub leaked internal traceability IDs from published source (#1463)

## [1.191.0] — 2026-06-12

### Added

- clear stale marker on successful refresh + staleness capstone tests (#1457)
- add lazy ground-truth staleness backstop warning to memory-loader (#1456)
- wire ground-truth staleness check into four lifecycle points (#1454)
- add shared ground-truth staleness helper and marker (#1453)

### Changed

- back-merge main (v1.190.1 release) into staging
- cover .ground-truth-stale stale-flag registry registration (#1455)

## [1.190.1] — 2026-06-11

### Fixed

- (gaia-meeting) emit valid cost_breakdown YAML in meeting notes (#1449)

## [1.190.0] — 2026-06-11

### Added

- surface meeting research/discuss output + move notes to meeting-notes/ (#1446)
- robust project-root resolution for orchestration-mode detection (#1445)

## [1.189.0] — 2026-06-11

### Added

- mandatory triage gate in sprint-close (#1440)
- retire standalone tech-debt-review, rewire references (#1439)
- merge tech-debt phase into triage-findings (#1438)
- sprint-scope triage + deterministic findings extractor (#1437)
- add clarify mode to gaia-meeting (#1434)

## [1.188.0] — 2026-06-10

### Added

- (gaia) add post-cascade traceability↔registry consistency gate

## [1.187.12] — 2026-06-10

### Changed

- (validate-epic-registry) add public-function coverage anchor

### Fixed

- (transition-story-status) mirror legacy flat story-index when present
- (create-story) escape & and \ in scaffold-story.sh gsub replacements
- (create-story) add epic/story-key registry integrity audit
- (sprint-state) resolve .gaia/ tree from PROJECT_ROOT, not PROJECT_PATH

## [1.187.11] — 2026-06-09

### Changed

- (dev-story) harden delegation assertions against bats 1.10.0 pipe semantics

### Fixed

- (dev-story) reword Step 3b dispatch prose to clear taxonomy-SSOT drift guard
- (dev-story) delegate plan and TDD implementation to stack-developer subagent

## [1.187.10] — 2026-06-08

### Changed

- rewrite ID-pinning assertions to assert behavior after the SKILL/doc leak sweep
- strip leaked internal traceability IDs from published SKILL.md + agents

## [1.187.9] — 2026-06-08

### Fixed

- (test-run,doctor) portable bats detection + spotbugs version probe

## [Unreleased]

### Fixed

- (test-run) `run-tests.sh` provider auto-detection uses a POSIX `find` glob instead of the bash-only `compgen` builtin, so it no longer errors under sh/zsh (#1129)
- (doctor) the spotbugs `version_cmd` extracts the numeric version token, so `gaia-doctor` / the gaia-tools BOM no longer prints a blank spotbugs version (#1304)
- (ci) the reference `run-tests.sh` contract test asserts the public-API header block instead of a scrubbed internal identifier

## [1.187.8] — 2026-06-06

### Fixed

- (init,brownfield) ci-provider normalization + manifest caller attribution
- (sprint,transition) quote-safe title YAML + epic-key normalization

## [Unreleased]

### Fixed

- (init) `ci_platform.provider` is normalized underscore→hyphen (e.g. `github_actions` → `github-actions`) so the naturally-typed provider answer validates against the schema's hyphenated `ciProvider` enum (#1244)
- (brownfield) Phase 5 sets `GAIA_TEST_ENV_CALLER=/gaia-brownfield` when generating the test-environment manifest, so its header is attributed to the brownfield skill instead of the default `/gaia-bridge-enable` (#1293)
- (sprint-lifecycle) story titles containing a double-quote are now emitted as single-quoted YAML scalars in `sprint-status.yaml` and `story-index.yaml`, so a quote in a title no longer corrupts the file and blocks `/gaia-sprint-close` (#1403)
- (transition) `transition-story-status.sh` derives the bare `E<n>` epic key from a full-title `epic:` frontmatter value before resolving the per-epic story-index path, so stories carrying the legacy full-title `epic:` form can be transitioned/reconciled without an `--epic` override (#1405)

## [1.187.7] — 2026-06-06

### Fixed

- (create-ux) align ux-design template §8 heading to SV-09 Components gate
- (brownfield,init,sprint,docs) eight v1.187.4 lifecycle-test findings

## [1.187.6] — 2026-06-05

### Fixed

- (trace,retro,bridge) three high-severity lifecycle-gate findings

## [Unreleased]

### Fixed

- (create-ux) the shipped ux-design template's §8 heading now leads with "Components" so it satisfies the create-ux SV-09 gate (it was "Design System / Component Reuse", which the anchored heading check did not match) (#1314)
- (brownfield) SARIF merge skips empty / non-conformant `.sarif` inputs instead of aborting the whole merge, so one bad input no longer drops all deterministic findings (#1389)
- (brownfield) jvm-spotbugs adapter short-circuits before any dispatch when the project has no JVM sources, so it no longer writes a 0-byte `spotbugs.sarif` (which crashed the merge) (#1390)
- (brownfield) scan-fidelity banner uses a bash-3.2-safe uppercase instead of `${TIER^^}`, so the degradation notice renders on macOS (#1391)
- (sprint-lifecycle) sprint-state.sh warns about a stale legacy `sprint-status.yaml` only when it actually diverges from the canonical copy, not on its own byte-identical mirror (#1392)
- (init) `primary_platform` is normalized with the same `backend`→`server` map as `platforms[]`, removing the generated-config self-contradiction (#1393)
- (readiness-check) the deterministic readiness-report generator emits a `date:` frontmatter key and an Architecture ADR review line, so its output passes the skill's own checklist (#1394)
- (test-strategy) SKILL.md no longer contradicts itself on artifact output location — doc artifacts go to `planning-artifacts/`, scaffold artifacts under the service/`tests/` tree (#1396)
- (docs) the brownfield walkthrough documents enabling the Docker tier-2 deterministic-tools runner (#1395)
- (trace) finalize exits non-zero when the generated traceability matrix declares its own verdict BLOCKED/FAIL, so downstream readiness gating reacts instead of passing on a path-only check (#1151)
- (retro) retro-sidecar writer allowlist accepts the canonical `.gaia/artifacts/planning-artifacts/action-items.yaml` home that the retro skill writes to, so action items are no longer rejected as unauthorized (#1168)
- (bridge-enable) document the copy-and-edit flow for a template / `*.example` test-environment manifest, so a project with only the shipped template gets guided to a ready manifest instead of a bare Layer-0 failure (#1137)

## [1.187.5] — 2026-06-05

### Fixed

- (test-strategy) hydrate runnable test_execution from detected runner

## [1.187.4] — 2026-06-05

### Changed

- assert AskUserQuestion contract in gaia-meeting sentinel-forbid suite
- fix CI-gated tests that pinned stripped IDs in skills + device-matrix
- assert behavior not stripped IDs in two CI/changelog checks
- scrub leaked IDs from repo-root, adapter and knowledge files
- remove leaked internal traceability identifiers from published source

## [1.187.3] — 2026-06-04

### Changed

- promote staging to main — fix #1113 (install CLAUDE.md on init)

### Fixed

- (init,brownfield) install project CLAUDE.md from template on init (#1113) (#1114)

## [1.187.2] — 2026-06-04

### Changed

- promote staging to main — fixes #1108 + #1109

### Fixed

- (dev-story,sprint-state) atdd-gate nested path + stale sprint-status warning (#1108, #1109) (#1110)

## [1.187.1] — 2026-06-04

### Changed

- promote staging to main — fixes #1091 + statusline leak

### Fixed

- (statusline) isolate git-branch cache per project to stop cross-session leak (#1105)
- (dev-story) tolerate story_key:/epic_key: frontmatter alias (#1091) (#1104)

## [1.187.0] — 2026-06-04

### Added

- adversarial sidecar schema + formalization (#1098)
- adversarial sidecar consumer migration (#1097)
- adversarial json sidecar emitter + paired paths (#1096)
- wire tc-osv traceability bats for envelope original_status field (#1095)
- compose-verdict original_status bookkeeping (#1094)
- wire envelope original_status field — persona Se (#1093)
- infrastructure-design schema + enum 18 to 19 (#1092)
- threat-model schema + /gaia-threat-model References (veri (#1090)
- performance-test-plan schema + enum 17 to 18 (#1089)
- nfr-assessment schema + enum 16→17 (#1088)
- validate-artifact-schema.sh shared lib (#1087)

### Changed

- retire README command-reference contract test (#1101)

## [1.186.0] — 2026-06-02

### Added

- brownfield sweep — 18 fixes (#1084)

## [1.185.1] — 2026-06-02

### Fixed

- (install-statusline) correct plugin.json path depth (#1080) (#1081)

## [1.185.0] — 2026-06-02

### Added

- gaia-statusline-refresh slash command (#1077)

## [1.184.0] — 2026-06-02

### Added

- consent-gated self-heal of stale statusline runtime (#1074)

## [1.183.0] — 2026-06-02

### Added

- rename gaia-public to gaia-framework across in-tree refs (#1071)

## [1.182.11] — 2026-06-01

### Fixed

- (v1.182.5) framework findings sweep — 19 F + 3 D (#1068)

## [1.182.10] — 2026-06-01

### Fixed

- (#1064) validate-gate.sh PROJECT_ROOT four-tier resolution (#1065)

## [1.182.9] — 2026-06-01

### Changed

- (CLAUDE.md) consult framework docs first + file framework bugs upstream (#1060)

### Fixed

- add SKILL.md backing bare /gaia slash command (#1061)

## [1.182.8] — 2026-06-01

### Fixed

- (#1051,#1052) config-validator strictness + reconciler 'section: {}' (#1055)

## [1.182.7] — 2026-06-01

### Fixed

- (#1047) add sprint_review.frontend_commands map (#1049)

## [1.182.6] — 2026-06-01

### Changed

- remove legacy gaia-public/docs/ tree + cruft sweep (#1044)
- remove legacy gaia-public/_memory/ tree (post) (#1042)

## [1.182.5] — 2026-06-01

### Changed

- promote staging to main — sweep

### Fixed

- (v1.182.4) framework findings sweep — 22 F + 3 D (#1039)

## [1.182.4] — 2026-06-01

### Changed

- 44 bats covering findings + 5 doc gaps

### Fixed

- (ci) mark merge_3deep as private (_merge_3deep) for the coverage gate
- (ci) bats regression fallout from / + fixture
- (low) init/yaml-editor/canonical-filename + SKILL prose
- (med) full layout retrofit + readiness-report generator
- (med) brownfield doctor/grype/resolve/render + ci-setup generator
- (high) sprint-state.sh review→closed requires Val sentinel
- (high) bundle Sarif.Multitool via .NET SDK + sarif entrypoint

## [1.182.3] — 2026-05-31

### Changed

- (med) gaia-tools image docs + 48 bats for fixes

### Fixed

- (ci) orchestration-warning regression test guards against the fix-class
- (med) pipeline + dashboard + init cleanup (LOW)
- (high) brownfield runner-aware dispatch (sarif-merge)
- (high) docker image rebuild — 6 build-blockers + sarif-multitool
- (high) three bash 3.2 regressions from the prior sweep

## [1.182.2] — 2026-05-31

### Changed

- cross-platform portability matrix + 59 bats covering fixes

### Fixed

- (ci) two test fallout fixes from (dispatches verb)
- (ci) collapse sprint-plan init to single line for regex match
- (high) doctor ANSI + bridge counts + sprint dates + state-machine + sprint flag
- (high) brownfield wire-up — grype/syft dispatch + yolo carve-out + template
- (med) init platform vocab adds server/backend + gitignore back-fill
- (high) bash 3.2 portability across deterministic-tools chain

## [1.182.1] — 2026-05-30

### Changed

- close + html doc gaps

## [1.182.0] — 2026-05-30

### Added

- (brownfield) flip deterministic-tools defaults to on
- (runner) docker dispatch for tier-2 adapters + `/gaia-doctor --install --docker` (the docker mode for the READ-ONLY check is config-driven via `brownfield.tools.runner: docker`, NOT a `check-tools.sh --docker` flag)
- (tools) gaia-tools OCI image bundling tier-2 scanners

### Changed

- 44 bats covering fixes
- 29 bats covering docker runner end-to-end

### Fixed

- (skills,scripts) med + low + d-gap batches
- (high) zero-config seed + bash guard + labels + bridge
- (doctor) stack parse + tier promotion + pip + sarif

## [1.181.0] — 2026-05-30

### Added

- (doctor) /gaia-doctor preflight tool readiness scan

### Changed

- 32 bats covering fixes

### Fixed

- register brownfield as managed-elsewhere + x-no-auto-hydration
- ci regressions round 2
- ci regressions from sweep over-correction
- (skills) canonical config-path sweep across skill md + scripts
- (low) /gaia-config-brownfield + templates + dev/sprint/trace polish (LOW batch)
- (med) bash 3.2 + ledger + DoD + dep-gate + retro paths + resolver + schemas
- (high) bridge + zero-config + headless platform + tier

## [1.180.10] — 2026-05-30

### Changed

- 23 bats covering drift closures

### Fixed

- mark migrate helper internals private
- (test-artifacts) per-story mirror layout via shared resolver (drift 2)
- (adversarial) write to adversarial/ subdir per (drift 1)

## [1.180.9] — 2026-05-29

### Changed

- (skills) add Operator Quickstart to dev-story + review-all + sprint-review (D6)

## [1.180.8] — 2026-05-29

### Changed

- 32 bats covering fixes
- update 2 tests that asserted the pre-fix behavior
- cover each fix + add SKILL.md↔script contract-drift sweep guard

### Fixed

- (trace) keep anchor literal in coverage formula
- (skills,agents) ui-present + stack-detect + pytest + trace + sprint-activate
- (skills) brownfield gates + envelope hash + project-root + create-story reg
- (brownfield,schema) brownfield setup greenfield-degrade + schema.yaml v2.0 (F1, F3)
- contract-mismatch sweep across 7 SKILL.md ↔ script pairs
- integrate the Test Execution Bridge into dod-check + locate stories

## [1.180.7] — 2026-05-28

### Changed

- troubleshooting/FAQ page + bats sweep-discipline guard

## [1.180.6] — 2026-05-28

### Changed

- update no-layout assertion for expanded format
- update gaia-trace error-message assertion for the expanded format
- cover each fix + add SKILL.md path-drift sweep-discipline guard

### Fixed

- heading placeholder, brittle regexes, slug freedom, error messages
- sweep stale artifact-path references across SKILL.md + agents docs

## [1.180.5] — 2026-05-28

### Changed

- align ci-finalize-gate + planning-vs-test taxonomy with the new contracts
- update tests that asserted the pre-refactor inline impls
- cover resolver project-root env precedence (fixture pattern)

### Fixed

- findings — shared artifact-path resolver + heading lib + gate
- broaden resolve-artifact-path project-root resolution
- ci-setup checklist default, delivered default, dod build/lint parity
- unblock create-arch threat-model gate in the pre-sprint phase
- centralize heading_present into one shared lib
- route artifact-path consumers through a shared resolver

## [1.180.4] — 2026-05-27

### Fixed

- (statusline) self-heal the installed runtime against the active plugin

## [1.180.3] — 2026-05-27

### Fixed

- (statusline) clear the update arrow once installed catches up to latest

## [1.180.2] — 2026-05-27

### Fixed

- (statusline) show staged/unstaged line-change counts instead of a dirty '*'
- (statusline) split rate-limit windows + per-window reset countdown
- (statusline) show bare model name, strip the context-window suffix
- (statusline) true green→amber→red gradient for the context-% bar + number

## [1.180.1] — 2026-05-27

### Fixed

- single-source review-report path resolver + per-story reviews/ producer migration
- (docs) doc-clarity + skill fixes
- (planning) complete prd/ux templates + init developer-experience gaps
- (sprint) unblock next-sprint init after close + add sanctioned sprint_id setter
- (reviews) close api-review + infra-design rubric gaps
- (agents) use the canonical plugin-root var in agent memory-loader headers
- point taxonomy producers at the planning-artifacts canonical home
- wire per-story layout into un-migrated story-file consumers

## [1.180.0] — 2026-05-27

### Added

- planned→active readiness gate (#977)
- gaia-create-story --for-sprint batch materializer (#976)
- sprint-plan selects from backlog (column-sourced dependency lint) (#975)
- add the planned sprint state to sprint-state.sh (#974)
- single-source review-report paths + verdict-line parser (#973)
- formalize the date-suffix convention + latest-by-date resolver (#972)
- planning-vs-test artifact taxonomy migration + consumer repoint (#971)
- per-epic story nesting + three-tier resolver fallback (#969)
- redefine SM capacity check on agent-native measures (#968)
- dual-track estimation — points + agent-wall-clock (#967)
- throughput-telemetry derivation layer + /gaia-history skill (#966)
- phase 4b reconciliation pass — demote reachable file-only findings (#957)
- phase 4b cross-stack warning emission + scope respect (#956)
- per-stack dead-code adapters (go deadcode + python vulture + jvm spotbugs) (#955)
- sbom completeness assertion with per-ecosystem carve-outs (#954)
- detect-signals stacks[].path proposal/audit mode (opt-in) (#953)
- orchestrator per-stack file-list intersection (path x paths x excludes) (#952)
- grype DB trust-boundary enforcement (max-age + checksum + drift reject) (#951)
- wire sarif_merge telemetry via shared writer (#950)
- wire pre_warm telemetry via shared writer + harden telemetry writer (#949)
- cross-tool finding dedup contract (dual dedup keys) + telemetry writer (#948)
- sarif Multitool merge as Phase 7 pre-processor — core (#947)
- brownfield Phase 3 pre-warm script (cdxgen + Grype DB) — core (#946)
- stacks[] 4-field schema delta + /gaia-init questionnaire + /gaia-config-stack editor (#945)

### Changed

- retire legacy _memory/ support — .gaia/ is the only tree (#983)

### Fixed

- val-sidecar routes on .gaia layout, not memory-subdir existence (#982)
- resolve 21 live findings across format/contract/a11y/housekeeping (#980)
- scaffold writes the nested per-story path (close AC1 gap) (#970)
- sprint-setup lifecycle gates honor strategy/+sharded placements (#964)
- framework findings — 26 live bugs across 5 bundles (#961)
- reconcile reachable-set via slurpfile + union multi-callgraph entry_points (#958)

## [1.179.0] — 2026-05-27

## [1.178.0] — 2026-05-26

## [1.177.0] — 2026-05-26

## [1.176.2] — 2026-05-25

### Fixed

- (pr-b) 6 script-behavior medium findings (#941)
- (pr-a) 13 quick-fix medium/low findings (#940)

## [1.176.1] — 2026-05-24

### Fixed

- bundle 10 high findings (#936)
- bundle 7 high findings (#935)
- distribute traceability gate to dev-story (minimal) (#934)
- review parent-write paths use .gaia/ canonical (critical) (#933)

## [1.176.0] — 2026-05-24

### Added

- (sprint-52) artifact-taxonomy cleanup + lifecycle ordering enforcement
- enforce lifecycle ordering across gaia skills
- group flat artifact files into purpose-named subdirectories
- add bats fixtures for decision and DOCUMENT path

### Fixed

- relocate review evidence to .gaia/state/review/ and strip gaia- prefix
- (sprint-52) unbreak existing bats suites after sprint-52 wiring
- skip lifecycle gates when no upstream artifacts present

## [1.175.0] — 2026-05-24

### Added

- wire Credential-isolation bats audit + permanent CI guard (#925)
- wire Custom adapter discovery + shadowing + `--strict-bui (#922)
- wire `static-site` adapter with 6-provider dispatch + cdn (#921)
- wire `github-releases` + `container-registry` adapters (#920)
- wire `claude-marketplace` + `npm` + `pypi` + `homebrew` a (#919)
- wire Adapter contract enforcement + envelope shap (#918)
- wire Pre-publish gates (CI green + manifest version match (#916)
- gaia-publish five-step orchestrator skeleton + happy path (#914)
- migration safety net (.config-stale + /gaia-config-validate warn) (#913)
- phase 5 routing + deploy-checklist publish-readiness (#906)

### Fixed

- address Code Review findings C1+C2 (#926)
- address Code Review findings C1+C2+W1 (third pass) (#924)
- address Code Review findings C1+W1+W2+W3 (#923)
- drop dead pom.xml alternative (shellcheck SC2221/SC2222) (#915)

## [1.174.0] — 2026-05-23

### Added

- gaia-config-distribution section editor (#903)
- distribution.manifest path canonicalization (#901)
- distribution section schema + 10-channel registry (#899)
- environments[].kind discriminator + resolver + default semantics (#898)
- wire backup integrity (sha256 manifest) + retention tutorial (#897)
- wire auto-rename migration flow with AskUserQuestion (#895)
- wire template_overrides interpreter + disable-allowlist (#892)
- wire Protected-jobs assertion script (#891)
- wire Overlay stitching engine (jobs + steps) (#889)
- wire Prefix-detection helper + regen contract (#888)

### Changed

- merge main into staging — resolve test-strategy finalize conflict

### Fixed

- yara test-report bundle (bugs 1,2,3,7,8,9,11,12,13,15,16) (#908)
- epic-dir naming convergence (bug 18 high) (#907)
- config-hydration fail-safe (bug 21 critical) (#905)
- 5 HIGH-severity bugs from YARA test report (#902)
- correct SKILL.md vs config-yaml-editor.sh API divergence (code-review C1+C2) (#904)
- correct malformed YAML required arrays in 7 publish-* schemas (#900)
- document AskUserQuestion orchestration + Y-branch regen step (code-review C1+C2) (#896)
- close AC3 validate-side + AC8 config-show extension (code-review C1-NEW, C2-NEW) (#894)
- wire template_overrides interpreter into Sub-flow C (code-review C1) (#893)
- address code-review Critical findings — mktemp + YAML re-indent (#890)
- test-strategy gate + missing scripts + config-hydration (#885)

## [1.173.1] — 2026-05-22

### Fixed

- test-strategy gate + missing scripts + config-hydration (#885) (#886)

## [1.173.0] — 2026-05-22

### Added

- adversarial-reviewer agent (Sage) + wire 6 SKILL.md dispatches (#873)
- calibrate sgr-velocity-003 incidental-goal floor for completion-pass sprint shape (#839)
- add CI regression guard — path-migration-guard.bats with grep-allowlist
- fix release-bot .plugin-version drift; add lockstep guard
- stale-comment sweep in resolve-config.sh + validate-gate.sh
- derive review-summary-gen.sh CANONICAL_REPORT_RELPATHS from resolved variables
- triage class-b mixed-state scripts; fix sprint-status remediation hint
- retire migrate-stories-to-canonical-layout.sh to scripts/retired
- wire config-hydration.sh + gaia-help/SKILL.md into lib/gaia-paths.sh

### Changed

- sync main into staging (resolve v1.171.0 version-bump conflict) (#875)

### Fixed

- memory-sidecar paths canonical in SKILL.md prose (#882)
- 5 PRD-dogfooding bugs + minor checkpoint paths (#881)
- release-bot ARG_MAX failure on large commit ranges (#878)
- final polish — 3 missed display-string canonical refs (#870)
- residual canonical-path sweep — 234 lines / 105 files (#869)
- config templates + gaia-help.csv canonical-first (#868)
- class-1 scripts batch 3 — framework-wide closure (#867)
- class-1 scripts batch 2 canonical-first migrations (#866)
- class-1 script-side canonical-path migration (#865)
- caveat-files surgical canonical-path cleanup (#864)
- bulk SKILL.md canonical-path sweep (58 simple files) (#863)
- final 10-skill SKILL.md canonical-path sweep (#862)
- 9-skill SKILL.md canonical-path sweep (#861)
- research cluster SKILL.md canonical-path migration (#860)
- test-cluster scripts canonical-path migration (#859)
- test-cluster SKILL.md writes to legacy docs/ instead of .gaia/ (#858)
- gaia-brownfield writes to legacy docs/ instead of canonical .gaia/ (#857)
- gaia-meeting writes to legacy docs/ instead of canonical .gaia/ (#856)
- trace + threat-model write to legacy docs/ instead of canonical .gaia/ (#855)
- ux cluster writes to legacy docs/ instead of canonical .gaia/ (#854)
- epics cluster SKILL.md writes to legacy docs/ instead of canonical .gaia/ (#853)
- gaia-edit-prd writes to legacy docs/ instead of canonical .gaia/ (#852)
- arch cluster writes to legacy docs/ instead of canonical .gaia/ (#851)
- gaia-create-prd writes PRD to legacy docs/ instead of canonical .gaia/ (#850)
- gaia-init Phase 0 loses project_kind=claude-code-plugin signal (#847)
- 4 scripts default to legacy config/ on greenfield, creating rogue dirs (#844)
- 14 scripts default to legacy _memory/ on greenfield, creating rogue dirs (#841)
- gaia-init emits legacy _memory/ paths + path-migration-guard blanket (#837)
- statusline.sh unbound CACHE_TS on fresh install + SKILL.md refreshInterval (#836)
- repair 3 dogfooding findings from sprint-50 (#833)
- validate-against-schema.sh date crash + SKILL.md --full polish (#832)
- (staging) repair 28 bats failures from path-migration drift (#829)

## [1.172.0] — 2026-05-22

## [1.171.0] — 2026-05-22

## [1.170.0] — 2026-05-21

## [1.169.0] — 2026-05-21

## [1.168.0] — 2026-05-21

## [1.167.0] — 2026-05-21

## [1.166.0] — 2026-05-21

## [1.165.0] — 2026-05-21

## [1.164.3] — 2026-05-21

### Fixed

- complete path migration for 8 helper scripts
- complete path migration for 8 helper scripts
- printf -- escape for Findings-section bullets

## [1.164.2] — 2026-05-20

### Fixed

- opt gaia-create-story.bats out of proof-of-execution
- opt remaining bats suites out of proof-of-execution
- proof-of-execution gate on review-gate.sh + summary-gen + run-all-reviews

## [1.164.1] — 2026-05-20

### Fixed

- (yaml-resolvers) smart-fallback for .gaia/state/sprint-status.yaml

## [1.164.0] — 2026-05-20

### Added

- post-deprecation cleanup — write-boundary scoped + missed hook (#806)
- partial-4 — smart-fallback across 24 missed runtime helpers (#805)
- bulk legacy-path sweep — runtime helpers + AC6 fixture+bats (#804)
- cleanup — CLAUDE.md / README sweep + audit script + ADR cross-refs (#798)
- phase 4 — _memory/ migration with hash-manifest sentinel (#797)
- phase 3 — root-state files + custom/ relocation to .gaia/ (#796)
- phase 2 — docs/ rename to .gaia/artifacts/ + state extraction (#795)
- add gaia-paths helper + Phase 1 config migration + phase-exit gate (#794)
- (sprint-wiring) — wire /gaia-sprint-plan + /gaia-correct-course + /gaia-sprint-close for sprint-level edges (#788)
- (sprint-review) — Track B per-stack execution-review runner + threat-model mitigations (#787)
- (sprint-review) — /gaia-sprint-review skill scaffold (Mode A, Track A Val dispatch, composite verdict, UNVERIFIED bypass) (#786)

### Fixed

- (sprint-close) smart-fallback for .gaia/state + .gaia/memory + .gaia/artifacts (#809)
- (sidecars) smart-fallback for .gaia/memory/ in retro + val sidecar writers (#808)
- gaia-sprint-review/finalize.sh smart-fallback for .gaia/memory/ (#807)
- phase-exit-gate cumulative-target + rollback-scope defects + runtime sweep (#801)
- (sprint-review) manual-test defect bundle (-2/-4/-5) (#791)

## [1.163.0] — 2026-05-20

## [1.162.0] — 2026-05-20

## [1.161.0] — 2026-05-19

## [1.160.0] — 2026-05-19

## [1.159.0] — 2026-05-19

### Added

- wire /gaia-config-sprint-review + sprint_review project-config schema
- wire sprint-level state machine + goals field on sprint-state.sh

### Changed

- sync main v1.158.0 release-bump into staging
- add base sprint-review rubric for /gaia-sprint-review Track A

### Fixed

- check-deps.sh skips *-review-summary.md siblings
- check-deps.sh skips *-review-summary.md siblings
- classify sprint_review as managed-elsewhere; drop output-text grep
- allowlist + CRUD-disclaimer + ajv-tolerant regex
- coverage — list 5 new public functions in bats header
- emit_lifecycle_event call shape — sprint-level uses direct lifecycle-event.sh
- sprint-state.sh mktemp + bats fixture compat

## [1.158.0] — 2026-05-18

### Added

- document promote-PR squash-merge release-pipeline pitfall
- wire Add surface_type column and BLOCKED-severity finding (#773)
- add hotfix priority_flag enum + active-sprint injection (#772)
- wire Anchor release.yml commit-classification range on mos (#771)
- post-install Step 5 summary with canonical path + edit prompt (#768)
- add GAIA-MANIFEST-TEMPLATE sentinel + Layer 0 guard (#767)
- wire bridge-toggle Step 4 to inline manifest generator (#766)
- extract test-environment.yaml generator to scripts/lib helper (#765)
- relocate test-environment.yaml canonical path to config/ (#764)
- make bridge-toggle Step 4 option [b] actionable (#760)
- wire test-environment.yaml.example installation into V2 plugin (#759)

### Changed

- merge main into staging (resolve conflicts in favor of)

## [1.157.0] — 2026-05-18

### Added

- bridge-enable inline manifest + config/ relocation (#769)

## [1.156.0] — 2026-05-18

### Added

- publish bridge-toggle V2 plugin port to marketplace (#762)

<!-- v1.155.13 entry will be auto-generated by the release workflow from the commits below. -->

## [1.155.12] — 2026-05-18

### Fixed

- make warning_body private (coverage gate)
- cross-platform stat in bats test
- surface orchestration warning above Claude Code fold

## [1.155.11] — 2026-05-18

### Fixed

- gaia-meeting manual-test findings (6 patches)

## [1.155.10] — 2026-05-17

### Fixed

- mobile family honest diagnostic + platforms gate

## [1.155.9] — 2026-05-17

### Fixed

- three-phase a11y family gating consistency

## [1.155.8] — 2026-05-17

### Fixed

- gaia-fill-test-gaps strategy/ fallback

## [1.155.7] — 2026-05-17

### Fixed

- device-target clear writes bare section shape

## [1.155.6] — 2026-05-17

### Fixed

- bridge-toggle absent-key + resolver allowlist

## [1.155.5] — 2026-05-17

### Fixed

- gaia-test-run runner-invocation mapping
- gaia-test-run vocab + detection bundle

## [1.155.4] — 2026-05-16

### Fixed

- resolve-config.bats CWD-isolation in setup

## [1.155.3] — 2026-05-16

### Fixed

- gaia-test-gap-analysis schema-drift documentation

## [1.155.2] — 2026-05-16

### Fixed

- gaia-trace + sister skills test-artifact strategy-fallback

## [1.155.1] — 2026-05-16

### Fixed

- sister-skills sharded-PRD fallback
- gaia-trace sharded-PRD fallback

## [1.155.0] — 2026-05-16

### Added

- wire /gaia-triage-findings YOLO auto-apply — closes epic (#716)
- wire /gaia-dev-story YOLO Val on TDD phases (#715)
- wire /gaia-dev-story YOLO auto-run-reviews after merge (#714)
- wire /gaia-create-story YOLO wire-up (#713)

### Fixed

- extend test_plan_exists strategy/ alias

## [1.154.0] — 2026-05-15

### Added

- opt-in --auto-file flag for /gaia-retro action items (#709)
- check-deps.sh walks up to find implementation-artifacts root (#704)
- pr-create title-prefix guard + commitlint depth fix (#703)
- swap PostToolUse hook to ${CLAUDE_PLUGIN_ROOT} (#702)

### Changed

- plugin-cache refresh playbook + Step 14b advisory (#705)

### Fixed

- (staging) pr-create title-prefix bats tests build per-test git work tree (#710)
- helpful redirect for sprint-state inject --points (#708)
- extend type-guard to canonicalize_payload jq fallback path (#707)
- type-guard val-sidecar-write jq sort key (#706)

## [1.153.0] — 2026-05-15

### Added

- (e92-s2) enforce step 7 val-sidecar write via finalize sentinel (#699)
- (e92-s1) main-turn direct-write fallback for create-story spawn (#698)
- (e76-s22) wire dispatch-provenance-check into phase 7 save (#696)
- (e91-s3) two-stage path resolution in story-state scripts (#695)
- default-skip @hardware-dependent tests in plugin-ci (#693)
- populate .plugin-version + semver-tag persona_sig framework-wide (#692)
- deterministic parent-epic inference helper + step 8 pre-flight (#691)
- step 8 deferred-seed-brief mode + step_8_mode field (#690)
- setup.sh test-plan + traceability prereq gates + CLI (#688)
- anti-stub Then-clause for dispatch-verb ACs in /gaia-atdd (#686)
- completion-notes-deferral-scan helper + Val pattern + triage extension (#684)
- generalize assert-agent-envelope.sh with --expected-agent flag (#682)
- taxonomy SSOT foundation + loader + matchers + bats audit (#681)
- reconciler writes framework_version after successful apply (D8) (#680)
- gaia-config-* dogfooding bugs + enhancements bundle (D7) (#679)
- framework-wide /gaia-config-* SKILL.md drift sweep (D1+D2+D3) (#678)
- gaia-config-* wrong-section-name cluster fix (#677)
- dev-story workflow friction bundle (6 defects from (#670)
- wire `_detect_v1` custom/ v1-marker false positive — re (#669)

### Fixed

- (refresh-ground-truth) inline sidecar writability check (replace dir_writable gate)

## [1.152.0] — 2026-05-14

### Added

- promote + to release

## [1.151.0] — 2026-05-13

### Added

- sentinel-write writer shift to orchestrator (#664)

## [1.150.0] — 2026-05-13

### Added

- doc cascade + stale-flag registry static check (#662)
- ci suppression + GAIA_SKIP_VERSION_CHECK guard + bats suite (#661)
- gaia-help state-detection branch (Step 3a) — 4-state enum (#660)
- self-healing clear of framework-version-stale marker (#659)
- extract framework-version.sh from template-header.sh (#657)

## [1.149.0] — 2026-05-13

### Added

- dispatch gaia-migrate.sh exit-11 to gaia-reconcile-v2.sh (#648)
- retire greenfield-guard.sh + sweep call sites (#646)
- wire /gaia-infra-design hydration trigger for environments + ci_cd (#645)
- wire /gaia-create-arch hydration trigger for stacks + platforms (#644)

### Changed

- cascade v2-to-v2 reconciliation path into SKILL + manifests (#650)

### Fixed

- tighten /gaia-add-feature Val-dispatch contract (#649)

## [1.148.0] — 2026-05-13

### Added

- wire Bats anti-pattern check + SKILL.md changelog (#638)
- wire Migrate `/gaia-add-feature` Step 2 Val gate (LAST — (#637)
- wire Migrate `/gaia-dev-story` Steps 4 + 7b (#636)
- wire Migrate `/gaia-validate-story` Component 4 + `/gaia-f (#635)

## [1.147.2] — 2026-05-12

### Fixed

- (statusline) lower update-check TTL from 24h to 30min

## [1.147.1] — 2026-05-12

### Fixed

- (statusline) recompute update_available on every render against live version
- (statusline) trigger update-check fetcher from renderer + fix plugin.json path resolution

## [1.147.0] — 2026-05-12

### Added

- wire `project-config.schema.json` v2.0.0 — `config_phase
- shared config-hydration.sh helper (#620)

### Changed

- add canonical resolve-story-file.bats covering ..5 (#619)

### Fixed

- (statusline) match Claude Code's actual context_window schema + lower refreshInterval to 10s + lower rate-limits width threshold to 80

## [1.146.1] — 2026-05-12

### Fixed

- (statusline) rich theme is the runtime default + walk-up sprint-status.yaml resolution

## [1.146.0] — 2026-05-12

### Added

- (statusline) track active branch via PreToolUse + two-line layout + gradient context-bar

### Fixed

- (statusline) resolve GAIA version from plugin cache, drop unset CLAUDE_PLUGIN_ROOT path

## [1.145.0] — 2026-05-12

### Added

- shared resolve-story-file.sh helper + retrofit validate-story, fix-story, sprint-plan

### Changed

- coverage stub for resolve_story_file

### Fixed

- (statusline) suppress closed sprint_id in rich theme
- preserve docs-contract phrases in sprint-plan SKILL.md retrofit

## [1.144.0] — 2026-05-12

### Added

- shared resolve-story-file.sh helper + retrofit validate-story, fix-story, sprint-plan

### Changed

- coverage stub for resolve_story_file

### Fixed

- preserve docs-contract phrases in sprint-plan SKILL.md retrofit

## [1.143.0] — 2026-05-12

### Added

- wire orchestration-warning into 42 heavy-procedural and conversational skills (#599)
- gaia-shard-doc sub-shard directory preservation (option A) (#597)
- check-monolith-shard-sync.sh sub-shard directory awareness (#596)
- statusline rate-limits chunk (rich-theme-only) (#595)
- sprint-state.sh rollover + sprint-plan prior-close guard (#594)
- context-window progress bar (segment implementation) (#593)
- statusline git-dirty marker via PreToolUse hook (#592)
- statusline runtime staleness detection (marker + cache field) (#591)
- statusline smart-hiding — suppress empty MODEL/PROJECT chunks (#589)
- gaia-sprint-close skill — close + archive + lifecycle event (#588)

### Changed

- bats fixture for -10-5 drift-report closure (#598)

### Fixed

- toggle.sh --enable emits canonical {type, command, refreshInterval} (#590)

## [1.142.0] — 2026-05-11

### Added

- add silent-Val-bypass audit script + bats coverage (#585)
- add lossy-mode warning helper + yield-gate amendment (#584)
- strip context:fork + dual-mode runtime + framework gate (#583)
- classify all 146 SKILL.md files with orchestration_class (#582)
- document orchestration_class schema in skills README (#581)

### Fixed

- (statusline) read version from CLAUDE_PLUGIN_ROOT not in-tree repo

## [1.141.0] — 2026-05-10

### Added

- surface Val-PASSED stranded-ready stories in /gaia-sprint-status (#577)
- sprint auto-close detection (#576)
- plugin-namespaced subagent dispatch in skill prose (#574)
- substrate-replace stdout-sentinel yield with AskUserQuestion (#569)
- verify /33 AskUserQuestion amendment in PRD shard (#567)
- bats stdout-sentinel anti-pattern check + SKILL.md auto-mode clause (#566)
- add re-validation audit-trail bats day-1 self-test (#565)
- remove priority_flag next-sprint auto-setter from gaia-add-feature (#564)
- wire in-place amendment + traceability matrix rege (#563)
- bats anti-pattern check on assessment-doc emissions (#562)
- harden SKILL.md prose to forbid auto-judge and inline-Val patterns (#561)
- sentinel checkpoint primitive + AskUserQuestion precondition

### Changed

- verify user-as-attendee + row (#568)

### Fixed

- closeout-skill scanner hardening (recursive-glob + set -u guard) (#573)
- reword Step 2 anti-pattern warning to satisfy static check

## [1.140.0] — 2026-05-09

### Added

- gaia-statusline-enable and /gaia-statusline-disable toggle skills (#556)
- background update-check fetcher + 7d stale-fence (#555)

## [1.139.0] — 2026-05-09

### Added

- mirror per-story status into per-epic shard atomically
- close subagent dispatch contract for /gaia-meeting (#549)
- script-side yield-gate enforcement with YIELD-STOP sentinel (#548)
- wire No-fabricated-user-turns invariant (#547)
- wire /gaia-init Step 2.2 project-shape enum relabel + plug (#546)

### Changed

- name new public functions in coverage anchors

### Fixed

- teach validate-gate.sh traceability_exists to accept strategy/ placement (#550)

## [1.138.0] — 2026-05-08

### Added

- interactive checkpoint mode for /gaia-meeting (#541)

### Changed

- retire stale -release-cut-readiness.bats (#543)

## [1.137.0] — 2026-05-08

### Added

- wire guardrails and cost-reporting refinements (#535)
- add eight non-decide modes with default invitees + bias plumbing (#534)
- scratchpad pin + auto-organized extraction (#533)
- close-review + action-items v2 + memory write-through + dual-schema routing (#532)
- wire Research phase + cite-or-flag + raise-hand — sideca (#531)
- migration script — backfill legacy flat stories + flat story-index.yaml (#530)
- make all story-file readers recursive (#528)
- transition-story-status.sh — write per-epic story-index.yaml (#527)
- wire `/gaia-create-story` — write to canonical nested pa (#525)
- scaffold /gaia-meeting seven-phase peer-to-peer skill
- lift epic-slug resolver into a shared script (#523)

### Fixed

- (tests) bump version-pinned literals after v1.136.0 release (#538)
- scaffold-story frontmatter token gap and gaia-atdd recurring quirks (#536)
- (gaia-run-all-reviews) resolve canonical-nested story paths (#526)

## [1.136.0] — 2026-05-07

### Added

**Sprint-39** (117 pts, 22 stories, 100% completion + 100% velocity + 100% first-pass review rate). Two epics shipped end-to-end: Plugin Project Shape (16 stories, 88 pts) + Plugin Distribution (6 stories, 29 pts).

- **Plugin Project Shape** — GAIA can now be authored as a Claude Code plugin.
 - add `project_kind` field to project-config schema and resolver (#498)
 - add claude-code-plugin stack file (#499)
 - tri-state tool-availability probe (#500)
 - sub-rubric loader pipeline migration with byte-identical contract test — high-risk XL (#501)
 - Tier 1 `plugin-code` sub-rubric (#502)
 - Tier 1 `plugin-security` sub-rubric (#503)
 - Tier 1 `plugin-frontmatter-validator` adapter (#504)
 - Tier 1 `plugin-manifest-validator` adapter (#505)
 - `/gaia-init` option 6 — Claude Code plugin (#506)
 - mobile dual-path coexistence amendment — docs-only
 - Tier 2 shellcheck adapter (#507)
 - Tier 2 bats adapter dual-mode with day-1 spike fallback — high-risk (#508)
 - Tier 2 jsonschema, markdownlint, yamllint adapters (#509)
 - Tier 2 `plugin-test` sub-rubric (#510)
 - Tier 2 `plugin-qa` + `plugin-nfr` sub-rubrics (#511)
 - plugin CI template + bats-budget-watch + brownfield detection + plugin-aware `/gaia-trace` — high-risk XL (#512)
- **Plugin Distribution** — marketplace publication chain end-to-end.
 - `marketplace-publish` adapter (#513)
 - `distribution.channels[]` schema (#514)
 - `/gaia-deploy` `health_check.mode: skip` (#515)
 - `/gaia-deploy` `deployment.adapter` dispatch (#516)
 - `/gaia-deploy` empty `smoke_suites` handling with manual-checklist evidence (#517)
 - `plugin-versioning` semver rubric + `adapter.schema.json` enum hygiene (#518)

### Fixed

- (skills) correct project-config.yaml path resolution in /gaia-config-* editors (#497)

### Changed

- (ci) commitlint: ignore historical `release:` and `Merge ...` subjects so resolution-merge PRs aren't blocked by commits already on main (#520)
- (ci) commitlint: limit linting to PR HEAD via `commitDepth: 1` (#520)
- merge origin/main into staging — resolve sprint-39 / PR #519 conflicts (#520)

### Maintenance

- 22 distinct stories shipped across one sprint; 21 squash-merge feature commits (#498–#518) + #497 path-fix + #520 fixup PR.
- Three high-risk stories landed without spike fallback. The MITIGATION 4 prerequisite gate (contract.bats green before ship) worked as designed.
- Sprint-envelope discipline restored at 117 pts after sprint-36→37→38 expansion (73 → 174 → 271 pts).
- 33 findings triaged into 17 backlog stories (15 new TDs, 2 dedup'd into existing). 7 retro action items captured.

## [1.135.0] — 2026-05-06

### Added

- **Sprint-37** (174 pts, 34 stories): GAIA Review System v2 foundation + critical-gaps + configuration system + naming reorg
 - Foundation: review-common shared library, agent-overlay.sh, verdict-resolver.sh parameterization, tool-availability-probe.sh three-state probe, /gaia-review-all composite verdict GATING , gaia-security-review V2 reference migration, evidence-judgment-parity bats across 12 verdict-producing skills
 - Critical Gaps: /gaia-review-test Phase 3A scripts (smell-detector, flakiness-analyzer, fixture-analyzer, tag-conformance-detector), /gaia-test-automate skeleton-fix + placeholder-test-detector + coverage-delta verdict input, /gaia-review-qa Phase 3C TC generation + project-config-driven test execution, /gaia-review-security privacy/data-protection scanners (PII detector, data-handling lint, retention-policy check)
 - Configuration System: project-config schema extension (11 new top-level sections), layered rubric loader + rubric-merger.sh + rubric.schema.json, six base rubrics + nine regime rubrics (GDPR/HIPAA/PCI-DSS/SOX/CCPA/SOC2/ISO-27001/WCAG-AA/WCAG-AAA)
 - Naming & Reorg: 8 review commands renamed to gaia-{verb}-{noun} canonical form with one-sprint deprecation aliases, /gaia-review-a11y three-phase reorganization, /gaia-test-strategy collapse, utility reviews wired as sub-routines, /gaia-perf-deepdive anytime variant rename
- **Sprint-38** (271 pts, 48 stories): Tool Adapter Framework + Configuration UX + Action Skills + Deployment-Phase + Mobile Platform + Polish
 - Tool Adapter Framework: adapter pattern formalization (adapter.schema.json + run-contract), 5-tool migration (Semgrep/gitleaks/radon/gocyclo/eslint-plugin-sonarjs) + backward-compat aliases, SonarQube adapter (container profile), OWASP Dependency-Check adapter, /gaia-list-tools + /gaia-tool-info + /gaia-validate-rubric query skills, probe-state-to-check-status helper
 - Configuration UX: /gaia-init greenfield conversational setup, /gaia-brownfield detection-driven config extension, /gaia-config-* editor family (env/test/tool/compliance/stack/rubric/show/validate), /gaia-config-ci --regenerate backup-and-prompt UX
 - Action Skills: /gaia-test-run manual any-environment runner, /gaia-test-automate sub-commands (--status/--add-scenario/--scaffold), custom-scenario tracking, per-stack tag conventions + tag-conformance-detector
 - Deployment-Phase Skills: /gaia-test-e2e (Playwright + Cypress), /gaia-test-perf (k6 + Lighthouse), /gaia-test-dast (OWASP ZAP), /gaia-test-a11y (axe-core + pa11y + Lighthouse), /gaia-deploy Pattern A skill
 - Mobile Platform Support (11 stories): project-config schema extension (platforms + device_targets), four mobile stacks (swift/kotlin/react-native/flutter), base mobile.json + sub-rubrics, apple-app-store + google-play-store + COPPA regime rubrics, seven mobile static adapters, /gaia-review-mobile skill, mobile dynamic adapters + device-farm dispatch (detox/maestro/appium/xcuitest/espresso + Firebase/BrowserStack/Sauce Labs), /gaia-test-mobile-e2e + /gaia-test-device-matrix, /gaia-config-platform + /gaia-config-device-target editors
 - Polish: BOUNDARIES.md top-level scope-edges document, parity bats per skill, persona-overlay agent-wiring documentation, framework README updates

### Fixed

- gaia-dev-story promotion-chain ABSENT false-flag — config-discovery ladder mirrors resolve-config.sh
- post-step push-verification added to /gaia-dev-story finalize
- story-template enforces 3-column Review Gate at validation
- dev-story tooling cleanup — transition-story-status path fixes, sharded-layout resolver, EXIT/INT/TERM trap, orphan-tmp sweep, lint-err tempfile registration
- document non-git docs/ workspace + degrade git ops gracefully
- docs reorganization continued — H3 sub-sharding, code-block-aware H2 detection, classify legacy files, type-table polish, reconcile, monolith-vs-shard sync contract, cascade-skill auto-reshard, broken markdown link cleanup
- (CI) bump bats-tests timeout 5m → 8m to absorb sprint-37/sprint-38 suite growth (3300+ tests)

### Maintenance

- 60 distinct stories shipped across two sprints; 65 individual feature commits + 5 hotfix PRs (#419, #427, #433, #455, #477)
- Tech-debt resolved: 18 items closed across both sprints (sprint-37: 12, sprint-38: 6); debt ratio reduced from 18% (sprint-36 end) to 13% (sprint-38 end)

## [1.134.1] — 2026-05-04

### Fixed

- accept legacy epics/index.md sharded layout in validate-gate.sh

## [1.134.0] — 2026-05-03

### Added

- teach validate-gate.sh to accept sharded planning-artifact layouts (#408)
- add inject subcommand to sprint-state.sh (#405)

### Fixed

- substitute {project-root} placeholder in v1->v2 migrator (#406)
- add placeholder-detection guard to resolve-config.sh (#407) — defense-in-depth companion to ; auto-classifier missed this entry because the squash commit's title didn't conform to Conventional Commits prefix; manually added.

### Maintenance

- (chore) remove misfiled story artifacts and {project-root} shim (#404) — sprint-36 cleanup of two production incidents from the {project-root} placeholder bug; companion to the four fixes above.

## [1.133.0] — 2026-05-03

### Added

- add sidecar schema-drift detection to gaia-migrate (#398)
- extend dead-reference-scan allowlist for skill setup.sh / finalize.sh (#394)
- extract safe_grep_log shell helper (#393)
- absorb severity rubric format into gaia-code-review-standards (#392)
- migrate gaia-performance-review to seven-phase Evidence/Judgment template (#391)
- migrate gaia-test-review to seven-phase Evidence/Judgment template (#390)
- migrate gaia-test-automate to hybrid seven-phase + template (#389)
- migrate gaia-qa-tests to seven-phase Evidence/Judgment template (#388)
- migrate gaia-security-review to seven-phase Evidence/Judgment template (#387)
- resolve-config.sh --all batch mode + session-scoped cache (#384)
- require reproduction snippet in triage findings (#383)
- wire Fix workspace-guard hole in e45-s8-adr-finalize-che (#382)
- wire Refresh C9-FIXTURE-fake.md frozen-date li (#381)
- add claude-opus-4-7 to _SCHEMA.md model enum (#379)
- slugify.sh --help emits canonical Usage block (fix (#378)
- (e65-s1) review-skill template foundation with shared scripts, schema, and severity rubric (#377)

### Changed

- sweep legacy _memory/tier2-results paths and document Step 14 (#397)
- document bun test:bats vs bare bats fallback

### Fixed

- dedup story-file resolver matches by realpath (#401)
- support epic-grouped story file layout (#400)
- tighten dod-check.sh test resolver and subtask scope (#396)

## [1.132.0] — 2026-04-29

### Added

- (create-story) thin-orchestrator rewrite + e2e + token-savings benchmark (#374)
- (create-story) migrate SKILL.md + setup.sh to resolve-config.sh (#366)
- (create-story) add scaffold-story.sh + bats (#363)
- (create-story) add append-edge-case-tests.sh + bats (#362)
- (create-story) add append-edge-case-acs.sh + bats (#361)
- (create-story) add validate-frontmatter.sh + bats (#360)
- (create-story) add validate-ac-format.sh + bats (#359)
- (create-story) add validate-canonical-filename.sh + bats (#358)
- (create-story) add generate-frontmatter.sh + bats (#357)
- (create-story) add next-story-id.sh + bats
- (create-story) add deterministic slugify.sh and bats coverage (#355)
- pin validator.md model to claude-opus-4-7 + document Val opus-pin contract
- pin model claude-opus-4-7 + effort high in 10 Val-dispatching skills (#353)
- add four flat artifact-path keys to project-config.yaml (#351)
- wire gaia-create-story Step 4 to read sizing_map for points derivation (#350)
- add sizing_map block to project-config.yaml + reclassify in MIGRATION (#349)
- wire Dev-story tooling quirks cleanup (#345)
- (dev-story) rewrite gaia-run-all-reviews skill as thin orchestrator with --force flag (#342)
- (dev-story) wire script invocations into SKILL.md Steps 1/10/11 (#341)
- (dev-story) review-runner.sh true orchestration harness (#339)
- (dev-story) add pr-body.sh and commit-msg.sh (#336)
- (dev-story) add promotion-chain-guard.sh and check-deps.sh (#335)
- (dev-story) add tdd-review-gate.sh decision script (#334)
- (dev-story) add story-parse.sh and detect-mode.sh (#331)
- (agents) add tdd-reviewer fork-context subagent (#330)

### Changed

- (e38-s1-reconcile-risk) migrate CATALOG fixture to per-test TEST_TMP path (#371)
- (retro) swap action-items-increment.sh for shared writer delegation (#370)
- (skills) reconcile action-items.yaml path to planning-artifacts (#369)
- (resolve-config) replace frozen-date literals with sentinel (#368)
- (config) document four artifact-path keys in migration doc (#367)
- (skills,claude-md) add status-edit discipline critical rule (#365)
- bats coverage for the four artifact-path keys (#352)
- delete update-story-status.sh deprecation wrappers (#348)
- update bats tests for wrapper removal (#347)

### Fixed

- (dev-story) close ac4 integration smoke gap (e57-s8) (#344)
- (dev-story) close ac5 absence-assertion gap (e57-s8) (#343)

## [1.131.0] — 2026-04-28

### Added

- (dev-story) step 6b conditional-check advisory hints (#325)
- (dev-story) auto-reviews YOLO-only step 16 + 4 helper scripts + bats coverage (#323)
- (dev-story) val-in-tdd single post-refactor pass (#322)
- (dev-story) atdd gate + plan-structure validator + design-provider graceful-degrade (#321)
- (dev-story) non-YOLO three-option planning gate (approve/revise/validate) (#320)
- (dev-story) yolo val auto-validation loop with 3-iter cap and audit file (#319)
- (dev-story) hard-halt planning gate via AskUserQuestion (#317)

### Changed

- (yolo) add ..5 conformance bats for disambiguation guard (#324)

### Fixed

- (dev-story) emit step6b_gate stderr log + extend bats coverage

## [1.130.0] — 2026-04-28

### Added

- (create-story) add YOLO param + non-YOLO [u]/[a] routing prompt (#311)
- (create-story) restore V1 edge-case pipeline Steps 3b/3c/3d (#310)
- (create-story) conditional ux-designer routing + parallel spawn (#309)
- (scripts) unified transition-story-status.sh (#308)

## [1.129.0] — 2026-04-27

### Added

- (teach-testing) operationalize JIT discipline + progressive gating
- (mobile-testing) add 90% device coverage rule and cloud config
- (scripts) producer-side token_estimate emit for val auto-fix loop
- (skills) canonical document-rulesets for Phase 1 artifact types (#289)
- (skills) inline-ask + scan-depth doc in /gaia-index-docs (#287)
- (skills) inline confirm + slug algorithm in /gaia-merge-docs (#286)
- (skills) inline-ask on empty arguments in /gaia-shard-doc (#285)
- (skills) inline-ask + Next-Steps clarification in /gaia-summarize (#284)
- (skills) per-dimension justification + migration trigger in /gaia-nfr (#283)
- (skills) empty-context fallback interrogation in /gaia-problem-solving (#282)
- (skills) severity prompt + rule table + fallback warning in /gaia-fill-test-gaps (#281)
- (skills) explicit WCAG-level prompt + criterion mapping in /gaia-a11y-testing (#280)
- (skills) inline AC linkage + pinned schemas in /gaia-test-gap-analysis (#279)
- (skills) brownfield test-env pause + per-subagent scan diagnostics (#278)
- (skills) add threat-model linkage to /gaia-review-security (#277)
- (skills) plumb threat-model context into Zara dispatch (#276)
- (skills) restore Val gate + assessment-doc in /gaia-add-feature (#275)
- (skills) add /gaia-innovation native skill (#274)
- (skills) add /gaia-design-thinking native skill
- narrow product-brief INDEX_GUIDED scope to brainstorm
- add /gaia-product-brief plugin template and analyst assignment
- restore /gaia-create-ux Import mode + read-only audit (#270)
- restore /gaia-create-ux Generate mode + audit
- readiness-check priority/schedule + compliance + self-contradiction (#268)
- document /gaia-adversarial Step 4 invocation contract
- add /gaia-ci-setup schema validation retry loop (#266)
- add /gaia-create-arch tech-stack pause + ADR sidecar write
- add /gaia-edit-test-plan orchestrator trigger inheritance
- add /gaia-atdd batch mode, red-phase, and graceful exit
- add / scope-boundary regression test
- add token-budget verification harness
- document Val auto-fix iteration log format and witness
- wire Val auto-review into 3 Phase 3 Testing artifact skills
- wire Val auto-review into 6 Phase 3 Solutioning artifact skills
- wire Val auto-review into 3 Phase 2 + product-brief skills
- wire Val auto-review into 4 Phase 1 artifact skills (#252)
- auto-save session memory at finalize for 24 Phase 1-3 skills (#251)
- static `## Next Steps` sections for 10 lifecycle skills (#250)
- declare discover-inputs strategy on 6 lifecycle skills
- quality gates pre_start/post_complete in setup.sh/finalize.sh
- yolo mode contract helper + framework lint
- open-question detection helper + wire into 18 skills
- add SIGINT/SIGTERM trap handler to gaia-migrate.sh
- port /gaia-test-framework + /gaia-atdd + /gaia-ci-setup checklists to V2
- port /gaia-edit-test-plan and /gaia-test-design checklists to V2
- port /gaia-readiness-check 65-item checklist to V2
- port /gaia-infra-design 25-item checklist to V2
- port /gaia-threat-model 25-item checklist to V2 (#235)
- port /gaia-create-epics 31-item checklist to V2 (#234)
- port /gaia-edit-arch 25-item checklist to V2
- port /gaia-create-arch 33-item checklist to V2
- port /gaia-create-ux 26-item checklist to V2
- port /gaia-create-prd 36-item checklist to V2
- port /gaia-product-brief 27-item checklist to V2
- port /gaia-tech-research 22-item checklist to V2
- port /gaia-domain-research 22-item checklist to V2
- port /gaia-market-research 28-item checklist to V2
- port /gaia-brainstorm 24-item checklist to V2
- gaia-resume JSON consumption contract
- checkpoint failure-mode handling (corruption, partial writes)
- wire checkpoint writes into 8 Phase 3 Testing skills
- wire checkpoint writes into 8 Phase 3 Solutioning skills
- (checkpoint) wire write-checkpoint.sh into Phase 2 skills
- (checkpoint) wire write-checkpoint.sh into Phase 1 skills
- (checkpoint) add write-checkpoint.sh schema v1 helper
- (release) automate plugin release on staging-to-main merge

### Changed

- (skills) review-deps runtime-first ordering + tier collapse
- (skills) perf-testing baseline mandate + CRP techniques
- (skills) memory-hygiene token recovery + cross-agent matrix
- (skills) ci-edit cascade targets + failure surfacing
- (skills) performance-review percentiles + file logging
- (skills) project-context TRUNCATED marker + inference
- (skills) document-project manifest entries + counts
- (skills) changelog version validation + excluded commits
- (skills) refresh-ground-truth budget check + entry schema
- (skills) editorial-structure doc-type conventions
- (skills) document editorial-prose default save behaviour
- (sprint-state) add wrapper-sync invariant bats test
- allowlist V1 checkpoint deletion plan fixture in dead-reference-scan
- add V1 checkpoint deletion plan + sunset window
- scrub V1-engine references from fixture for guard
- pin canonical finalize-checklist.sh contract in
- add bats wall-clock budget-watch invariant
- implement Val auto-fix loop pattern
- formalize /gaia-val-validate upstream integration contract
- add direct unit tests for canonical_states_hint and assert_canonical_state
- complete public-function coverage signal
- add coverage signal for resume-discovery.sh public functions
- (bats-tests) bump job timeout from 2m to 5m for growing bats suite
- consolidate per-skill step-count tests to fit 2-min CI cap
- (checkpoint) declare coverage signal for helper functions
- (checkpoint) harden AC-EC7 PATH isolation for Linux CI
- (changelog) note pivot to PR-based release model

### Fixed

- (skills) scrub legacy core/engine ref from refresh-ground-truth
- (tests) stabilize flaky perf test (#290)
- (skills) align tech-research artifact_type slug with filename (#288)
- rename contract heading to avoid Step-N count inflation
- keep gaia-create-arch checkpoint count at 13 (sub-steps no-emit)
- replace BSD/mawk-incompatible awk word boundaries with portable form
- skip test-plan.md row checks when project-root is unavailable
- seed brainstorm fixture in audit and e2e harnesses
- mark yolo-lint internal helpers private
- mark detect-open-questions internal helpers private
- sprint-state transition emits canonical enum hint and guards writers
- tighten sprint-state reconcile glob to require story frontmatter
- scrub legacy-engine path refs from finalize.sh comments
- make finalize.sh opt-in and tests self-contained
- (checkpoint) scrub workflow.xml reference from write-checkpoint.sh header

## [1.128.0] — 2026-04-23

### Added

- (release) pivot release.yml to PR model

## [1.127.2] — 2026-04-23

### Added

- Release automation pipeline . The first automated release will land in v1.128.0.

### Changed

- **Release-pipeline amendment (2026-04-23):** `release.yml` pivoted from direct-bot-push to a PR-based model. Branch protection on `main` requires PR + status checks, which the original direct-push design could not satisfy. The workflow now has two modes — `prepare` (opens a `release/vX.Y.Z` PR on qualifying commits to main) and `publish` (cuts tag + GitHub Release when the release PR merges). Manual work per release: one click to merge the release PR.
- **2026-05-13 — squash-merge interaction with `release.yml`:** observed that staging→main PRs merged via `--squash` collapse the underlying `feat(...)` commits into a single squash commit whose subject ("staging → main: ...") fails `classify-commits.js`'s Conventional Commit regex. Result: `bump_size=none` and no release PR opens. Workaround until `merge.sh` is changed to use `--merge` for staging→main: cut a recovery PR with a `feat:` subject + a path change under `plugins/gaia/**` to re-trigger the `prepare` job. Follow-up story to wire `merge.sh` for `--merge` on staging→main.
- **2026-05-14 — empty-commit publish-trigger interaction with path-filtered `release.yml`:** during the v1.152.0 republish recovery, observed that empty commits (used to satisfy `detect-mode`'s publish-regex via subject-only signaling) do NOT trigger `release.yml` because the workflow's `paths: ['plugins/gaia/**', '.github/workflows/release.yml']` filter rejects path-empty pushes. Fix: any commit intended to fire `release.yml` MUST touch at least one path matching the filter. This 1-line CHANGELOG note IS that path-touching change for the v1.152.0 republish.

Initial changelog seeded by . Prior history available via `git log --oneline -- plugins/gaia/`.
