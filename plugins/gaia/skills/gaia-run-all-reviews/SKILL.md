---
name: gaia-review-all
description: Run all 6 review workflows sequentially via subagents. Use when "run all reviews" or /gaia-review-all (formerly /gaia-run-all-reviews).
argument-hint: "[story-key] [--force] [--bind-head <sha>]"
allowed-tools: [Read, Grep, Glob, Bash]
deprecated_aliases: [gaia-run-all-reviews]
deprecated_since: sprint-37
orchestration_class: heavy-procedural
hooks:
  PreToolUse:
    - matcher: "Bash|Edit|Write"
      hooks:
        - type: command
          command: ${CLAUDE_PLUGIN_ROOT}/scripts/lib/bypass-variable-guard.sh
---

## Orchestration Mode

```bash
SESSION_MODE=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/detect-orchestration-mode.sh")
WARNING_OUTPUT=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/orchestration-warning.sh" --skill-class heavy-procedural --mode "$SESSION_MODE")
if printf '%s' "$WARNING_OUTPUT" | grep -q '^SURFACE-WARNING: '; then
  SENTINEL_PATH=$(printf '%s' "$WARNING_OUTPUT" | sed -n 's/^SURFACE-WARNING: //p' | head -n1)
  cat "$SENTINEL_PATH"
fi
```

**Surface contract.** When the prelude `cat`s a sentinel file — which happens once per session under Mode A (subagent dispatch) — you MUST mirror that cat'd warning text VERBATIM as the FIRST user-visible text of your response, before any skill-phase output. Claude Code auto-collapses Bash tool-call output, so the warning is invisible to users unless re-emitted as LLM turn text. Skip this step only when the prelude produced no sentinel output (Mode B, repeat invocation in same session, or out-of-scope skill class).

## Mission

You are running all 6 review workflows sequentially inline for a story. The story is resolved by `{story_key}` via the shared `scripts/resolve-story-file.sh` helper (three-tier: per-story nested, legacy nested, legacy flat fallback). You orchestrate each review in deterministic order, update the Review Gate table after each, and report a summary of all verdicts.

This skill is the native Claude Code conversion of the legacy `_gaia/lifecycle/workflows/4-implementation/run-all-reviews` workflow. It is a **thin orchestrator**: every mechanical step lives in a deterministic bash script, and the LLM only does per-reviewer judgment work.

**Inline orchestration:** This skill runs all 6 reviews sequentially inline within a single context. It does NOT spawn nested subagents (to avoid nesting limitations). Each review is executed in-process by loading and following the relevant reviewer skill's instructions.

**Sequential-only contract:** The review gate is intentionally sequential. Parallel execution would create race conditions on the Review Gate table. The canonical order is never reordered.

**Scripts-over-LLM:** the LLM does NOT count gate rows, write the summary file, classify the composite verdict, or render the nudge — those are deterministic and live in `review-skip-check.sh`, `review-summary-gen.sh`, `review-gate.sh review-gate-check`, and `review-nudge.sh` respectively.

### Worked Example

```text
$ /gaia-run-all-reviews {story_key}
# Step 2.2: review-skip-check.sh emits {"skip":["code-review","qa-tests","security-review","test-automate","test-review"],"run":["review-perf"]}
# Step 2.3: 1 LLM judgment fires (review-perf), gate row written PASSED
# Step 2.4: 5 SKIPPED entries recorded for the summary block
# Step 3:   review-summary-gen.sh writes the locked summary file
#           review-gate.sh review-gate-check exits 0 (COMPLETE)
#           review-nudge.sh emits the progressive nudge block

$ /gaia-run-all-reviews {story_key} --force
# Step 2.2: review-skip-check.sh --force emits {"skip":[],"run":["code-review","qa-tests","security-review","test-automate","test-review","review-perf"]}
# Step 2.3: all 6 LLM judgments fire; gate rows rewritten
# Summary block: zero SKIPPED entries; six verdicts.
```

A summary block with 5 SKIPPED + 1 ran reads (excerpt):

```text
- Code Review        SKIPPED (already PASSED)
- QA Tests           SKIPPED (already PASSED)
- Security Review    SKIPPED (already PASSED)
- Test Automation    SKIPPED (already PASSED)
- Test Review        SKIPPED (already PASSED)
- Performance Review PASSED — see report
```

## Operator Quickstart

Run the six review sub-agents (code, security, QA tests, test automation, test review, performance) against a story currently in `review` status. Each writes its report and updates the corresponding row of the story's Review Gate table. Already-PASSED reviews are skipped by default so re-runs are cheap; `--force` re-runs every reviewer.

**First-time invocation.**

```
/gaia-review-all {story_key}
```

This loads the story file, walks all six reviewers in canonical order, writes one review report per reviewer under `.gaia/artifacts/implementation-artifacts/.../reviews/`, updates the Review Gate table, and emits a locked summary block plus the progressive nudge for the next action.

**When to use which option.**

| You want to                                       | Run                                       |
|---------------------------------------------------|-------------------------------------------|
| Run only the reviewers not yet PASSED             | `/gaia-review-all <key>`                  |
| Re-run every reviewer regardless of prior verdict | `/gaia-review-all <key> --force`          |
| Check which review rows are still BLOCKED         | `/gaia-check-review-gate <key>`           |
| Run a single reviewer (e.g. security only)        | `/gaia-review-security <key>` directly    |

**Common gotchas.**

- The story MUST be in `review` status -- not `in-progress`, not `done`. Run `/gaia-dev-story` first to drive the story into `review`.
- Reviews run sequentially by design -- never reorder or parallelize the canonical order; the Review Gate table is a shared resource.
- The user-facing command is `/gaia-review-all` (canonical) -- `gaia-run-all-reviews` is the deprecated alias from sprint-37 and still works for backward compatibility.

## Critical Rules

- A story key argument MUST be provided. If missing, fail fast with "usage: /gaia-run-all-reviews [story-key] [--force] [--bind-head <sha>]".
- The story file MUST be resolvable via the shared `scripts/resolve-story-file.sh` helper which honors the canonical-first contract: `.gaia/artifacts/implementation-artifacts/epic-*/{story_key}-{slug}/story.md` first, then legacy `.gaia/artifacts/implementation-artifacts/epic-*/stories/{story_key}-*.md`, then legacy flat as final fallback. If the helper exits 1 (zero matches), fail with "story file not found for key {story_key}". Do NOT inline-hardcode the `docs/` glob — that breaks on `.gaia/`-canonical projects. After resolving, parse the resolved story file's YAML frontmatter `key:` field and compare it to the explicit story-key argument. If they differ, halt immediately before writing any report, gate row, or register entry.
- **Story worktree delivery.** The code tree resolved during the round-start sequence (step 1 of the round-start) is passed to every dispatched reviewer as `--worktree {code_tree}` in the skill args string. The orchestrator's own gate writes also use this resolved path to compute `_sha`. A merged-commit checkout is passed the same way, as `--worktree {code_tree}`; `review-order.sh check-worktree` accepts it, so the reviewers and the gate writes in this skill leave `{merged_commit}` empty. `--worktree` must be the LAST option in the args string; its value is the remainder of the string (supports paths with spaces).
- The story MUST be in `review` status. If not, fail with "story must be in review status before running reviews".
- `--force` and `--bind-head <sha>` are the ONLY supported flags. `--bind-head` re-runs every PASSED row bound to a commit other than `<sha>`. Any other flag (e.g., `--frce`) MUST be rejected with a usage error and a non-zero exit (AC-EC2).
- Reviews MUST run in this exact canonical order — never reordered, never parallel:
  1. Code Review (gaia-code-review) — gate "Code Review", short-name `code-review`
  2. QA Tests (gaia-qa-tests) — gate "QA Tests", short-name `qa-tests`
  3. Security Review (gaia-security-review) — gate "Security Review", short-name `security-review`
  4. Test Automation (gaia-test-automate) — gate "Test Automation", short-name `test-automate`
  5. Test Review (gaia-test-review) — gate "Test Review", short-name `test-review`
  6. Performance Review (gaia-review-perf) — gate "Performance Review", short-name `review-perf`
- **Heavy / light classification.** Reviewers that spawn test suites, mutation runs, or property-test subprocesses are **heavy**; the rest are **light**. Heavy reviewers acquire a slot from the system-wide counting semaphore (`scripts/lib/heavy-reviewer-slots.sh`) at the point where they execute external processes; the semaphore caps concurrent heavy reviewers to `review.max_concurrent_heavy_reviewers` (default 4, independent of `parallel_execution.max_parallel_dev_slots`). Classification:
  - **Heavy:** QA Tests (`qa-test-runner.sh` runs suites), Test Automation (`phase2-execute.sh` runs generated tests and coverage commands).
  - **Light:** Code Review, Security Review, Test Review, Performance Review (analysis-only, no subprocess execution).
  This skill routes reviews through the Skill tool and only documents the classification. The slot acquisition happens inside the heavy scripts themselves.
- **Action-skill exclusion.** `/gaia-test-automate` is an **action skill** whose default flow generates tests. The "Test Automation" judgment in slot #4 above is a review and MUST NOT run any action part of it: not the Approval Gate or execution phase of the default flow, and not `--scaffold`, `--add-scenario` or `--mutation`. Generation would mutate the codebase mid-review. Slot 4 runs `gaia:gaia-test-automate` only in a review-only entry point:
  - **merged commit** (the code tree is a merged-commit checkout): the merged-commit check, `--check-merged --commit <sha> --code-tree {code_tree} --run-id {run_id} --round {round_ordinal}`, where `<sha>` is the HEAD of the code tree. It runs the tests the File List names against the clean checkout and writes evidence and a report outside it; its evidence can back a PASSED row.
  - For a story worktree, run `PROJECT_ROOT="$PROJECT_ROOT" ${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh mode` first; a non-zero exit is a HALT with its stderr, never read as the default order.
  - **story worktree, `review-order.sh mode` prints `pre-push`** (the project reviews before push, `dev_story.review_before_merge: true`): the check before merge, `--check-worktree --run-id {run_id} --round {round_ordinal} --worktree {code_tree}`. It runs the tests the File List names in a temporary clean copy of the worktree's last commit, never in the worktree itself, and removes the copy afterwards. Its evidence names that commit and can back a PASSED row for that commit only: after a new commit, run it again. Files that are not committed stop it: exit 1 is a HALT with its stderr and no row is written. The evidence does not count for the squash-merge commit, which is another commit.
  - **story worktree, `review-order.sh mode` prints `default`**: the read-only review (Review Phases 1–7) with `--worktree {code_tree}`. It analyses and plans in a read-only fork, never enters the Approval Gate or the execution phase, and runs no tests. It can record FAILED with its report alone; it has no execution evidence, so it cannot record PASSED, and the row stays UNVERIFIED until the merged-commit check runs.

  The action flows of `/gaia-test-automate` are **triggered on demand** by:
  - explicit user invocation (`/gaia-test-automate {story_key}`),
  - `/gaia-review-qa` gap findings (uncovered ACs in `qa-test-cases-{story_key}.json`),
  - `/gaia-review-test` failure findings on missing automation coverage for a P0 AC.
  When triggered, `/gaia-test-automate` runs in its own context with the two-phase persona wiring (Phase 1 Sable, Phase 2 stack-developer per `agent-overlay.sh`).
- **Never short-circuit on failure.** If a reviewer returns FAILED, record the verdict and continue to the next reviewer. The entire purpose is to surface ALL issues in one pass.
- After each reviewer completes, update the Review Gate table via `review-gate.sh update` with `--sha "$_sha" --repo "$STORY_WORKTREE_PATH"` where `_sha` is computed in the SAME Bash snippet using the guarded `_wt_arg` / validation / refusal pattern (see the code blocks in Substep 2.3). Every gate write — per-gate, telemetry, consolidation rewrite, and dispatch-failed — MUST compute its own `_sha` from `{worktree}` in the same fenced block; reusing a `_sha` variable from an earlier Bash call is forbidden. Use the absolute plugin scripts path (`${CLAUDE_PLUGIN_ROOT}/scripts/`).
- If a reviewer crashes (unexpected non-zero exit / malformed verdict), record FAILED for that reviewer and continue (AC-EC7).
- If `review-gate.sh` fails to update a row, log the failure and continue to the next reviewer.
- If `review-skip-check.sh` returns malformed JSON (missing `skip` or `run` keys), HALT with a parse-error message identifying the failing script — do NOT silently treat all 6 as run (AC-EC3).
- If `review-summary-gen.sh` cannot write its output (read-only filesystem / permission denied), HALT with an explicit write-failure message; story status is left untouched (AC-EC8).
- If `review-gate.sh review-gate-check` returns an exit code outside `{0, 1, 2}`, treat the result as UNVERIFIED, log a warning, and proceed (AC-EC13). Do not crash.
- This skill does NOT transition story state. State transitions are owned by the state machine, not by the runner.

## Procedure

### Step 1: Validate Input

1. Parse the story key from the first positional argument and the optional `--force` and `--bind-head <sha>` flags (Substep 2.1 prep). Reject any other flag with a usage error and exit non-zero (AC-EC2). The `--bind-head` flag is optional; when absent the skip-check is SHA-blind (today's default behaviour).
2. **Brain-context loader.** With the story key now bound, run the brain-reliance loader for this workflow's entry stage. The loader checks governing-context availability and HALTs only when a cleanly-evaluated MANDATORY node is absent; otherwise it warns and continues (fail-open).

```bash
bash ${CLAUDE_PLUGIN_ROOT}/scripts/brain/brain-reliance-loader.sh gaia-run-all-reviews:review-entry --story-key "{story_key}"
```

3. Resolve the story file via `${CLAUDE_PLUGIN_ROOT}/scripts/resolve-story-file.sh {story_key}` (three-tier: per-story nested, legacy nested, legacy flat fallback). If zero matches, HALT with "story not found" before invoking any helper script. After resolving, compare the resolved file's frontmatter `key:` to the argument; halt on mismatch.
4. Read the story file frontmatter and verify `status: review`.
5. Read the current Review Gate table to confirm the section exists.

### Step 2: Thin-Orchestrator Procedure

Six substeps. Substeps 2.1–2.2 run once. Substeps 2.3–2.4 partition the canonical reviewer set across the LLM (judgment) and the summary block (skipped entries) according to the JSON `{skip, run}` partition emitted by `review-skip-check.sh`.

**Substep 2.1 — Validate input (already handled in Step 1).** Story key required; `--force` optional; HALT on unknown flags or missing story.

**Substep 2.2 — Skip-check.** Run:

```bash
bash ${CLAUDE_PLUGIN_ROOT}/scripts/review-skip-check.sh --story {story_key} [--force] [--bind-head <sha>]
```

(Use the absolute `${CLAUDE_PLUGIN_ROOT}/scripts/` prefix — this skill's directory contains only `SKILL.md`, no `scripts/` subdirectory. Bare `scripts/review-skip-check.sh` invocations fail with "No such file or directory".)

The script emits a single line of JSON: `{"skip":[...],"run":[...]}`. If `--force` was passed by the user, forward it verbatim to the helper — the script owns the bypass semantics (skip becomes `[]`, run becomes the full canonical list). If `--bind-head <sha>` was passed, forward it verbatim — the script moves PASSED rows bound to a different SHA into the `run` partition (stale after a fix commit). Without `--bind-head`, the partition is SHA-blind (today's default behaviour). Parse the JSON; if it lacks either the `skip` or `run` key, HALT with a parse error naming `review-skip-check.sh` (AC-EC3).

**Substep 2.2a — Resume detection.** Before starting a new round, call `register-write.sh round-info --story {key}` and check `escalation_state`. When it reads exactly `escalated`, the story was halted mid-escalation — skip the round-start sequence and re-present the three choices from Substep 2.4a without starting a new round or recounting. A `resolved:*` state means the user already acted — proceed normally. When the user picks a choice, call `register-write.sh resolve-escalation --story {key} --run-id {run_id} --choice {accept|descope|one-more-cycle}` to clear the escalation state, then execute the choice. This detection runs BEFORE `record-round` so the escalated round is not superseded.

**Abandoning a stopped or obsolete round.** When a previous round was stopped before it finished, or its evidence is known to be obsolete, and it should not be resumed, close it with `register-write.sh abandon-round --story {key} --run-id {run_id} --reason "<why>"` before starting the next round. Ask the user before abandoning a round that holds an unresolved escalation. An abandoned round takes no further writes, its evidence is never offered for carry-forward (a carry from or through it is refused, also when it was abandoned after the carry), the security gate state and the next packet's diff base and previous-round summary ignore it, `round-info` and `assert-round-complete` skip it, and it counts toward the fix-cycle cap only when a gate ran in it. Always start the next round with a new run id. Alternatively, when only one gate needs to reuse an earlier round's report while the rest of the round continues, use `register-write.sh carry-gate --story {key} --run-id {run_id} --gate <name> --from-run <source-run-id> --rationale "<why>"` to turn that gate from selected to carried inside the open round. The gate must have no report and no gate run recorded in this round yet, and at least one other gate must remain selected; the gate's review is then not dispatched.

**Substep 2.2b — Round-start sequence.** Before dispatching any gate, record the review round in the findings register. Execute these steps in order:

1. **Resolve the story's code tree.** Read the dev-story checkpoint (`resume-checkpoint.sh read --skill gaia-dev-story --latest`) and extract `.key_variables.worktree_path`, but **only when `.key_variables.story_key` equals the current story key** (parallel stories write their own checkpoints — a mismatched key must fall through). Verify the path still appears in `git worktree list`. Otherwise use the worktree `review-order.sh find-worktree --story-key {story_key}` prints: one on a branch of the story — `feat/`, `feature/`, `fix/`, `hotfix/` or `bugfix/`, then the key in any letter case, then `-` or the end of the name. For a merged story with no worktree, pass `--commit <sha>` to this skill: the code tree is then the checkout printed by `review-order.sh commit-checkout --story-key {story_key} --commit <sha>`, which refuses a commit that is not on the integration branch and is never changed by the reviews. Remove it at the end of the round with the same command and `--remove` (a changed checkout is refused and kept). Fall back to `${PROJECT_PATH}`. The resolved path is the code tree for the round.

2. **Call `round-info`** to discover the previous round:
   ```
   register-write.sh round-info --story {key}
   ```
   Parse `run_id`, `commit_sha`, and every `last_completed_run <gate> <run-id|none>` line. Exit 1 (no orchestrated round) means every gate reports `none` — proceed with all gates selected.

3. **Call `record-round`**, passing each selected gate from the `run` slice as `--gate <register-gate-name>=<reason>`, and each skip-list gate as either `--carry <gate>=<from-run-id>:<rationale>` when `round-info` reports a non-`none` `last_completed_run`, or promoted to the `run` slice: `--gate <gate>="no carryable evidence"` when `round-info` reports `none` — add the gate to the Step 2.3 `run` slice and remove it from the Step 2.4 SKIPPED lines. After the round is open, a gate that was selected to run can still be converted to a carry with `carry-gate` if the operator decides it does not need to re-run; the gate must have no report and no gate run yet, and the round must keep at least one selected gate so that the round's review is not empty.

4. **Obtain the new round's commit SHA** by calling `round-info --run-id {new-run-id}` after `record-round` and parsing the `commit_sha` line. Its `round_ordinal` line is `{round_ordinal}`, the number of this round, in every later step.

5. **When the previous SHA differs from the new round's SHA**, call `impact-assessment --story {key} --run-id {new} --from-run {old} --repo {tree}`.

6. **Collect scanner-first evidence** for the round. After the commit SHA is
   known (step 4), run:
   ```bash
   ${CLAUDE_PLUGIN_ROOT}/scripts/review-common/security/scanner-evidence.sh \
     --story {key} --run-id {new-run-id} --repo {code-tree}
   ```
   HALT the round on exit 1 (caller/config error) or exit 2 (incomplete
   evidence) — print the script's message naming each scanner, its state,
   and the remediation hint. On exit 0 with complete evidence, scanner
   findings are automatically written to the findings register (idempotent,
   one entry for each finding of a run, commit and scanner). A later call from the
   security gate for the same run-id and head SHA reuses the complete
   evidence without re-running any scanner or duplicating register entries.

7. **Build the review packet.** After scanner evidence (step 6), run:
   ```bash
   ${CLAUDE_PLUGIN_ROOT}/scripts/review-packet-builder.sh \
     --story {key} --run-id {new-run-id} --repo {code-tree}
   ```
   Assembles diff, files, CI, lint, scanner evidence and prior-round
   summary into `{story_dir}/review-packet-{N}.md`. Exit codes:
   **0** packet written, pass `--packet <path>` to gates;
   **1/3/7** HALT (caller error / secret detected / incomplete evidence);
   **4/5/6** WARNING, gates run without packet;
   any other non-zero, HALT. Print the builder's stderr on halt
   (section + rule on a secret hit; never the secret value).

HALT on any non-zero exit from a `register-write.sh` subcommand, except `round-info` exit 1 at round start (no previous round — proceed with all gates selected).

**Substep 2.3 — Run the `run` slice (Skill dispatch + report assertion + gate write).** For each canonical short-name in `run` (in canonical order), **dispatch the corresponding per-review skill via the Skill tool** (NEVER inline-judge). After the skill returns, **assert the per-review report file exists on disk** before writing the verdict. The verdict write itself uses the proof-of-execution contract:

```bash
_wt_arg="{worktree}"   # value of --worktree resolved from round-start step 1; empty when not available
_commit_arg="{merged_commit}"   # value of --commit (a merged story with no worktree); empty when not given
_ro="${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh"
unset STORY_WORKTREE_PATH
[ -z "$_wt_arg" ] || [ -z "$_commit_arg" ] || { echo "pass --worktree or --commit, not both" >&2; exit 1; }
if [ -n "$_wt_arg" ]; then
  [ -d "$_wt_arg" ] || { echo "--worktree path does not exist or is not a directory: $_wt_arg" >&2; exit 1; }
  git -C "$_wt_arg" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || { echo "--worktree path is not a git work tree: $_wt_arg" >&2; exit 1; }
  "$_ro" check-worktree --story-key "{story_key}" --path "$_wt_arg" || exit 1
  STORY_WORKTREE_PATH="$_wt_arg"
elif [ -n "$_commit_arg" ]; then
  _wt_path="$("$_ro" commit-checkout --story-key "{story_key}" --commit "$_commit_arg")" || exit 1
  STORY_WORKTREE_PATH="$_wt_path"
else
  _wt_path="$("${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh" find-worktree --story-key "{story_key}" 2>/dev/null)" \
    || { echo "cannot resolve story worktree for {story_key} — pass --worktree or --commit, or ensure a worktree on a branch of {story_key} exists" >&2; exit 1; }
  [ -d "$_wt_path" ] || { echo "resolved worktree path does not exist: $_wt_path" >&2; exit 1; }
  git -C "$_wt_path" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || { echo "resolved worktree is not a git work tree: $_wt_path" >&2; exit 1; }
  "$_ro" check-worktree --story-key "{story_key}" --path "$_wt_path" || exit 1
  STORY_WORKTREE_PATH="$_wt_path"
fi
# Derive the project root by walking up from the worktree (canonicalised).
_wt_abs="$(cd "$STORY_WORKTREE_PATH" 2>/dev/null && pwd -P)" \
  || { echo "cannot resolve worktree path to an absolute directory: $STORY_WORKTREE_PATH" >&2; exit 1; }
PROJECT_ROOT="$_wt_abs"
_walk_n=0
while [ "$PROJECT_ROOT" != "/" ] && [ "$_walk_n" -lt 64 ]; do
  [ -d "$PROJECT_ROOT/.gaia/config" ] && break
  PROJECT_ROOT="$(dirname "$PROJECT_ROOT")"
  _walk_n=$((_walk_n + 1))
done
[ -d "$PROJECT_ROOT/.gaia/config" ] \
  || { echo "no .gaia/config found above the story worktree — refusing to record the gate" >&2; exit 1; }
PROJECT_ROOT="$PROJECT_ROOT" "${CLAUDE_PLUGIN_ROOT}/scripts/resolve-story-file.sh" "{story_key}" >/dev/null 2>&1 \
  || { echo "story file for {story_key} not found under project root $PROJECT_ROOT — wrong project?" >&2; exit 1; }
_sha="$(git -C "${STORY_WORKTREE_PATH:?STORY_WORKTREE_PATH must be set to the story worktree}" rev-parse --verify HEAD^{commit})" \
  && [ "${#_sha}" -eq 40 ] \
  || { echo "cannot resolve the story worktree HEAD from STORY_WORKTREE_PATH — refusing to record the gate" >&2; exit 1; }
PROJECT_ROOT="$PROJECT_ROOT" bash ${CLAUDE_PLUGIN_ROOT}/scripts/review-gate.sh update --story {story_key} --gate "{gate_name}" \
  --verdict {PASSED|FAILED} --sha "$_sha" --repo "$STORY_WORKTREE_PATH" \
  --report <absolute-path-to-per-review-report> \
  [--execution-evidence <absolute-path-to-execution-evidence.json>]
# A merged-commit checkout is removed once the row is recorded (never forced).
[ -z "$_commit_arg" ] || "$_ro" commit-checkout --story-key "{story_key}" --commit "$_commit_arg" --remove
```

The `--sha` is obtained from the story worktree resolved during the round-start sequence. Set `STORY_WORKTREE_PATH` to the resolved code tree path before computing `_sha`. The same path is passed to each dispatched reviewer via `--worktree {code_tree}` in the skill args string. If `STORY_WORKTREE_PATH` is unset, empty, or does not resolve to a valid commit, the gate write MUST fail explicitly — never fall back silently to the current working directory or `PROJECT_PATH`.

For test-execution gates (`QA Tests`, `Test Automation`, `Test Review`), `--execution-evidence` is REQUIRED in addition to `--report` — the gate will refuse the verdict otherwise. One exception: a FAILED verdict on `Test Automation` or `Test Review` from a review-only pass that executed no tests is recorded with `--report` alone. A PASSED verdict always needs the execution evidence, and `QA Tests` always needs it. The dispatched skill is responsible for producing both files (only the report for that report-only FAILED case); the orchestrator only asserts their existence. `Test Review` runs no tests: its PASSED uses the Test Automation evidence of the same commit (the file the Test Automation row was recorded with), and `review-gate.sh` refuses it unless the Test Automation row is PASSED at the same full commit and the evidence's `head_sha` is that commit. Run slot 4 before slot 5 at the same commit.

Skill-dispatch contract:

```
For each short_name in run:
  1. Invoke via the Skill tool:
       Skill({skill: "gaia:<short-name-mapped-to-canonical-skill>", args: "{story_key} --run-id {run_id} --packet {packet_path} --worktree {code_tree}"})
     Canonical short-name → skill mapping (one canonical name per skill — the listed name is authoritative; deprecated_aliases live on the skill's own frontmatter):
       code-review     → gaia:gaia-code-review
       qa-tests        → gaia:gaia-review-qa
       security-review → gaia:gaia-review-security
       test-automate   → gaia:gaia-test-automate
                         (review-only entry point: for a merged-commit checkout,
                          args "{story_key} --check-merged --commit <sha> --code-tree {code_tree} --run-id {run_id} --round {round_ordinal}";
                          for a story worktree in the review-before-push order,
                          args "{story_key} --check-worktree --run-id {run_id} --round {round_ordinal} --worktree {code_tree}";
                          for a story worktree in the default order, the read-only review (Review Phases 1–7)
                          with the args above; see the action-skill exclusion)
       test-review     → gaia:gaia-review-test
       review-perf     → gaia:gaia-review-perf

  2. After the skill returns, derive the expected report path from the
     CANONICAL_REPORT_RELPATHS table (the same table review-summary-gen.sh
     uses) with the round applied: `resolve-review-report-path.sh --key
     {story_key} --type <type> --round {round_ordinal}`, the same path the
     skill wrote. The merged-commit check and the check before merge print their report path instead
     (`report:` line); use that one. Assert `[ -f "$report_path" ]` — if the report file is absent,
     HALT with an explicit message naming the gate, the expected path, and
     directing the operator to re-dispatch the review skill. Do NOT write
     a PASSED verdict for a gate with no on-disk report.

  3. Read the verdict from the skill's emitted report (the per-review
     skill's contract emits a "Verdict: PASSED|FAILED" line in the report
     body — orchestrators MUST parse the actual report rather than
     self-judge).

  4. Write the verdict via review-gate.sh update with --report (and
     --execution-evidence for test-execution gates). Pass telemetry
     flags so the per-gate telemetry line records non-null timing:

     ```bash
     _wt_arg="{worktree}"   # value of --worktree resolved from round-start step 1; empty when not available
     _commit_arg="{merged_commit}"   # value of --commit (a merged story with no worktree); empty when not given
     _ro="${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh"
     unset STORY_WORKTREE_PATH
     [ -z "$_wt_arg" ] || [ -z "$_commit_arg" ] || { echo "pass --worktree or --commit, not both" >&2; exit 1; }
     if [ -n "$_wt_arg" ]; then
       [ -d "$_wt_arg" ] || { echo "--worktree path does not exist or is not a directory: $_wt_arg" >&2; exit 1; }
       git -C "$_wt_arg" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
         || { echo "--worktree path is not a git work tree: $_wt_arg" >&2; exit 1; }
       "$_ro" check-worktree --story-key "{story_key}" --path "$_wt_arg" || exit 1
       STORY_WORKTREE_PATH="$_wt_arg"
     elif [ -n "$_commit_arg" ]; then
       _wt_path="$("$_ro" commit-checkout --story-key "{story_key}" --commit "$_commit_arg")" || exit 1
       STORY_WORKTREE_PATH="$_wt_path"
     else
       _wt_path="$("${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh" find-worktree --story-key "{story_key}" 2>/dev/null)" \
         || { echo "cannot resolve story worktree for {story_key} — pass --worktree or --commit, or ensure a worktree on a branch of {story_key} exists" >&2; exit 1; }
       [ -d "$_wt_path" ] || { echo "resolved worktree path does not exist: $_wt_path" >&2; exit 1; }
       git -C "$_wt_path" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
         || { echo "resolved worktree is not a git work tree: $_wt_path" >&2; exit 1; }
       "$_ro" check-worktree --story-key "{story_key}" --path "$_wt_path" || exit 1
       STORY_WORKTREE_PATH="$_wt_path"
     fi
     _wt_abs="$(cd "$STORY_WORKTREE_PATH" 2>/dev/null && pwd -P)" \
       || { echo "cannot resolve worktree path to an absolute directory: $STORY_WORKTREE_PATH" >&2; exit 1; }
     PROJECT_ROOT="$_wt_abs"
     _walk_n=0
     while [ "$PROJECT_ROOT" != "/" ] && [ "$_walk_n" -lt 64 ]; do
       [ -d "$PROJECT_ROOT/.gaia/config" ] && break
       PROJECT_ROOT="$(dirname "$PROJECT_ROOT")"
       _walk_n=$((_walk_n + 1))
     done
     [ -d "$PROJECT_ROOT/.gaia/config" ] \
       || { echo "no .gaia/config found above the story worktree — refusing to record the gate" >&2; exit 1; }
     PROJECT_ROOT="$PROJECT_ROOT" "${CLAUDE_PLUGIN_ROOT}/scripts/resolve-story-file.sh" "{story_key}" >/dev/null 2>&1 \
       || { echo "story file for {story_key} not found under project root $PROJECT_ROOT — wrong project?" >&2; exit 1; }
     _sha="$(git -C "${STORY_WORKTREE_PATH:?STORY_WORKTREE_PATH must be set to the story worktree}" rev-parse --verify HEAD^{commit})" \
       && [ "${#_sha}" -eq 40 ] \
       || { echo "cannot resolve the story worktree HEAD from STORY_WORKTREE_PATH — refusing to record the gate" >&2; exit 1; }
     PROJECT_ROOT="$PROJECT_ROOT" bash scripts/review-gate.sh update --story {story_key} --gate "{gate_name}" \
       --verdict {verdict} --sha "$_sha" --repo "$STORY_WORKTREE_PATH" --report {report_path} \
       --started-at {gate_start_epoch_ms} \
       --token-estimate {token_estimate_from_throughput_telemetry} \
       --telemetry-round {round_ordinal} \
       --telemetry-run-id {run_id}
     # A merged-commit checkout is removed once the row is recorded (never forced).
     [ -z "$_commit_arg" ] || "$_ro" commit-checkout --story-key "{story_key}" --commit "$_commit_arg" --remove
     ```

     **Value sources:**
     - `--started-at`: record `$(perl -MTime::HiRes=time -e 'printf "%d", time*1000')` immediately before dispatching the gate skill; the writer computes `ended-at` at write time.
     - `--token-estimate`: reuse the estimate from `throughput-telemetry.sh` when available; null otherwise.
     - `--telemetry-round`: the 1-based number of this review round, from the `round_ordinal` line of `round-info`.
     - `--telemetry-run-id`: the run ID minted at the start of Step 2.

  4b. Call `register-write.sh record-round-report --story {key} --run-id {run_id} --gate {register_gate_name} --report {report_path} --verdict {verdict}` to record the gate's report path, hash and verdict in the round. `{report_path}` is the path from step 2, with this round's suffix. This is the only caller; the review skills do not record their report themselves. The `{verdict}` is the same value the review step just recorded for this gate (the value given to `review-gate.sh update --verdict`).

  5. If the skill dispatch itself fails (skill not installed, subagent
     errors before returning), record a FAILED verdict with
     `--report-missing-reason "dispatch-failed: <reason>"` and `--sha "$_sha" --repo "$STORY_WORKTREE_PATH"`
     (computed with the same guarded `_wt_arg` / validation / refusal pattern
     from step 4 — the dispatch-failed write MUST NOT reuse a `_sha` from an
     earlier Bash call), prefixed with `PROJECT_ROOT="$PROJECT_ROOT"` (derived
     from the canonicalised walk-up, same as step 4). The cap-and-continue
     rule still applies — proceed to the next entry in run.
```

**The "Per-reviewer LLM judgment blocks" pattern from the legacy SKILL.md is RETIRED.** Inline self-judgment by the orchestrator is forbidden; the per-review skills are the single source of verdicts. If a per-review skill is missing or broken, that is a defect to file — NOT a license for the orchestrator to substitute its own judgment.

**Substep 2.3b — Findings register consolidation.** After all selected gates finish, the orchestrator consolidates the shared findings register.

**Run ID lifecycle.** The orchestrator mints ONE run ID per review round at the start of Step 2, before any gate dispatch. The format is `round-<YYYYMMDD>T<HHMMSS>Z-<PID>` (e.g., `round-20260101T120000Z-12345`). The run ID is passed to every gate dispatch as a `--run-id` argument in the skill's `args` string:

```
Skill({skill: "gaia:<skill-name>", args: "{story_key} --run-id {run_id}"})
```

Each dispatched review skill forwards it to `register-write.sh record-run --run-id {run_id}`. When the skill does not receive `--run-id`, it falls back to minting a standalone ID — this is the backward-compatible solo-invocation path, not the orchestrated path.

**Short-name to register gate-name mapping.** The `register-write.sh gate-status` and `record-run` subcommands validate gate names against a fixed allowlist. The orchestrator short-names do not always match the register gate names. Use this mapping when calling `gate-status`:

| Orchestrator short-name | Register gate name     |
|-------------------------|------------------------|
| `code-review`           | `code-review`          |
| `qa-tests`              | `qa-tests`             |
| `security-review`       | `security-review`      |
| `test-automate`         | `test-automate`        |
| `test-review`           | `test-review`          |
| `review-perf`           | `performance-review`   |

The consolidation steps are:

1. **Gate status.** For each selected gate, call `register-write.sh gate-status --story {key} --run-id {run_id} --gate {register_gate_name}`. Result `RAN` means the gate completed this round. `UNVERIFIED` means the gate did not record a run (absent or errored). An `UNVERIFIED` gate is NEVER read as "zero blockers".
2. **Triage non-blocking entries.** Call `register-write.sh triage-nonblocking --story {key} --run-id {run_id}` to deterministically move non-blocking open entries to disposition `triage` with auto-derived owner and priority. Disagreement entries (mixed blocking ratings, no resolution) stay open.
3. **Re-resolve each gate.** For each selected gate whose `gate-status` returned `RAN`, re-resolve with `verdict-resolver.sh --register {register_path} --gate {gate}` (the register gate name, so each gate is judged only on the findings it raised or rated), adding `--analysis-results` and `--execution-evidence` when the gate produces those files. A gate whose `gate-status` returned `UNVERIFIED` is NOT re-resolved; its Review Gate row is written as `UNVERIFIED`. Rewrite each gate's row via `review-gate.sh update` with the re-resolved verdict, passing `--sha "$_sha" --repo "$STORY_WORKTREE_PATH"`, `--report` and `--execution-evidence` for the gates that require them (see the reference table above). Every consolidation gate write MUST compute its own `_sha` from `{worktree}` using the same guarded `_wt_arg` / validation / `unset STORY_WORKTREE_PATH` pattern shown in the Substep 2.3 block — never reuse a `_sha` variable from an earlier Bash call — and prefix the `review-gate.sh update` call with `PROJECT_ROOT="$PROJECT_ROOT"` (derived from the canonicalised walk-up).

   The per-gate analysis-results and execution-evidence paths live in `.gaia/state/review/<gate>/{story_key}/` (written by each gate's Phase 3A, not alongside the review report):

   | Register gate name   | `--analysis-results`                                                         | `--execution-evidence`                                                        |
   |----------------------|------------------------------------------------------------------------------|-------------------------------------------------------------------------------|
   | `code-review`        | `.gaia/state/review/code-review/{story_key}/analysis-results.json`           | —                                                                             |
   | `qa-tests`           | `.gaia/state/review/qa-tests/{story_key}/analysis-results.json`              | `.gaia/state/review/qa-tests/{story_key}/execution-evidence.json`             |
   | `security-review`    | —                                                                            | —                                                                             |
   | `test-automate`      | `.gaia/state/review/test-automate/{story_key}/analysis-results.json`         | `.gaia/state/review/test-automate/{story_key}/{story_key}-<sha>-check-merged-evidence.json` (the merged-commit check, or the check before merge in the review-before-push order; a read-only review on a worktree has none and records FAILED or UNVERIFIED) |
   | `test-review`        | `.gaia/state/review/test-review/{story_key}/analysis-results.json`           | the Test Automation evidence of the same commit (the `test-automate` file in this table, at the same `<sha>`) |
   | `performance-review` | —                                                                            | —                                                                             |

   The re-resolve command for each gate therefore is:

   ```bash
   # code-review, test-automate, test-review (analysis-results only)
   verdict-resolver.sh --register {register_path} --gate {gate} \
     --analysis-results .gaia/state/review/{gate}/{story_key}/analysis-results.json

   # test-automate and test-review when the merged-commit check or the check before merge wrote evidence:
   # both pass the Test Automation evidence of the same commit
   verdict-resolver.sh --register {register_path} --gate {gate} \
     --analysis-results .gaia/state/review/{gate}/{story_key}/analysis-results.json \
     --execution-evidence .gaia/state/review/test-automate/{story_key}/{story_key}-<sha>-check-merged-evidence.json

   # qa-tests (analysis-results + execution-evidence)
   verdict-resolver.sh --register {register_path} --gate qa-tests \
     --analysis-results .gaia/state/review/qa-tests/{story_key}/analysis-results.json \
     --execution-evidence .gaia/state/review/qa-tests/{story_key}/execution-evidence.json

   # security-review, performance-review (register only, no analysis document)
   verdict-resolver.sh --register {register_path} --gate {gate}
   ```
4. **Write findings rows.** Call `register-write.sh findings-rows --story {key} --run-id {run_id}` to write triage-disposition entries as pipe-delimited rows in the story's Findings section. Re-running is idempotent — existing rows are not duplicated.
5. **Composite verdict.** An `UNVERIFIED` gate is passed as `BLOCKED` to `composite-verdict-aggregator.sh`. The composite comes from `review-gate.sh review-gate-check`.

**Substep 2.4 — Record SKIPPED entries for the `skip` slice.** For each canonical short-name in `skip`, record a "SKIPPED (already PASSED)" line for the eventual summary block. The summary script (Step 3) consumes the current gate state directly, so SKIPPED rows already at PASSED need no rewrite.

#### Per-reviewer skill-dispatch reference table

**This table is THE single source of truth for review-report paths.** `review-summary-gen.sh` (proof-of-execution), `review-skip-check.sh`, `review-gate.sh`, and the six per-review skills all resolve report paths from this table — there is NO divergent per-skill hardcoded path. The path column gives the read-side resolution contract.

**Per-story `reviews/` home — single-source resolver.** The NEW canonical home for each review report is the per-story `reviews/` subdir: `…/epic-E{N}-{slug}/E{N}-S{M}-{slug}/reviews/<type>-{key}.md` (type-FIRST basenames, identical to the flat form). The six review skills no longer hard-code their write directory — each resolves it via the shared `${CLAUDE_PLUGIN_ROOT}/scripts/resolve-review-report-path.sh --key {key} --type <type>` helper, which returns the per-story `reviews/` path (and creates the dir) for new-layout stories and the flat `implementation-artifacts/<type>-{key}.md` path otherwise. The flat path in the table below is the read-side fallback during the migration window — `review-summary-gen.sh`'s proof-of-execution check accepts a report at EITHER home (it greps `*/{key}-*/reviews/<basename>` when the flat path is absent), so a report written to the per-story `reviews/` dir is never flagged MISSING. The canonical table in this skill remains the single source of the BASENAME (type-first); the resolver is the single source of the DIRECTORY.

Each row names the canonical short-name, the skill to dispatch, the canonical gate name written to the Review Gate, the expected report file path, and whether `--execution-evidence` is required.

| Short-name        | Dispatch                       | Gate name             | Report path                                                        | Execution evidence? |
|-------------------|--------------------------------|-----------------------|--------------------------------------------------------------------|---------------------|
| `code-review`     | `gaia:gaia-code-review`        | `Code Review`         | `.gaia/artifacts/implementation-artifacts/code-review-{key}.md`               | No                  |
| `qa-tests`        | `gaia:gaia-qa-tests`           | `QA Tests`            | `.gaia/artifacts/implementation-artifacts/qa-tests-{key}.md`                  | **Yes**             |
| `security-review` | `gaia:gaia-review-security`    | `Security Review`     | `.gaia/artifacts/implementation-artifacts/security-review-{key}.md`           | No                  |
| `test-automate`   | `gaia:gaia-test-automate`      | `Test Automation`     | `.gaia/artifacts/implementation-artifacts/test-automate-review-{key}.md`      | **Yes** for PASSED (the merged-commit check's evidence) |
| `test-review`     | `gaia:gaia-test-review`        | `Test Review`         | `.gaia/artifacts/implementation-artifacts/test-review-{key}.md`               | **Yes** for PASSED (the Test Automation evidence of the same commit) |
| `review-perf`     | `gaia:gaia-review-perf`        | `Performance Review`  | `.gaia/artifacts/implementation-artifacts/performance-review-{key}.md`        | No                  |

> **Latest-round rule.** The table gives the round 1 names. Reports of earlier
> rounds are kept: round N (N >= 2) of a gate is `<type>-{key}-passN.md` next to
> it. A reader that needs one report per gate takes the highest `-passN`, and
> the plain name only when there is none. `review-summary-gen.sh` and the
> retro's review extraction do this. Security reports named by date already
> keep earlier ones with a same-day number.

> **Type-first naming reconciliation.** These paths were
> corrected to the type-prefix-FIRST convention (`<type>-{key}.md` under
> `implementation-artifacts/`) that the six per-review skills actually write to
> (verified on disk: `code-review-{key}.md`, `qa-tests-{key}.md`,
> `test-automate-review-{key}.md`, `test-review-{key}.md`, etc.). The prior
> reversed `{key}-<type>.md` form — and the stray `test-artifacts/` directory on
> the test-aligned rows — disagreed with the type-first convention, made `review-summary-gen.sh`'s
> proof-of-execution check flag every report MISSING, and risked a
> `check-deps.sh` `{key}-*.md` glob collision (a key-first report basename
> collides with the story-file glob). The per-review SKILL.md write
> paths were already type-first-correct and are deliberately UNCHANGED.

Under the `.gaia/` consolidation, the prefix `docs/` may resolve to `.gaia/artifacts/` — the report paths are constructed via `${GAIA_ARTIFACTS_DIR}` per `gaia-paths.sh`. Both layouts are accepted by `review-gate.sh --report`.

### Step 2.5: Manual-test dispatch (for `manual_verification: true` stories)

> Deterministic, scripts-over-LLM. The LLM does not dispatch surfaces or judge the manual-test verdict — `manual-test-review-dispatch.sh` does.

After the six canonical reviews finish (Substeps 2.3–2.4) and BEFORE the summary, run the manual-test dispatch helper for the story. This closes the gap where a story declaring `manual_verification: true` could reach `done` with no functional verification (the surface dispatch + ledger gate existed, but nothing in the per-story review ever produced a verdict — so a silently-broken / unwired feature shipped green):

```bash
bash ${CLAUDE_PLUGIN_ROOT}/scripts/manual-test-review-dispatch.sh --story {story_key}
```

- For a story that does NOT declare `manual_verification: true`, the helper is a clean no-op (exit 0, nothing recorded) — the common case is unaffected, no new mandatory step.
- For a `manual_verification: true` story, the helper resolves a REAL functional target (the `sprint_review.manual_test.api_command` for the api surface — the story key is NOT a runnable command), runs the surface check (REUSING `gaia-test-manual`'s `dispatch-surface.sh`), and records the verdict to the review-gate `manual-test` ledger gate via `review-gate.sh --plan-id`.
- The mapping is **fail-closed**, because the story author asserted that verification is REQUIRED: only a surface verdict that actually ran and PASSED records `PASSED` (exit 0); a real FAILED records `FAILED` (exit 3); and anything that did NOT actually verify — no resolvable functional target, SKIPPED, PENDING, an adapter error, or an absent verdict — records `UNVERIFIED` (exit 4). A SKIPPED surface is NOT a pass here: the absence of execution for a story that requires verification is an unmet requirement, not a green gate.
- Surface the helper's stderr to the user. A non-zero exit (3 = FAILED, 4 = UNVERIFIED) means the manual-test gate is not PASSED — the story should NOT be transitioned to `done` until the functional verification actually runs and passes. The transition is gated by the advisory/gating consumer in `transition-story-status.sh` (review→done): for a `manual_verification: true` story, ANY non-PASSED manual-test verdict (FAILED, UNVERIFIED, or absent) triggers the gate. Behavior is controlled by `review_gate.manual_test_mode` (advisory WARNING by default; `gating` blocks the transition).

### Step 3: Generate Summary (deterministic three-call sequence)

> Summary file is written by script, not LLM. The LLM produces optional one-line synopses via `--synopsis-file`; everything else is deterministic.

**Substep 2.4a — Fix-cycle cap check.** After consolidation and before the scope-revision check, run the fix-cycle cap check. This runs BEFORE `complete-round` so that a round with an errored gate counts toward the cap at its decision point.

1. Call `register-write.sh count-rounds --story {key} --current-verdict {PASSED|FAILED}` where the verdict is the composite result of the round just consolidated. The subcommand resolves the configured cap from project config (falling back to the default of 2) and returns `round_count`, `max_fix_cycles`, and `escalate true|false`. The `--current-verdict` flag tells the subcommand the verdict of the current open round at the decision point.

2. When `escalate true`:
   - Call `register-write.sh record-escalation --story {key} --run-id {run_id} --round-count {N} --max-cycles {M}` to persist the escalation state before asking the user.
   - Present AskUserQuestion with exactly three choices:
     - **accept override**: if any critical security finding is unresolved or the security gate has no completed report (UNVERIFIED or FAILED without report), block the accept and show each blocking finding's OWASP category and impact. Otherwise, call `register-write.sh record-accept-override` to record the decision, then call `register-write.sh resolve-escalation --story {key} --run-id {run_id} --choice accept` to clear the escalation state. Accept does NOT move the story past the review gate — that stays an explicit human step.
     - **descope to backlog**: call `register-write.sh resolve-escalation --story {key} --run-id {run_id} --choice descope`, then run `transition-story-status.sh {key} --to blocked` then `transition-story-status.sh {key} --to backlog` (the two sanctioned transitions for descope).
     - **one more cycle**: call `register-write.sh resolve-escalation --story {key} --run-id {run_id} --choice one-more-cycle`, then proceed to a new round. Grants exactly one further round before escalating again.

3. When `escalate false`: proceed to the scope-revision check and `complete-round` as before. A passing round stops the counter and never escalates.

For the security carve-out (blocking accept override):
- Call `security-report-reader.sh --story {key}` to enumerate critical security findings.
- Also check the current round's security gate: if its verdict is UNVERIFIED or it was recorded FAILED with no completed security report (a carried-over security gate with a completed report from an earlier round of the same story counts as assessed), block accept.
- A finding counts as resolved once it has disposition `resolved` or carries a complete sign-off record (all six fields: risk_accepted_by, owasp_category, impact, finding_id, round, timestamp via `register-write.sh sign-off-finding`).

**Substep 2.4b — Scope-revision check and round completion.** After consolidation and before the summary write:

1. **Call `round-info`** again and compare `current_version` vs `accepted_version`. On a mismatch, HALT and ask the user to classify the change:
   - For `essential_missing_requirement`: call `register-write.sh record-scope-revision --story {key} --run-id {run_id} --kind essential_missing_requirement --decision {text} --reassess {gate} ...`. After recording, re-run each reassessed gate under the same run id, record its report via `record-round-report --verdict {verdict}`, then re-run the consolidation steps (gate-status, triage, re-resolve, findings-rows) for the reassessed gates.
   - For `unrelated_enhancement`: call `register-write.sh record-scope-revision --story {key} --run-id {run_id} --kind unrelated_enhancement --decision {text} --followon {story-key}`. Tell the user to revert the out-of-scope AC edit, then re-run `complete-round`.

2. **Call `complete-round`** — this runs after consolidation and before the summary write:
   ```
   register-write.sh complete-round --story {key} --run-id {run_id} --repo {tree} --verdict {PASSED|FAILED}
   ```
   HALT on any non-zero exit.

3. **Pass round-awareness flags to the summary writer.** The `--requirement-version` value is the round's `accepted_version` from the `round-info` output. Validate each value against its pattern before passing:
   ```
   _re_round_id='^round-[0-9]{8}T[0-9]{6}Z-[0-9]+$'
   _re_sha='^([0-9a-f]{40}|[0-9a-f]{64})$'
   _re_reqver='^sha256:[0-9a-f]{64}$'
   ```

After Substeps 2.3–2.4 finish, run the three deterministic helper scripts in fixed order:

1. **Write the summary file** via `review-summary-gen.sh`:

   ```bash
   bash scripts/review-summary-gen.sh --story {story_key} --run-id {run_id} --commit-sha {sha} --requirement-version {accepted_version} [--synopsis-file <path>]
   ```

   The script reads the current Review Gate table and writes the V1-locked schema to `.gaia/artifacts/implementation-artifacts/{story_key}-review-summary.md`. If the script exits non-zero with a write failure (read-only filesystem / permission denied), HALT with an explicit write-failure message; story status is left untouched (AC-EC8).

2. **Compute the composite verdict** via `review-gate.sh review-gate-check` and use its **exit code** as the single source of truth:

   ```bash
   bash scripts/review-gate.sh review-gate-check --story {story_key}
   ```

   - exit 0 → COMPLETE (all six PASSED)
   - exit 1 → BLOCKED (any FAILED — FAILED dominates over PENDING) (AC-EC14)
   - exit 2 → PENDING (any UNVERIFIED, no FAILED)
   - any other exit code → treat as UNVERIFIED, log a warning, do not crash (AC-EC13)

   The LLM MUST NOT recompute the verdict by counting rows — the exit code is the contract.

3. **Emit the progressive nudge block** via `review-nudge.sh` and surface its stdout to the user:

   ```bash
   bash scripts/review-nudge.sh --story {story_key}
   ```

   The nudge block branches on the composite outcome (ALL PASSED → COMPLETE; N FAILED → BLOCKED with a "Blocking gates" list; N UNVERIFIED → PENDING with a "Pending gates" list).

4. **Write review telemetry** after the composite verdict is known. Build a JSON object mapping each gate name to its verdict, then call the telemetry writer twice: a round-summary for every round, and a story-total when the composite is COMPLETE.

   ```bash
   # Build the per-gate verdict map (jq --arg per gate).
   _gates_json="$(jq -nc \
     --arg g1 "{code_verdict}" --arg g2 "{qa_verdict}" \
     --arg g3 "{security_verdict}" --arg g4 "{test_auto_verdict}" \
     --arg g5 "{test_review_verdict}" --arg g6 "{perf_verdict}" \
     '{"Code Review":$g1,"QA Tests":$g2,"Security Review":$g3,
       "Test Automation":$g4,"Test Review":$g5,"Performance Review":$g6}')"

   bash scripts/review-telemetry-writer.sh round-summary \
     --story {story_key} --round {round_ordinal} \
     --composite-verdict {composite} \
     --total-duration-ms {total_ms} --total-tokens {total_tokens} \
     --gates-json "$_gates_json"

   # When the composite is COMPLETE (all six PASSED), append a story-total.
   if [ "{composite}" = "COMPLETE" ]; then
     bash scripts/review-telemetry-writer.sh story-total \
       --story {story_key} --round {round_ordinal} \
       --composite-verdict COMPLETE \
       --total-duration-ms {total_ms} --total-tokens {total_tokens} \
       --gates-json "$_gates_json"
   fi
   ```

   The telemetry writer is non-blocking: failures are logged and the review flow continues.

   **Value sources for round-summary / story-total:**
   - `{round_ordinal}`: the 1-based ordinal of this review round, same value passed to the per-gate telemetry flags.
   - `{composite}`: the composite verdict string from `review-gate.sh review-gate-check` (COMPLETE / BLOCKED / PENDING).
   - `{total_ms}`: sum of the per-gate `duration_ms` values recorded in the gate-entry lines for this round. Null when any gate's start time was absent.
   - `{total_tokens}`: sum of the per-gate `token_estimate` values. Null when no gate supplied a token estimate.
   - Per-gate verdicts: the six verdicts read from the Review Gate table after all gates finish (PASSED / FAILED / UNVERIFIED).

### Step 4: Composite Verdict GATING

> The composite verdict is **GATING**, not informational. The deterministic shell aggregator at `scripts/review-common/composite-verdict-aggregator.sh` consumes per-gate verdicts (APPROVE | REQUEST_CHANGES | BLOCKED produced by the verdict-resolver.sh path) and emits a composite verdict mapped to the Review Gate vocabulary (PASSED | FAILED). The aggregation path is 100% shell — no LLM — and is invariant under YOLO mode.

After Step 3 emits the nudge block, the orchestrator MUST run the composite aggregator with the per-gate verdicts surfaced by the verdict-resolver runs.

**Conditional-skip evaluation.** Before invoking the aggregator, the orchestrator runs the deterministic conditional-trigger evaluator to decide whether the conditional gates (a11y, mobile) are included or skipped. The evaluator reads `compliance.ui_present` and `platforms[]` from the resolved project-config and emits drop-in argv fragments that the orchestrator forwards verbatim into the aggregator call:

```bash
bash scripts/review-common/conditional-trigger-eval.sh
# stdout (when ui_present=false and platforms excludes mobile):
#   a11y=skipped
#   a11y_reason=compliance.ui_present: false
#   mobile=skipped
#   mobile_reason=platforms[] excludes mobile
#   --skip-a11y "compliance.ui_present: false"
#   --skip-mobile "platforms[] excludes mobile"
```

The orchestrator then composes the aggregator invocation:

```bash
bash scripts/review-common/composite-verdict-aggregator.sh \
  --code <verdict> --qa <verdict> --test <verdict> \
  --security <verdict> --perf <verdict> \
  ( --a11y <verdict> | --skip-a11y "compliance.ui_present: false" ) \
  ( --mobile <verdict> | --skip-mobile "platforms[] empty" )
```

**Skip-rule semantics:** Skipped conditional gates appear in the aggregator's `skipped=` enumeration with their skip reason. They contribute neutrally to the precedence chain — only included gates' verdicts count toward `BLOCKED > REQUEST_CHANGES > APPROVE`. The composite report enumerates included gates (with verdict) and skipped gates (with reason) so reviewers can see at a glance which gates fired.

**Degenerate-case safety net (AC-EC3):** Should every gate end up skipped (a configuration-error scenario where all gates are conditional and no condition is met), the orchestrator passes `--allow-zero-included` along with `--skip-<gate>` flags for the always-on gates as well. The aggregator emits a `WARNING: No review gates included` line and `composite=APPROVE`. This is a configuration-error safety net — never a normal flow — and the WARNING is the explicit signal that project-config needs review.

The aggregator emits `composite=<APPROVE|REQUEST_CHANGES|BLOCKED>` and `review_gate=<PASSED|FAILED>` plus the included / skipped enumeration. The composite verdict is then evaluated against the seven-day post-flip grace window via `scripts/review-common/grace-window.sh`:

- **WARNING mode (within 7 calendar days of the flip):** the composite verdict is surfaced with a resolution recommendation; transition to `done` is still possible.
- **BLOCK mode (after 7 calendar days):** if `composite ∈ {REQUEST_CHANGES, BLOCKED}`, the story cannot transition past `review`. The orchestrator HALTs the transition until either (a) the underlying gate is resolved and re-reviewed, or (b) the maintainer invokes `/gaia-correct-course` to move the story off `review` to a remediation track.

YOLO mode does NOT bypass composite gating — consistent with the CRITICAL-still-halts rule. The aggregator output is byte-identical across runs for byte-identical inputs.

#### Idempotency invariant

Re-invocation with unchanged gate state MUST produce a byte-identical summary file and nudge block. Determinism comes from the scripts. The SKILL.md just calls them in fixed order — it never inserts timestamps, randomness, or LLM-generated commentary into the summary file or the nudge block.

## Mode B Readiness

> **Driving teammate turns (MANDATORY under team orchestration).** Declaring
> readiness above sets up the spawn / relay / shutdown bookkeeping seams — it does
> NOT by itself drive a teammate. When `SESSION_MODE == team`, the orchestrator
> MUST drive each teammate turn per the canonical **Mode B teammate round-trip
> contract** at `knowledge/mode-b-round-trip-contract.md`: emit a real
> `SendMessage(to: <handle>)` whose message ends with the reply-routing reminder,
> let the teammate reply via `SendMessage(to: team-lead)` (one-shot re-prompt on
> idle-without-reply; never fabricate the reply), then relay the received body to
> the transcript / artifact. The bridge functions named above are bookkeeping
> only; the round-trip itself is an orchestrator-driven, main-turn loop.
>
> **No discretionary Mode A fall-through.** The team-mode round-trip is mandatory
> when the session resolves to team orchestration — "it is a small / focused /
> quick step" is NOT a license to fall back to one-shot Mode A, and a slow reply
> is the cross-turn-boundary case (wait or re-prompt once), not a fallback
> trigger. The ONLY legitimate fall-through is a real `MODE_B_FALLBACK` token
> emitted by the bridge at spawn time (substrate genuinely unavailable).

This skill is Mode B-ready for its ORCHESTRATION only. The shared execution bridge library at `${CLAUDE_PLUGIN_ROOT}/scripts/lib/execution-mode-b-bridge.sh` (layered on `${CLAUDE_PLUGIN_ROOT}/scripts/lib/dispatch-teammate.sh`) supplies the team-orchestration seam — but this skill deliberately uses NONE of its spawn/relay machinery for the six reviewers themselves.

- **Reviewers stay one-shot / clean-room — NON-NEGOTIABLE.** The six reviewers (code, security, QA tests, test automation, test review, performance) MUST remain one-shot subagents that judge from a clean context. They are NEVER spawned as persistent teammates. This is the clean-room invariant: a reviewer that shared a session's working context could not render an independent verdict. None of these reviewer personas appears in any teammate roster for this skill.
- **No reviewer teammate roster.** This skill declares no Mode B teammate roster of reviewer personas. The clean-room gate in the shared library (driven by `knowledge/reviewer-personas.txt`) fails closed and refuses to create a teammate for any reviewer persona, so even an errant `execution_spawn_subagent` call against a reviewer is blocked before any teammate exists.
- **Spawn seam (non-reviewer only).** If a future non-reviewer helper persona is ever needed, it would be obtained via `execution_spawn_subagent <non-reviewer-persona> "gaia-run-all-reviews"`; reviewers are explicitly out of scope for that seam.
- **Shutdown seam.** At skill exit the orchestration calls `execution_shutdown`, which delegates to `shutdown_all` so no teammate pane is left orphaned. With reviewers kept one-shot, there is normally nothing to tear down.
- **Honest fallback.** Live Mode B is not exercisable in every Claude Code context. The existing Mode A one-shot reviewer-dispatch documented above remains the source of truth; the bridge emits a single `MODE_B_FALLBACK` token to stderr when the substrate is absent.
