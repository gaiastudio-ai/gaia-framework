---
name: gaia-config-ci
description: Scaffold or regenerate a CI pipeline with quality checks, or audit hand-maintained workflows with --docs-only. Use when "setup CI pipeline" or /gaia-config-ci (formerly /gaia-ci-setup); pass --regenerate to refresh generated workflows; pass --project-slice <service> to project a per-service config slice; pass --docs-only to write only ci-setup.md from existing workflows.
argument-hint: "[--preset solo|small-team|standard|enterprise|custom] [--regenerate] [--project-slice <owner/repo|stack> [--out <path>]] [--docs-only [--repo-root <path>] [--required-checks <branch>=<source>] [--required-checks-stdin] [--required-workflow <branch>=<path>] [--other-app-check <branch>=<name>]]"
allowed-tools: [Read, Grep, Glob, Bash, Write, Edit]
deprecated_aliases: [gaia-ci-setup]
deprecated_since: sprint-37
orchestration_class: light-procedural
---

## Setup

!${CLAUDE_PLUGIN_ROOT}/skills/gaia-ci-setup/scripts/setup.sh

## Mission

You are scaffolding a CI/CD pipeline for the project. You detect the CI platform, select a promotion chain preset (or build a custom chain), define pipeline quality gates, configure secrets management, set deployment strategy, and generate the pipeline configuration file.

This skill is the native Claude Code conversion of the legacy `_gaia/testing/workflows/ci-setup` workflow. It follows the canonical skill pattern established by the code-review skill.

**Write context:** This skill uses `allowed-tools: Read Grep Glob Bash Write Edit` because it writes pipeline configuration files and modifies `global.yaml`.

**Foundation script integration:** This skill relies on `validate-gate.sh` from `plugins/gaia/scripts/` as a dependency check in `setup.sh` (the foundation script must be present and executable before the skill body runs). The skill's `finalize.sh` does NOT post-check `ci_setup_exists`, since this skill is the producer of `.gaia/artifacts/test-artifacts/ci-setup.md` and a post-check on the producer's own output is tautological (success path) or misleading (failure path). Deterministic operations (config resolution, gate verification) belong in bash scripts, not LLM prompts.

## Critical Rules

- Knowledge fragments are bundled in this skill's `knowledge/` directory -- load them JIT when referenced by a step.
- Before scaffolding, check for existing CI config files (`.github/workflows/`, `.gitlab-ci.yml`, `Jenkinsfile`, `.circleci/config.yml`). If found, warn the user and offer to merge or overwrite rather than silently replacing (AC-EC1).
- **An existing CI file is changed or replaced only after a clear yes of the user for this file AND a complete copy.** This holds for every provider, also when you write the file yourself, and for merge as well as overwrite. Before the first change run `cd "<project root>" && ${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-backup.sh <file>` and tell the user the folder it prints. When it fails, leave the file as it is and say so. Without a user to ask (YOLO, headless), leave the file as it is and name it.
- The `validate-gate.sh` foundation script MUST be present and executable at `plugins/gaia/scripts/validate-gate.sh`. If missing or not executable, HALT with: "validate-gate.sh not found or not executable -- the foundation script must be installed first" (AC-EC3, AC-EC5).
- The `resolve-config.sh` foundation script MUST be present and executable. If missing, HALT with dependency error.
- The promotion chain written to `global.yaml` MUST use the canonical field order: id, name, branch, ci_provider, merge_strategy, ci_checks (AC4).
- Pipeline configuration MUST include quality gate checks: lint, unit, test at minimum.
- Sprint-status.yaml is NEVER written by this skill (Sprint-Status Write Safety rule).
- `--project-slice <service>` runs the per-service projection mode (below) and is mutually exclusive with the scaffold/`--regenerate` flow — when present, skip Steps 1-9 entirely and run only the projection.
- `--docs-only` with `--regenerate` or `--project-slice` is refused with a message naming the conflict.
- `--docs-only` runs the documentation-only mode (below) — it replaces Steps 1-9 entirely with a read-only audit of existing workflow files.

## Per-Service Config Projection (`--project-slice`)

For **multi-repo / per-service** layouts — where each service is its own git repository (a `backend` repo, `frontend` repo, …) and the shared `.gaia/` project config lives at a non-git project root **above** them — a service repo's CI clones only that service repo, so the central config (which sits above the clone) is invisible to it. The workflow config-resolution chain (checkout-root → `CLAUDE_PROJECT_ROOT` → upward-walk) finds nothing, and selective tests / per-component deploy / version-bump all fall back to "do everything."

`--project-slice` solves this by **projecting** the minimal self-contained config slice each service repo needs, so it can be checked into that repo's `.gaia/config/` and resolved at the service repo's own checkout root.

When the invocation contains `--project-slice <service>`:

1. Resolve the central config via `resolve-config.sh` (or `--config <path>`).
2. Run the deterministic projection:

   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/project-config-slice.sh" \
     --config "<central project-config.yaml>" \
     --service "<owner/repo or stack name>" \
     [--out "<service-repo>/.gaia/config/project-config.yaml"]
   ```

   The slice contains the service's own `stacks[]` entries (selected by `repository` match, or by stack `name`) PLUS the **transitive `cross_refs` closure**, and carries `ci_cd.promotion_chain`, `release`, `environments`, `platforms`, and `project_name` verbatim — so the promotion-push full-suite rail still fires and version-bump still resolves inside the service repo.

3. The script is **idempotent** — re-run it whenever the central config changes to refresh each service repo's slice. The emitted slice carries a `DO NOT EDIT BY HAND` header naming the source + the regenerate command. With `--out`, only an earlier slice is replaced: one that differs is copied to `.gaia-backup/` first, and any other file stays (exit 1).
4. Exit codes: `0` ok, `1` usage/IO error, `2` no stack matches the service. On exit 2, name the available `stacks[].repository` / `name` values so the operator can pick a valid service id.

**Mapping prerequisite:** each stack that lives in its own repo SHOULD declare `stacks[].repository: owner/repo` in the central config (added to the schema for this purpose). Stacks without a `repository` are assumed to live in the same repo as the central config (the single-repo default), and can still be sliced by `name`.

This mode does NOT scaffold or regenerate workflows — it only emits the config slice. Generate/refresh the service repo's actual workflows by running the normal `/gaia-config-ci` scaffold inside that service repo against its projected slice.

## Documentation-Only Mode (`--docs-only`)

For projects whose CI workflows are maintained by hand, `--docs-only` writes only the `.gaia/artifacts/test-artifacts/ci-setup.md` document from the existing workflow files. It replaces Steps 1-9 entirely: no pipeline generation, no LLM workflow authoring, no promotion-chain write, no user-steps scaffold.

### How to invoke

Resolve the config and project paths, then run the generator directly:

```bash
config="$("${CLAUDE_PLUGIN_ROOT}/scripts/resolve-config.sh" project_config_path 2>/dev/null || true)"
[ -n "$config" ] && [ -f "$config" ] || config=""
"${CLAUDE_PLUGIN_ROOT}/skills/gaia-ci-setup/scripts/generate-pipeline.sh" \
  --docs-only \
  --project-root "${PROJECT_ROOT}" \
  --repo-root "${PROJECT_PATH:-$PROJECT_ROOT}" \
  ${config:+--config "$config"}
```

When the checkout is a subdirectory of a non-git project root, `--project-root` is the project root (where `.gaia/` lives) and `--repo-root` is the checkout (where `.github/workflows/` lives). Both default to `--project-root` when not given separately.

### What it does

1. Reads every `.yml` / `.yaml` file in `<repo-root>/.github/workflows/` using yq (mikefarah v4) and jq, also those whose name starts with a dot: GitHub runs them too.
   - What is not read is named with the reason under "Workflow files not read": a link, an extension with capital letters such as `.YML`, a file without read permission or that is not a regular file, and a file that is not valid YAML. Whether GitHub runs the first two is not known. Such a file counts as unknown: a required check without a matching job may be in it. When `.github` or `.github/workflows` itself is a link, every file in it counts as a link.
   - A folder with such a name is named there too, but it changes no status.
2. Extracts job names, check names (with static matrix expansion), triggers, runners, timeouts, secret references (by name only), and environment declarations.
3. Classifies each job as blocking, non-blocking, or unknown per branch based on the required-checks input.
   - Blocking is written only when a required check has exactly a name that the job reports, in a workflow that can run for a pull request to that branch.
   - Non-blocking is written only when none of the names the job can report for such a pull request is required, and all of them are known. A job in a workflow that never runs for a pull request to that branch is non-blocking.
   - Everything else is unknown. The Check Name cell says why the names are not certain, and the status names a required check that may belong to the job: `unknown (main, could be: deploy docs)`.
   - Whether a workflow runs for a pull request to a branch is read from its triggers. When that is not certain and the job has a required name, the status is unknown: `unknown (main, could be: test, depends on the trigger)`.
     - `pull_request` and `pull_request_target` run when their branch filter fits the branch. With only the type `closed` they do not count.
     - `pull_request_review` runs for every branch.
     - `push` counts when it runs for every branch, or for every branch except named ones, because it then runs for the branch the pull request comes from. A push only to the target branch itself does not count. A push to other chosen branches or for tags is not certain: a tag can be on the last commit of the pull request.
     - `merge_group`, `deployment`, `deployment_status` and events the skill does not know are not certain.
     - All other events, such as `schedule`, `workflow_dispatch` and `release`, do not count: GitHub does not evaluate their checks for a pull request.
     - A path filter does not change the answer. When it leaves out a workflow with a required check, the pull request waits for that check.
     - Branch patterns with `*`, `**`, `?`, `+` and lists such as `[0-9]` are read as GitHub documents them. Other forms, such as `**/`, are not certain.
     - A called workflow runs when the workflow that calls it runs.
     - An `if` of a job is not read. A job that its `if` skips counts as passed.
   - Names count as known only in these forms; any other form is unknown:
     - the job id, or a plain-text `name` of at most 100 characters
     - a matrix with fixed texts, plain numbers, booleans or empty values, also with fixed `include` and `exclude`; GitHub joins the values in the written order and leaves empty ones out
     - a `name` whose only expressions are `matrix.<key>` or `matrix['<key>']` of such a matrix
     - a job that calls `./.github/workflows/<file>` when that file was read, up to four calls in a row
   - A skipped job can report its name without the values, or with the expression as written. A required check with such a name, or one that differs only in case or spaces, makes the status unknown.
   - A job that calls a reusable workflow of this repository reports one check per job of that workflow (`<job> / <inner job>`), and is compared with those names. When the called workflow cannot be read, such as one in another repository, the status is unknown. Jobs in a workflow started by `workflow_call` are matched under the name of the calling job; they are unknown too when a workflow that cannot be read may call them.
   - A required check that no job reports for a pull request to the branch is listed as "no matching job" only when all names of these jobs are known. One job with uncertain names makes these entries unknown. So does a workflow that a rule requires for the branch: it runs without its own filters, or lies in another repository, and may report the check.
   - A workflow that a rule requires as a whole is listed under "Required workflows". Its jobs are not required checks. A workflow file of this repository with the same path is unknown, because the rule may mean a file in another repository.
   - A required check that must come from another app than GitHub Actions is listed as such and not compared with jobs.
4. Writes a single ci-setup.md that passes the existing finalize.sh checklist.

### Outputs

- `.gaia/artifacts/test-artifacts/ci-setup.md` -- the documentation-only audit document.
- Nothing else. No workflow files, no engine scripts, no config changes.

### Required checks -- how to supply them

- `--required-checks staging=/path/to/names.txt` -- one check name per line.
- `--required-checks staging=none` -- explicitly no required checks on that branch.
- `--required-checks staging=unknown` -- explicitly mark checks as unknown (the status is not "none"; the skill cannot determine which checks exist).
- `--required-checks staging=-` -- read names from stdin (one branch only).
- `--required-workflow main=.github/workflows/scan.yml@42` -- a workflow that a rule requires as a whole; `@42` is the id of its repository and may be left out. Repeatable.
- `--other-app-check main=license` -- a required check that must come from another app than GitHub Actions. Repeatable.
- `--required-checks-stdin` -- read `<branch><TAB><name>` lines from stdin (multi-branch). A line with an empty or unusable name makes the named branch unknown. A non-blank line without a TAB, or without a branch in front of it, is refused (exit 2).

`--required-checks` is repeatable (one per branch). A branch must not appear in both `--required-checks` and `--required-checks-stdin`. Missing, unreadable, or empty input is NOT "none": the status is unknown for that branch with a warning on stderr. So is a list with a line that is not a check name: one with a TAB or another control character, or text that is not UTF-8. A file whose whole text is a JSON array or object is no list of names either. A byte order mark at the start is ignored.

### Reading required checks from GitHub (read-only)

The skill reads required checks via two GitHub API GET requests per branch. The script below reads both endpoints for each promotion-chain branch, determines the correct source (known names, explicit none, or unknown), and builds the `--required-checks` arguments. Bash 3.2 safe, no temp files.

```bash
# -- gh-required-checks-block --
config="$("${CLAUDE_PLUGIN_ROOT}/scripts/resolve-config.sh" project_config_path 2>/dev/null || true)"
[ -n "$config" ] && [ -f "$config" ] || config=""
_repo_root="${PROJECT_PATH:-$PROJECT_ROOT}"
branches=""
if [ -n "$config" ] && [ -f "$config" ]; then
  branches="$(yq -r '.ci_cd.promotion_chain[].branch' "$config" 2>/dev/null | grep -v '^null$' || true)"
fi
if [ -z "$branches" ]; then
  printf 'ERROR: no promotion_chain branches in config; supply branches with --required-checks\n' >&2
  exit 1
fi

rc_args=()
stdin_lines=""
_tab="$(printf '\t')"
# One line per required check: its name, or "<TAB>app<TAB>name" when it has to
# come from another app than GitHub Actions (15368).
_app_line='def app_line($id):
  if $id == null or $id == -1 or $id == 15368 then .context else "\tapp\t\(.context)" end; '
# One branch per line, read from descriptor 3; gh keeps its own stdin.
while IFS= read -r branch <&3; do
  # Classic branch protection — stdout only; stderr probed on failure.
  # Real gh prints the JSON error body to stdout even with --jq on failure,
  # so _classic_out is discarded whenever _classic_rc is non-zero.
  _classic_rc=0
  _classic_out="$(cd "$_repo_root" && \
    gh api "repos/{owner}/{repo}/branches/${branch}/protection/required_status_checks" \
    --jq "$_app_line"'(.checks // [.contexts[] | {context: .}])[] | app_line(.app_id)' \
    2>/dev/null)" || _classic_rc=$?
  _classic_404=false
  if [ "$_classic_rc" -ne 0 ]; then
    _classic_out=""
    _probe="$(cd "$_repo_root" && \
      gh api "repos/{owner}/{repo}/branches/${branch}/protection/required_status_checks" \
      2>&1 1>/dev/null)" || true
    case "$_probe" in *"Branch not protected"*) _classic_404=true ;; esac
  fi

  # Rulesets — stdout only.
  _rules_rc=0
  _rules_out="$(cd "$_repo_root" && \
    gh api "repos/{owner}/{repo}/rules/branches/${branch}" \
    --paginate \
    --jq "$_app_line"'.[] | .type as $type | .parameters | values |
      ((.required_status_checks // [])[] | app_line(.integration_id)),
      (select($type == "workflows") | .workflows[]? |
       "\tworkflow\t\(.path)@\(.repository_id // "")")' 2>/dev/null)" || _rules_rc=$?

  # Determine the branch source: known only when rulesets succeeded AND
  # (classic succeeded OR gave the explicit "Branch not protected" 404).
  if [ "$_rules_rc" -ne 0 ]; then
    printf 'WARNING: branch %s: ruleset read failed (rc=%d); treating as unknown\n' \
      "$branch" "$_rules_rc" >&2
    rc_args+=("--required-checks" "${branch}=unknown")
  elif [ "$_classic_rc" -ne 0 ] && [ "$_classic_404" = "false" ]; then
    printf 'WARNING: branch %s: classic read failed (rc=%d); treating as unknown\n' \
      "$branch" "$_classic_rc" >&2
    rc_args+=("--required-checks" "${branch}=unknown")
  else
    # Both readable: union of names (classic may be empty on 404).
    _all="$(printf '%s\n%s\n' "$_classic_out" "$_rules_out" | sort -u | grep -v '^$' || true)"
    _names="$(printf '%s\n' "$_all" | grep -v "^${_tab}" | grep -v '^$' || true)"
    # Workflows that a rule requires, and checks of other apps.
    while IFS= read -r _n; do
      case "$_n" in
        "${_tab}workflow${_tab}"*) _n="${_n#"${_tab}workflow${_tab}"}"
          rc_args+=("--required-workflow" "${branch}=${_n%@}") ;;
        "${_tab}app${_tab}"*)
          rc_args+=("--other-app-check" "${branch}=${_n#"${_tab}app${_tab}"}") ;;
      esac
    done <<EOF
$_all
EOF
    if [ -z "$_names" ]; then
      rc_args+=("--required-checks" "${branch}=none")
    else
      # Collect as stdin lines (<branch><TAB><name>) — no temp file.
      while IFS= read -r _n; do
        stdin_lines="${stdin_lines}${branch}	${_n}
"
      done <<EOF
$_names
EOF
    fi
  fi
done 3<<EOF
$branches
EOF

# One generator call; --required-checks-stdin only when there are lines.
"${CLAUDE_PLUGIN_ROOT}/skills/gaia-ci-setup/scripts/generate-pipeline.sh" \
  --docs-only \
  --project-root "${PROJECT_ROOT}" \
  --repo-root "$_repo_root" \
  ${config:+--config "$config"} \
  ${rc_args[@]+"${rc_args[@]}"} \
  ${stdin_lines:+--required-checks-stdin} <<EOF
${stdin_lines}
EOF
```

An explicit "none" (no required checks for a branch) requires that the ruleset read succeeded AND that the classic read either succeeded or gave the explicit "Branch not protected" 404, and that neither names a check. Any other failure (network, auth, 403, 5xx, or the second endpoint not returning a clear empty result) means the skill passes `unknown` for that branch, and the document marks all jobs as unknown on that branch with a message to the operator.

### Mutual exclusion

`--docs-only` with `--regenerate` or `--project-slice` is refused with a message naming the conflict. The order of the options does not matter: when `--docs-only` stands anywhere in the call, the generator writes the document or nothing. An option without its value, an empty value, a value that starts with `-` and an option that is not listed here are refused (exit 2).

The generator also stops without writing (exit 1) when `ci-setup.md` is a folder or a link, or when its folder leads into `.github/` or `.gaia/ci-scripts/`.

### Existing ci-setup.md

Ask the operator before replacing an existing document. Unknown values in the document may be replaced only from the operator or a named file. Do not hand-edit blocking/non-blocking statuses in the generated document -- re-run the generator with updated required-checks input instead.

### LLM-checkable items in this mode

The finalize.sh checklist includes two LLM-checkable items (LLM-01: "CI platform confirmed by user", LLM-02: "Gates are enforced"). In documentation-only mode, record what the workflows enforce rather than enforcing anything -- the document describes the pipeline that exists. The skill records the LLM-checkable verdicts based on what it can confirm from the workflow files.

### Bookkeeping

Ordinary skill bookkeeping under `.gaia/memory` still happens.

## Multi-Stack Workflow Generation

When a project has two or more entries in `stacks[]` (or a deployable shape with multiple components), the generator produces the full multi-stack CI configuration:

1. **`selective-tests.yml`** — an affected-set narrowing workflow that runs only the test suites for changed stacks on PRs, with full-suite escalation on promotion merges to the final tier of `ci_cd.promotion_chain`. The workflow delegates to the existing engine scripts (`selective-test-driver.sh` chains `detect-affected.sh`, `cross-refs-walk.sh`, `reconcile-stale-graph.sh`, `apply-test-policy.sh`, `generate-pipeline.sh`).

2. **`gaia-release.yml`** — a per-component release workflow scaffold that scopes version-bump and release to the affected components only, using `workflow_dispatch` with an optional component input. The release step itself is a placeholder the operator completes with their project's release tooling (the generated file marks this with a `TODO(operator)` comment).

3. **Engine-script delivery** — the engine scripts that the workflows invoke are vendored under `.gaia/ci-scripts/` at the project root with a `MANIFEST.sha256` drift manifest. The manifest lists every vendored script with its sha256 hash, enabling a regenerate-and-diff lint to detect stale copies when the framework updates a script.

Single-stack projects (`stacks[]` with exactly one entry, or explicit `--stack` flag) continue to receive only `gaia-pre-merge.yml` — no selective-tests, no release workflow, no engine-script delivery.

### Files that exist already

The generator never replaces a file that could hold something of the user:

- **Not written by GAIA** (the first line does not name `/gaia-ci-setup`, `/gaia-init` or `/gaia-config-ci`), a link or a folder: it stays, always. To have the file generated, the user moves or renames it.
- **Written by GAIA, but different from what would be written now**: the user may have changed it, or another version wrote it. That cannot be told apart, so it stays, and a warning names it with the option for replacing it: `--replace selective-tests.yml`, `gaia-release.yml`, `gaia-pre-merge.yml` or `ci-scripts` (the engine scripts). With that option it is copied to `.gaia-backup/` first, and the message names the copy.
- **Certainly unchanged**: the placeholder of `/gaia-init` and engine scripts that match `MANIFEST.sha256` are replaced without asking.

While a file is replaced, it has a private name for a moment, in a folder `<file>.gaia-swap.*` beside it. When such a folder is left after a crash, the user's file is in it: tell the user, and do not remove it.

For every warning `... is kept`, tell the user which file was not written and why. When the warning names `--replace`, show the difference on request and ask with `AskUserQuestion` whether to replace the file; only after a yes for this file run the generator again with `--replace <name>`. In `gaia-release.yml` the user's own release command gets lost that way: say so in the question, and carry it over from the copy afterwards. Never pass `--replace` without having asked.

The multi-stack detection is automatic when `--config` is passed to the generator. The detection counts `stacks[].name` entries in the provided project config and routes accordingly.

## Tracked in-repo CI config slice (`gen-ci-config.sh`)

A related-but-distinct layout: a **single** repo whose canonical `.gaia/config/project-config.yaml` lives **above** the checkout root at an untracked project root AND is `.gitignore`d inside the repo (the published repo must not ship a particular project's config). The config is then in **no** checkout, so CI's config-resolution chain finds nothing and selective tests fall back to the full suite on every PR.

The fix is a **tracked, CI-scoped config slice** committed into the repo at `.gaia/ci-config.yaml` (via a `.gitignore` negation), which the CI workflows resolve at the checkout root. Generate it with:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/gen-ci-config.sh" \
  --config "<canonical project-config.yaml>" \
  [--strip-prefix "<sub-tree>/"] \
  --out ".gaia/ci-config.yaml"
```

The slice carries ONLY the CI-matrix inputs — `stacks` (matrix construction), `ci_cd.promotion_chain` (so the promotion-push full-suite rail fires), and `test_policy` — with **all comments stripped** and **no** secrets, local paths, `environments`, `release`, or `distribution`. Pass `--strip-prefix <sub-tree>/` when the canonical config uses project-root-relative globs (e.g. `gaia-public/plugins/**`) but CI checks out the sub-tree as the root, so the slice's globs are rebased to the checkout root.

The CI config-resolution precedence is: `GAIA_CONFIG` → `.gaia/ci-config.yaml` (this tracked slice) → `CLAUDE_PROJECT_ROOT/.gaia/config/project-config.yaml` → upward-walk from CWD → no-config full-suite fallback. The slice is a **derived projection** of the canonical config — regenerate it whenever the canonical config changes; a drift lint (regenerate-and-diff) catches divergence (lockfile pattern).

## Steps

### Step 1 -- Detect CI Platform

- Scan for existing CI config files in the project: `.github/workflows/` (also files whose name starts with a dot), `.gitlab-ci.yml`, `Jenkinsfile`, `.circleci/config.yml`.
- If existing config found: warn the user and present options -- merge with existing, overwrite, or abort (AC-EC1). For merge and overwrite, each file is copied first (see Critical Rules).
- If no config found: note that no existing CI platform was detected.
- Ask which CI platform to use: GitHub Actions, GitLab CI, Jenkins, CircleCI, or other.

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 1 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" stage=platform-detected`

### Step 2 -- Preset Selection (Promotion Chain)

- Check if `ci_cd.promotion_chain` already exists in `global.yaml`.
- If it exists: warn user and offer [o]verwrite / [s]kip / [e]dit (redirect to `/gaia-ci-edit`).
- Present the 4 canonical presets: solo, small-team, standard, enterprise, plus custom.
- In YOLO mode: auto-select `standard` preset.
- For custom: prompt for each environment field (id, name, branch, ci_provider, merge_strategy, ci_checks).
- Write the selected chain to `global.yaml` preserving all existing fields.

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 2 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" preset="$PRESET" stage=preset-selected`

### Step 3 -- Define Pipeline

- Configure build, lint, test, coverage, and deploy gates.
- Map gates to the selected CI platform's syntax.

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 3 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" stage=pipeline-defined`

### Step 4 -- Quality Gates

- Load knowledge fragment: `knowledge/contract-testing.md` for consumer-driven contract patterns in CI pipelines
- Define pass/fail thresholds: coverage percentage, test pass rate.
- Configure gate enforcement (blocking vs advisory).

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 4 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" stage=quality-gates-defined`

### Step 5 -- Secrets Management

- Identify required secrets from architecture and product requirements.
- Document how to add secrets to the selected CI platform.
- Define environment-level separation for staging vs production secrets.

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 5 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" stage=secrets-configured`

### Step 6 -- Deployment Strategy

- Define staging deployment: auto-deploy on merge after gates pass.
- Define production deployment: manual approval gate.
- Define rollback procedure.

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 6 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" stage=deployment-strategy-defined`

### Step 7 -- Monitoring and Notifications

- Configure pipeline failure notifications.
- Add pipeline status badge for README.
- Recommend metrics dashboard for pipeline health.

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 7 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" stage=monitoring-configured`

### Step 8 -- Generate Pipeline Config

- **Deterministic generator.** Before
  invoking the LLM authoring path, run the deterministic generator. It
  reads the project's stack from `.gaia/config/test-environment.yaml`
  (auto-detected by `/gaia-bridge-enable` / `/gaia-init`) and emits a
  runnable `gaia-pre-merge.yml` for the supported (provider, stack)
  matrix. This closes the gap where
  a headless YOLO `/gaia-ci-setup` invocation produced no workflow at
  all because there was no script to author one (only LLM authoring),
  leaving the init-generated `exit 1` stub in place forever.

  ```bash
  # Detect the stack from test-environment.yaml (Phase-5 / bridge-enable
  # already wrote one; otherwise fall back to the project-config detect).
  _stack="$(${CLAUDE_PLUGIN_ROOT}/scripts/resolve-config.sh --field stacks.0.language 2>/dev/null || true)"
  [ -n "$_stack" ] || _stack="$(sed -n '/^detected-stack:/{s/^detected-stack:[[:space:]]*//;s/[[:space:]].*//;p;q;}' "${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-.}}}/.gaia/config/test-environment.yaml" 2>/dev/null || true)"
  _provider="$(${CLAUDE_PLUGIN_ROOT}/scripts/resolve-config.sh --field ci_platform.provider 2>/dev/null || echo github-actions)"
  _config="$(${CLAUDE_PLUGIN_ROOT}/scripts/resolve-config.sh --path 2>/dev/null || true)"

  # Deterministic generator — supports github-actions + python/node/go/jvm.
  # Other (provider, stack) combos fall through cleanly; the LLM authoring
  # path below handles them. The generator keeps every file that is not
  # certainly its own unchanged output and names it in a warning (see
  # "Files that exist already").
  #
  # Multi-stack detection: when --config is provided and the config has 2+
  # stacks[], the generator produces selective-tests.yml (affected-set
  # narrowing + promotion full-suite), gaia-release.yml (per-component
  # release), and vendors engine scripts under .gaia/ci-scripts/ with a
  # sha256 drift manifest. Single-stack configs still get only the
  # gaia-pre-merge.yml workflow.
  bash "${CLAUDE_PLUGIN_ROOT}/skills/gaia-ci-setup/scripts/generate-pipeline.sh" \
    --provider "$_provider" \
    --config "$_config" \
    --stack "$_stack" \
    --project-root "${CLAUDE_PROJECT_ROOT:-.}" \
    || true   # non-zero is "unsupported combo" — LLM authoring picks up below
  ```

- After the deterministic generator runs (succeeds for supported combos,
  no-ops for unsupported ones), if the generated workflow still carries
  the init-stub marker line `GAIA pre-merge gate is not yet configured`,
  the orchestrating LLM authors the pipeline by hand for the unsupported
  (provider, stack) combo. A file that the generator kept is no reason to
  author it: ask as described under "Files that exist already". A placeholder
  that the user has changed, and every other existing file, is copied first
  (see Critical Rules). The LLM authoring step is REQUIRED when the
  generator returned non-zero; for supported combos the generator's
  output is canonical.
- Validate the generated config syntax. The validation step is wrapped in the retry loop documented below under [Schema Validation Retry Loop](#schema-validation-retry-loop) -- see that subsection for entry, body, exit, and abort semantics. The loop wraps `validate-gate.sh` (do not duplicate its logic inline).

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 8 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" schema_retry_count="$SCHEMA_RETRY_COUNT" stage=pipeline-config-generated --paths "$CI_CONFIG_PATH"`

### Schema Validation Retry Loop

> Implements the `/gaia-ci-setup` Schema Validation Retry Loop. Verified by the valid-first-pass, single-retry, and multi-retry test cases.

The Step 8 schema validation invocation is wrapped in a retry loop so the user can iteratively correct CI configuration violations within a single `/gaia-ci-setup` invocation instead of restarting the workflow.

**Entry conditions.** The loop is entered exactly once per `/gaia-ci-setup` invocation, immediately after the pipeline config file has been generated and is ready for schema validation. The first iteration runs the existing `validate-gate.sh` invocation unchanged.

**Loop body.**

1. Invoke `validate-gate.sh` against the current CI configuration.
2. On pass: the loop exits immediately on the first attempt with no violations output emitted, and the skill proceeds to Step 9 (Generate Output). This is the valid-first-pass path — no retry loop is invoked when the configuration is valid on the first attempt.
3. On failure: render the violations list using the format documented under [Violation Output Format](#violation-output-format) below, then prompt the user: `Correct the violations above and press [c] to re-validate, or [x] to abort.`
4. On `[c]`: re-read the CI configuration file from disk (so the user's edits are picked up) and re-invoke `validate-gate.sh`. Repeat from step 1.
5. On `[x]`: enter the abort path documented below.

**Exit conditions.** The loop exits in exactly two ways:

- **Pass exit.** `validate-gate.sh` returns success. The skill proceeds to Step 9. The pass exit is taken on the very first attempt for a valid configuration (no violations, no prompt) and on every subsequent attempt where the user has corrected all outstanding violations.
- **Abort exit (`[x]`).** The skill aborts cleanly with a summary of the remaining violations (`N violations remaining — run /gaia-ci-setup again after correction`) and exits non-zero. The abort exit is distinct from the pass exit and is the only forced exit path other than pass.

**No hard retry cap.** The loop has no hard cap on iterations. The user controls convergence — there is no arbitrary retry limit that forces an abort before the user has finished correcting the configuration. This guarantee is verified by the multi-retry test case (3 consecutive failures before pass — the loop must not abort prematurely).

**Prompt mode interactions.** In YOLO mode the retry loop still prompts `[c]`/`[x]`. Violations require human input and cannot be auto-answered — this matches the engine's `open-question` indicator handling.

**Atomic write semantics.** The skill does NOT write a partial `.gaia/artifacts/test-artifacts/ci-setup.md` on the abort path. If `ci-setup.md` generation already occurred before validation in a future revision, that ordering must be documented here so users understand what the abort path leaves behind. Today the artifact is written by Step 9 (after validation passes), so the abort path leaves no `ci-setup.md` behind.

#### Violation Output Format

Each schema violation is rendered as a `{field, expected, actual}` triplet. The triplet is the canonical machine-parseable record so downstream tooling (lint-SKILL-md.js, future regression tests, automation hooks) can consume it without re-parsing free-form prose.

```
Violations:
  - field:    promotion_chain[0].branch
    expected: a non-empty string identifying the git branch
    actual:   <missing>
  - field:    promotion_chain[1].ci_provider
    expected: one of: github_actions | gitlab_ci | jenkins | circleci
    actual:   travis
```

Multiple violations are emitted as an ordered list. Field names use dotted-path notation matching the canonical `global.yaml` schema. The `expected` value describes the schema constraint in human-readable form; the `actual` value is the literal value found in the configuration (or `<missing>` when the field is absent). The triplet contract MUST remain stable so lint and regression tooling can verify the format mechanically.

### Step 9 -- Generate Output

- Generate the CI/CD pipeline configuration document at `.gaia/artifacts/test-artifacts/ci-setup.md`.
- Include: pipeline stages, quality gates, secrets management, deployment strategy, monitoring setup.
- When the generated workflow is written to disk in this run (never for a file that was kept; e.g. `.github/workflows/gaia-pre-merge.yml`), prepend the four-line header emitted by `${CLAUDE_PLUGIN_ROOT}/scripts/lib/ci-regen-header.sh emit <hash>` where `<hash>` is the sha256 of the CI-relevant config sections (computed via the same helper's `hash` subcommand). The header records: attribution, DO NOT EDIT warning referencing `--regenerate`, source-hash, and the ISO-8601 generated-at timestamp.
- Immediately after the workflow file is written, invoke `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-user-steps.sh scaffold <ci-file>` to drop a sibling `*.user-steps.yml` scaffold next to it (no-op when the user-steps file already exists). This is the AC8 first-run scaffold path.

> `!${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-ci-setup 9 ci_provider="$CI_PROVIDER" ci_config_path="$CI_CONFIG_PATH" stage=output-generated --paths .gaia/artifacts/test-artifacts/ci-setup.md`

## Four-Phase Stitching Order

When `/gaia-config-ci --regenerate` rewrites a `gaia-*.yml` workflow, the engine at `${CLAUDE_PLUGIN_ROOT}/scripts/lib/ci-workflow-stitcher.sh` composes the output in this **fixed, non-negotiable** four-phase order:

1. **GAIA template scaffold** — the managed workflow body as generated from `project-config.yaml`.
2. **`steps_before_gaia`** — entries from `gaia-{base}.user-steps.yml` are spliced **before** the managed steps block.
3. **`gaia-generated jobs ∪ user-jobs`** — entries from `gaia-{base}.user-jobs.yml` are YAML-unioned into the managed `jobs:` map (last-writer-wins on key collision; collision detection is handled separately).
4. **`steps_after_gaia`** — entries from `gaia-{base}.user-steps.yml` are spliced **after** the managed steps block.

### Overlay shapes

```yaml
# gaia-ci.user-jobs.yml — merged into managed jobs: map
jobs:
  coverage-upload:
    runs-on: ubuntu-latest
    steps:
      - run: echo coverage
  notify-slack:
    runs-on: ubuntu-latest
    steps:
      - run: echo slack
```

```yaml
# gaia-ci.user-steps.yml — block-level splicing
steps_before_gaia:
  - name: user-pre
    run: echo before
steps_after_gaia:
  - name: user-post
    run: echo after
```

### Invariants

- **Block-level edges only.** Per-step `insert_after` / `insert_before` markers are **NOT** honored (deliberate scope cut — those are template forks, not overlays).
- **GAIA-generated steps and jobs are never reordered or modified.** The stitcher composes around them; it does not rewrite them.
- **Comments preserved.** Comments in both the template-derived sections and the overlay-derived sections survive the stitch.
- **Deterministic.** Same inputs → byte-identical output. Sort key: alphabetical by overlay filename, then declaration order within each overlay file.

`gaia_ci_stitch <managed-yml> [<output-path>]` is the single function in the stitcher; downstream consumers (Sub-flow C of `--regenerate` mode) source it and call directly.

## Auto-Rename Migration

### Orchestration contract (caller responsibility)

The `gaia_auto_rename_migration` helper at `${CLAUDE_PLUGIN_ROOT}/scripts/lib/auto-rename-migration.sh` is **decision-driven** — it consumes a per-file decision from the env-var `GAIA_MIGRATE_DECISION_{basename_with_underscores}` (e.g., `GAIA_MIGRATE_DECISION_ci_yml=y`). The production caller (the LLM running `/gaia-config-ci --regenerate`) is responsible for the interactive orchestration:

1. **Pre-flight enumerate.** Source the helper and call `gaia_auto_rename_migration` with no decisions set — it will list candidates and (default-to-skip) write `.gaia/memory/.config-stale` for each. Read the candidates from its messages (`deferred migration for <file>`), not from a listing with `*.yml`, which leaves out names that start with a dot. Tell the user about every file it reports as `not renamed`: `.yaml` files, links and other files the migration leaves alone. Lines with `NAME TAKEN` say which new name exists already, for `user-` and for `gaia-`; the run then ends with exit code 3, and nothing is renamed. That is no error but a question for the user (step 3).
2. **Per-file `AskUserQuestion`.** For EACH candidate, dispatch `AskUserQuestion` with the canonical three options:
   - **`y` — gaia-rename + overlays** — managed by GAIA; you keep custom logic via overlay stubs.
   - **`n` — user-rename** — file is yours; GAIA will never modify it again.
   - **`s` — skip-all** — defer the decision; `.gaia/memory/.config-stale` is written and `/gaia-help` will surface the deferred migration.
3. **A taken name: ask before the first rename.** When a new name for the chosen prefix is reported as `NAME TAKEN`, dispatch a second `AskUserQuestion` for this file. Show both names as the message gives them, the file to be renamed and the entry that is in the way, and offer:
   - **Another new name** — the free name from the line `choose:`, or one that the user types. The line gives the name as a shell reads it, so copy it unchanged and put nothing around it; a name that the user types goes between single quotes. It begins with the prefix of the decision (`gaia-` for `y`, `user-` for `n`), ends in `.yml` and holds no slash and no control character. Export it as `GAIA_MIGRATE_NEW_NAME_{basename_with_underscores}=<file name>` beside the decision.
   - **Leave the file as it is** — the decision becomes `s`.

   Never offer to write over the existing file, and never move or delete it to make room.
4. **Set decision env-var + re-invoke.** Export `GAIA_MIGRATE_DECISION_{basename_with_underscores}=<choice>` (and the new name from step 3, quoted as said there) for each resolved decision (every character except letters, digits and `_` becomes `_`: `.my ci.yml` gives `_my_ci_yml`), then re-invoke `gaia_auto_rename_migration` to execute the renames + backups. Exit code 0: every file was handled as decided. 3: a new name is taken or cannot be used (`NAME TAKEN`, `NAME REFUSED`); ask step 3 for the files in the last line, `NOT RENAMED`, and call again. 1: a file could not be backed up, renamed or marked; tell the user the reason from the message. In both cases the other files were handled and the named ones are unchanged, or hold what another program saved in them during the rename. When the message says that a file was saved anew and both names exist, let the user decide which one stays.
5. **Y-branch regen step.** AFTER the helper renames a file to `gaia-{base}.yml` (or to the other `gaia-` name that the user chose), the orchestrator MUST re-enter Sub-flow C for that file: generate the canonical body (Sub-flow C step 1), stitch overlays (step 2), apply `template_overrides` (step 4), prepend header (step 5). The backup of the rename is the copy of the user's content: tell the user its path from the line `<file> as it was:`, because this step replaces the body. The helper itself does NOT regenerate the body — it only renames + scaffolds the empty overlay stubs.

### Three branches (helper-level behavior)

- **(y)** Rename to `gaia-{base}.yml` + scaffold empty overlay stubs (`gaia-{base}.user-jobs.yml`, `gaia-{base}.user-steps.yml`). **Body regen is the orchestrator's responsibility** (see step 5 of the orchestration contract above) — the helper does NOT call back into the canonical template generator.
- **(n)** Rename to `user-{base}.yml` (byte-identical content; the file is now user-owned).
- **(s)** Skip-all — leave the file untouched and write `.gaia/memory/.config-stale`. The deferred migration is surfaced by `/gaia-help`.

### Nothing is written over

A file is not renamed when its new name is taken, and no file is written for it. Taken means: the workflow folder has an entry with this name, be it a file, a folder or a link, or another file of the same run gets the name. Names that differ only in capital and small letters count as the same on every computer. For `gaia-{base}.yml` the two overlay names count as well. The other files of the run are renamed as decided. With another new name, the overlay files are named after it.

A file that another program saves while it is being renamed is not renamed: the new version stays under the old name. For the rename the file has a private name for a moment, in a folder `<file>.gaia-rename.*` beside it. When such a folder is left after a crash, the file is in it, and in the backup.

### Backup contract

Backup-first BEFORE any rename: `.gaia-backup/ci-regen-{ISO-8601-timestamp}/` at PROJECT_ROOT (NOT under `.gaia/`), mode 0755, files mode 0644, sha256-verified byte-identical copy of every file the migration is about to mutate. Every run has a folder of its own; a second run in the same second gets one that ends in `-2`. When a backup cannot be written or checked, for example because `shasum` is missing, this file is not renamed and the message says why. The backup holds only files that were to be renamed: files that were in the way are not touched and not in it.

### Non-interactive guard

In non-interactive contexts (`GAIA_NONINTERACTIVE=1`), the migration requires **BOTH** `--force` CLI arg AND `GAIA_MIGRATE_ALLOW_FORCE=1` env-var. Either alone HALTs with:

```
auto-rename-migration.sh: HALT: non-interactive auto-rename migration requires --force AND GAIA_MIGRATE_ALLOW_FORCE=1
```

### Idempotency

Already-prefixed files (`gaia-*.yml` or `user-*.yml`) are classified by `gaia_ci_classify` as `generated` / `user-authored` / `overlay` and never re-fire the prompt. Subsequent regen runs produce byte-identical output (extends the determinism guarantee).

## `template_overrides:` Declarative Overrides

`ci_cd.template_overrides:` is a three-field declarative surface in `project-config.yaml` that lets project owners modify generated workflows without authoring overlay files. The interpreter lives at `${CLAUDE_PLUGIN_ROOT}/scripts/lib/template-overrides.sh` and runs on the stitched workflow stream during `/gaia-config-ci --regenerate`.

### The three fields

```yaml
ci_cd:
  template_overrides:
    disable: [shellcheck]            # remove named jobs from generated jobs: map
    timeout_overrides:               # override per-job timeout-minutes
      bats-tests: 15
    adapter_versions:                # pin adapter version in job invocations
      markdownlint: "0.41.0"
```

### Disable-allowlist

The closed enum of security-critical job names that **CANNOT** be disabled is hard-coded:

- `commitlint`
- `legacy-reference-guard`
- `no-claude-attribution`
- `secrets-scan`
- `credential-audit`

Any `disable:` entry matching one of these names (after canonicalization to lowercase letters and digits — `commit-lint` / `Commit_Lint` / `commit.lint` / `commitlint` all collide with the canonical token) is **REJECTED** with a non-zero exit and an actionable error.

### Per-field validation

- **Unknown `disable:` name** → WARNING (graceful — catalog may drift between framework releases).
- **`timeout_overrides:` minutes outside [1, 360]** → HARD ERROR.
- **Unknown `adapter_versions:` adapter name** → HARD ERROR (pinning to a non-existent adapter is always a typo).
- **Unparseable semver in `adapter_versions:`** → HARD ERROR (expects `N.N.N` with optional prerelease/build).

### Sequencing

The interpreter runs against the **already-stitched** workflow stream (the `ci-workflow-stitcher.sh` output), not the raw template. Override application is the final pass before the workflow is written to disk.

## Regen Contract — `gaia-` Prefix Is the Ownership Boundary

`/gaia-config-ci --regenerate` is permitted to overwrite **only** files classified as `generated` by the canonical helper `${CLAUDE_PLUGIN_ROOT}/scripts/lib/ci-prefix-detection.sh`. Source the helper and call `gaia_ci_classify <path>` to obtain one of:

| Classification | Match rule (first match wins) | Regen behavior |
|---|---|---|
| `overlay` | `gaia-*.user-jobs.yml` OR `gaia-*.user-steps.yml` | NEVER overwrite. Stitch via `ci-regen-user-steps.sh` (see Sub-flow C step 2). |
| `generated` | basename starts with `gaia-` (and did not match overlay) | Eligible for regen. Header + body fully overwritten, after a copy. |
| `user-authored` | basename starts with `user-` | NEVER touch. Refuse with actionable error. |
| `unprefixed` | none of the above | NEVER touch. Route through the auto-rename migration prompt. |

The four-value enum is exhaustive and ordered — overlay precedence is load-bearing so that `gaia-ci.user-jobs.yml` is classified `overlay` (not `generated`), preventing regen from stomping overlay files. The `unprefixed` state is the migration-trigger surface and is intentionally distinct from `user-authored` (fail-safe-conservative fallback).

Refuse-to-touch error for `user-authored` / `overlay` / `unprefixed`:

```
/gaia-config-ci: refusing to overwrite <path> (classification: <kind>).
  Regen owns gaia-*.yml only — per GAIA's CI customization layered model.
  - user-authored files: yours; regen will never modify them.
  - overlay files (gaia-*.user-jobs.yml / gaia-*.user-steps.yml): stitched, never overwritten.
  - unprefixed files: run /gaia-config-ci to migrate via the auto-rename flow.
```

`ci-prefix-detection.sh` is the single source of truth for this classification. Sub-flow A's `ci-regen-detect-edit.sh` MUST consult `gaia_ci_classify` before scanning for manual edits — no file outside the `generated` class is a candidate for the regen loop.

## `--regenerate` Mode

When the user invokes `/gaia-config-ci --regenerate`, this mode replaces Steps 1-9 entirely. It is the deterministic refresh path for previously-generated workflow files. The mode does not write a step-level checkpoint — it is a re-entry into the generator, not a new phase, and the existing Step 9 checkpoint covers the regenerated artifact.

**Sub-flow A — Manual-edit detection.**
For each generated workflow file (`.github/workflows/gaia-*.yml`), run `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-detect-edit.sh <file>`. The exit code drives the next sub-flow:

- `0` (clean) — no manual edits. Proceed silently to sub-flow C (regenerate in place, with a copy). NO prompt is shown — this is the silent regen path; no manual edit means no user prompt.
- `1` (edited) — proceed to sub-flow B (backup-or-merge prompt).
- `2` (no header) — treat as edited; proceed to sub-flow B.

A project with two or more stacks also has `selective-tests.yml`, and both it and `gaia-release.yml` come from the generator script: refresh them by running it as in Step 8 and handle what it keeps as described under "Files that exist already".

**Sub-flow B — Backup-or-merge prompt.**
Present the four-option prompt with `b` as the default option:

```
The generated CI workflow has manual edits. Choose how to proceed:
  (d) show diff      — preview the difference, then re-prompt.
  (b) backup         — copy current file to .gaia-backup/{ci-file}-{ts}/, then regenerate. (default)
  (m) merge manually — cancel; you reconcile by hand.
  (f) force overwrite — regenerate without further questions; the copy is made all the same.
[d/b/m/f] (default: b):
```

Resolve the answer:

- `d` — render `diff -u <file> <regenerated-content>` and re-issue the prompt.
- `b` — proceed to sub-flow C, which copies the file first with `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-backup.sh <file>`. The backup directory uses the convention `.gaia-backup/{ci-file}-{ISO-8601-timestamp}/` at project root.
- `m` — abort the regen for this file. Write the `.gaia/memory/.config-stale` flag via `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-stale-flag.sh write` so subsequent commands surface the stale-config warning.
- `f` — the same as `b`, also for the other edited files of this run, without asking again. There is no way to replace a file without a copy.

**Sub-flow C — Regenerate the workflow.**
Compute the canonical content for the workflow:

1. Generate the body content from the current `project-config.yaml` (the same deterministic generator used by Step 9).
2. **Overlay stitching.** Source `${CLAUDE_PLUGIN_ROOT}/scripts/lib/ci-workflow-stitcher.sh` and call `gaia_ci_stitch <managed-yml>` against the generated workflow. The stitcher composes the four-phase order: GAIA scaffold → `steps_before_gaia` → GAIA jobs ∪ `user-jobs.yml` → `steps_after_gaia`. The legacy `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-user-steps.sh extract-before`/`extract-after` primitives remain available for callers that need the raw blocks; the canonical entry-point for full stitching is `gaia_ci_stitch`.
3. **Write protection.** BEFORE writing any file, pass the prospective target through `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-user-steps.sh assert-protected <path>` — the helper exits non-zero for any `*.user-steps.yml` path so the regenerate flow CANNOT touch a user-steps file regardless of which option (d/b/m/f) the user chose.
4. **Apply `template_overrides:`.** Source `${CLAUDE_PLUGIN_ROOT}/scripts/lib/template-overrides.sh` and call `gaia_apply_template_overrides <stitched-yml> <project-config.yaml>` against the stitched workflow stream. The interpreter performs the three passes (`disable`, `timeout_overrides`, `adapter_versions`) and enforces the closed-enum disable allowlist. On non-zero exit, ABORT the regen for this file — no partial write, no header prepended, the user must fix project-config.yaml and re-run.
5. Compute the body sha256 via `${CLAUDE_PLUGIN_ROOT}/scripts/lib/ci-regen-header.sh hash` (over the CI-relevant config sections), prepend the four-line header via `... emit <hash>`. When the file exists and differs, run `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-backup.sh <file>` from the project root now, unless a copy of exactly this content was made in this run, and tell the user the folder; when it fails, ABORT for this file. Then write the result back to the workflow file. The header lines are:
   - `# Generated by /gaia-config-ci from project-config.yaml`
   - `# DO NOT EDIT this file by hand — run \`/gaia-config-ci --regenerate\` to refresh.`
   - `# Source hash: sha256:<hex>`
   - `# Generated at: <ISO-8601-UTC>`
6. After every workflow has been refreshed successfully, clear the stale flag via `${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-stale-flag.sh clear`.

**Sub-flow D — Stale-flag lifecycle.**
The flag file `.gaia/memory/.config-stale` is the single signal that the project's CI workflows are out-of-date relative to `project-config.yaml`:

- `write` — set on `m` (merge-manually) in sub-flow B and on `n` (defer) in the post-edit prompt (sub-flow E).
- `check` — emitted at the top of `/gaia-*` runs that consume the config; exits 0 with a stderr warning when present, exits 1 silently when absent.
- `clear` — invoked at the end of sub-flow C after a successful regen for every workflow.

**Sub-flow E — Post-edit prompt.**
Other config-mutating editors (`/gaia-config-env`, `/gaia-config-stack`, `/gaia-config-rubric`, etc.) detect when their edits touch the CI-relevant sections (`ci_cd`, `environments`, `stacks`) and invoke the shared prompt helper:

```
!${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-post-edit-prompt.sh print
```

The user answers `y` (regenerate now), `n` (defer), or `d` (show diff). The editor then resolves the side-effect via:

```
!${CLAUDE_PLUGIN_ROOT}/scripts/ci-regen-post-edit-prompt.sh handle <answer>
```

Answer `y` returns to the caller for an immediate `/gaia-config-ci --regenerate`. Answer `n` writes the stale flag (sub-flow D). Answer `d` returns a diff-hint pointing at `/gaia-config-show ci_cd` for a preview.

**No prompt when no manual edit.** If sub-flow A returns clean for every file in the regen set, no prompt is presented — files are regenerated in place silently.

**`*.user-steps.yml` is never modified.** Across every option of sub-flow B, sub-flow C, and the scaffold path in Step 9, the `assert-protected` guard ensures no `*.user-steps.yml` is overwritten, deleted, moved, or backed up.

## Validation

<!--
  V1→V2 8-item checklist port.
  Classification (8 items total — V1 verbatim, no extras):
    - Script-verifiable: 6 (SV-01..SV-06) — enforced by finalize.sh.
    - LLM-checkable:     2 (LLM-01..LLM-02) — evaluated by the host LLM
      against the ci-setup.md artifact at finalize time.
  Exit code 0 when all 6 script-verifiable items PASS; non-zero otherwise.

  V1 source: 8 items (clean). V1 → V2 mapping (1:1, no drop, no merge):
    V1 "CI platform confirmed by user (not just auto-detected)" → LLM-01 (semantic)
    V1 "Pipeline stages defined (build, lint, test, coverage)"  → SV-01 (4-stage regex)
    V1 "Quality gate thresholds set"                            → SV-02 (threshold regex)
    V1 "Secrets management documented (required secrets,
        environment separation)"                                → SV-03 (heading)
    V1 "Deployment strategy defined (staging, production,
        rollback)"                                              → SV-04 (heading + 3 keywords)
    V1 "Monitoring and notifications configured (failure
        alerts, status badge)"                                  → SV-05 (heading + alert/badge)
    V1 "Pipeline config generated"                              → SV-06 (heading or path regex)
    V1 "Gates are enforced (blocking, not advisory)"            → LLM-02 (semantic)

  Invoked by `finalize.sh` at post-complete.
  Validation runs BEFORE the checkpoint and lifecycle-event writes
  (observability is never suppressed by checklist outcome).
-->

- [script-verifiable] SV-01 — Pipeline stages defined (build, lint, test, coverage)
- [script-verifiable] SV-02 — Quality gate thresholds set
- [script-verifiable] SV-03 — Secrets management documented (required secrets, environment separation)
- [script-verifiable] SV-04 — Deployment strategy defined (staging, production, rollback)
- [script-verifiable] SV-05 — Monitoring and notifications configured (failure alerts, status badge)
- [script-verifiable] SV-06 — Pipeline config generated
- [LLM-checkable] LLM-01 — CI platform confirmed by user (not just auto-detected)
- [LLM-checkable] LLM-02 — Gates are enforced (blocking, not advisory)

## Finalize

!${CLAUDE_PLUGIN_ROOT}/skills/gaia-ci-setup/scripts/finalize.sh

## Next Steps

- **Primary:** `/gaia-readiness-check` — validate implementation readiness now that CI is scaffolded.
