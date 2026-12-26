---
name: gaia-dev-story
description: Implement a user story end-to-end -- validate, dev, test, PR. Use when "dev this story" or /gaia-dev-story.
argument-hint: [story-key]
allowed-tools: [Read, Write, Edit, Grep, Glob, Bash]
hooks:
  PreToolUse:
    - matcher: "Bash|Edit|Write"
      hooks:
        - type: command
          command: ${CLAUDE_PLUGIN_ROOT}/scripts/lib/bypass-variable-guard.sh
  PostToolUse:
    - matcher: "Edit|Write"
      hooks:
        - type: command
          command: ${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/checkpoint.sh write gaia-dev-story
orchestration_class: heavy-procedural
yolo_steps: [5, 6, 7, 15]
quality_gates:
  pre_start:
    - condition: "design_approved:"
      error_message: "Design is not approved. Approve the design via /gaia-design-review, or pass --force-design with a reason to override."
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

## Setup

!${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/setup.sh

### Override gate (if applicable)

If the user supplied `--force-design` with a `--reason` (and optionally `--sprint-id`) in `$ARGUMENTS`:

```bash
export FORCE_DESIGN=1
export FORCE_DESIGN_REASON="<reason from $ARGUMENTS>"
export FORCE_DESIGN_ENTRY_POINT="gaia-dev-story"
export FORCE_DESIGN_SPRINT_ID="<sprint-id from $ARGUMENTS, or empty>"
bash "${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/setup.sh" --force-design --reason "$FORCE_DESIGN_REASON" --entry-point "$FORCE_DESIGN_ENTRY_POINT" ${FORCE_DESIGN_SPRINT_ID:+--sprint-id "$FORCE_DESIGN_SPRINT_ID"}
```

The halt from the prelude's `## Setup` invocation is otherwise binding — the agent must not proceed past a design-gate halt.

**YOLO activation.** `setup.sh` detects `yolo` / `--yolo` in the invocation
arguments (via `$ARGUMENTS`, since the `!`-Setup directive does not forward
positional args) and, when present, runs `yolo-mode.sh set` to create the
`.gaia/state/.yolo-active` sentinel. The sentinel — not a bare env export — is
the activation signal, because env-var exports do not survive across Bash
tool-call boundaries under Claude Code. The downstream `yolo-mode.sh is_yolo`
gate (Step 4 planning gate, plus `yolo_steps: [5, 6, 7, 15]`) is the single
source of truth that reads this state; never re-implement detection inline.
This activates YOLO for THIS skill's run; subagent dispatches still require the
explicit `GAIA_YOLO_MODE=1` inheritance export documented at Step 4.

## Brain Context

!${CLAUDE_PLUGIN_ROOT}/scripts/brain/brain-reliance-loader.sh gaia-dev-story:load-story

## Mission

You are orchestrating a user story end-to-end: loading the story spec, planning the implementation, writing tests (TDD red), implementing code (TDD green), refactoring, verifying the Definition of Done, committing, pushing, creating a PR, waiting for CI, and merging. This is the most comprehensive dev workflow in GAIA.

**You are the bridge, not the engineer.** The plan authoring (Step 4) and the TDD implementation (Steps 5/6/7) are delegated to a **stack-matched developer subagent** resolved from project knowledge (Step 3b) — exactly as `/gaia-quick-dev` delegates to `gaia:stack-dev`. The main turn resolves the developer, dispatches the engineering work, and owns the gates: the Val plan-validation gate (Step 4), the risk-gated `tdd-reviewer` gates (Steps 5a/6a/7a), the Step 7b Val-in-TDD pass, and the push/PR/CI/merge tail. The orchestrator never writes production code or tests inline.

This skill is the native Claude Code conversion of the legacy dev-story workflow. The playbook contains all LLM reasoning guidance. The scripts directory contains all mechanical operations. The PostToolUse hook automatically writes a checkpoint after every Edit or Write tool invocation.

## Operator Quickstart

Implementing a story end-to-end. Load the story, plan with you, write failing tests (red), implement code (green), refactor, verify the Definition of Done, commit, push, open a PR, wait for CI to go green, then merge. The skill drives every step; you confirm choices and approve transitions.

**First-time invocation.**

```
/gaia-dev-story <story-key>
```

This loads `.gaia/artifacts/implementation-artifacts/.../<story-key>-*.md`, resolves the stack-matched developer for your project (Step 3b), and dispatches that developer to plan and implement through the TDD cycle on a feature branch — while the orchestrator runs the gates and lands a merged PR on staging (or your configured promotion target) once all checks pass.

**When to use which option.**

| You want to                                   | Run                                |
|-----------------------------------------------|------------------------------------|
| Implement a single story end-to-end           | `/gaia-dev-story <key>`            |
| Resume after the harness restarted mid-story  | `/gaia-dev-story <key>` (re-runs idempotently from the latest checkpoint) |
| Skip the PR + merge tail (push only)          | Set `ci_cd.promotion_chain: null` in `project-config.yaml` |
| Auto-advance past confirmation gates          | Pass `yolo` (or `--yolo`) as an argument |
| Implement a quick fix that doesn't need a story | `/gaia-quick-spec` then `/gaia-quick-dev` |

**Common gotchas.**

- The story file MUST exist and be `status: ready-for-dev` or `in-progress` -- any other status HALTS at Step 1 (exception: `status: review` with the pre-push review opt-in enabled, the story worktree present and no open PR re-enters at Step 9a instead of halting).
- The PostToolUse hook checkpoints after every Edit/Write -- do not manually call `checkpoint.sh`.
- Steps 13-16 (push / PR / CI / merge) are mandatory when `ci_cd.promotion_chain` is set -- never skip them or ask "should I create the PR".

## Critical Rules

- A story file MUST exist at `.gaia/artifacts/implementation-artifacts/{story_key}-*.md` before starting. If missing, fail fast with "Story file not found -- run /gaia-create-story first."
- Story status MUST be `ready-for-dev` or `in-progress`. Any other status is a HALT condition (exception: `status: review` with the pre-push review opt-in enabled, the story worktree present and no open PR re-enters at Step 9a — or at the push step when every Review Gate row is bound to HEAD — instead of halting; this re-entry check runs before the `detect-mode.sh` RESUME path so Steps 2 through 9 are not re-run).
- Plan authoring (Step 4) and TDD implementation (Steps 5/6/7) MUST be delegated to the stack-matched developer subagent resolved in Step 3b (`{stack}-dev`, via `load-stack-persona.sh --story-file`). The main-turn orchestrator MUST NOT author the plan or write tests/production code inline — it dispatches the developer and runs the gates. The orchestrator's own `Edit`/`Write` are reserved for gate-owned, non-code artifacts (the story file's Findings/Review-Gate tables, checkpoints). This mirrors the `/gaia-quick-dev` developer-delegation model.
- If no stack-developer persona can be resolved (Step 3b exit 2), HALT — do NOT fall back to an orchestrator-authored implementation.
- Follow TDD cycle strictly: Red (failing tests) -> Green (minimal implementation) -> Refactor. Each phase is a separate step -- NEVER combine them.
- Do NOT write implementation code during the Red phase.
- Do NOT skip the Refactor phase even if Green code looks acceptable.
- All tests MUST pass before marking complete.
- Definition of Done checklist MUST be verified -- every item checked (or marked not applicable, as Step 9 directs) before moving to review.
- When reading or running application source code, use the project path as the base directory.
- All mechanical operations (git, checkpoint, sprint-state, sha256, PR, CI, merge) are handled by scripts -- do NOT inline shell commands in the conversation.
- The PostToolUse hook fires `checkpoint.sh` automatically after every Edit/Write -- you do not need to manually checkpoint file mutations.
- Story status MUST only be changed via `transition-story-status.sh`. Direct edits to `status:` fields in story frontmatter, sprint-status.yaml, epics-and-stories.md, story-index.yaml, or per-epic shards under `.gaia/artifacts/planning-artifacts/epics/` are FORBIDDEN.

## Observability: per-step timing and token instrumentation

Each principal step emits a `step_boundary` lifecycle event via `emit-step-boundary.sh`. Token capture is automatic: the statusline runtime is the only component the substrate hands the context-window usage snapshot to (via hook stdin), so it persists the latest cumulative snapshot to `${MEMORY_PATH}/.context-window-snapshot.json`, and `emit-step-boundary.sh` reads that file at every step boundary. No manual flag is required for the common case -- as long as the GAIA statusline is enabled, real runs land per-step token data automatically. The explicit `--tokens <json>` flag still exists as an override (it wins over the persisted file) for callers that already hold a snapshot. When neither the file nor the flag is available, the event lands with timing data only and the token column renders `n/a` (graceful-skip).

**Substrate constraint:** the context-window usage snapshot is observable only by the statusline (the substrate delivers it to that hook's stdin), not via a shell-callable API any step can query mid-turn -- which is why the producer→consumer file bridge above exists. Per-step token numbers are therefore best-effort estimates derived from differencing consecutive cumulative snapshots. They are NEVER exact per-step counts -- cache reads, context compaction, and out-of-band turns confound the diff. Every downstream consumer labels these numbers as approximate.

**Privacy hard guarantee:** the `--tokens` payload MUST contain ONLY numeric fields (token counts). The script validates that all scalar values are numbers and silently drops any payload containing a string -- prompt/response text can never land in the telemetry stream.

**Usage:** `emit-step-boundary.sh <step> <name> <key> [--tokens '{"input_tokens":N,"output_tokens":N,"cache_creation_input_tokens":N,"cache_read_input_tokens":N}']`

Sub-step timing (2a, 2b, 3b, 5a, 6a, 6b, 7a, 7b, 14b) is out of scope for v1 -- only the 16 principal steps emit boundary events.

## Steps

### Step 1 -- Load Story

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 1 load-story {story_key}` to record the step-boundary event.

- Parse the story key from the argument (e.g., `/gaia-dev-story <story-key>`).
- Run `scripts/load-story.sh {story_key}` to validate the story exists and read its
  current status. `load-story.sh` is a thin wrapper around `sprint-state.sh get
  --story` — it prints the story **status** to stdout (exit 0) or fails (exit 1) when
  the story is unknown. It does NOT emit a path; it is a status check only.

<!-- step1 script-wiring begin -->
Resolve the absolute story path with the canonical resolver, then drive frontmatter
parsing, mode detection, and dependency-readiness through the deterministic helper
scripts — the LLM no longer parses the YAML frontmatter or computes the
FRESH/REWORK/RESUME verdict inline.

- Run `${CLAUDE_PLUGIN_ROOT}/scripts/resolve-story-file.sh {story_key}` and capture
  its stdout as `{story_path}`. The resolver walks the three-tier layout precedence
  (per-story nested > legacy-nested > flat) and prints exactly one absolute path on
  exit 0; non-zero exit means the story file could not be located — HALT with the
  resolver's stderr. This is the single source of truth for `{story_key}` →
  `{story_path}`; do NOT fall back to an ad-hoc `find`. (`load-story.sh` above only
  reads status — it never resolves the path.)

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/story-parse.sh {story_path}`
  and `eval` its stdout to populate the canonical 10-variable env-var contract
  (`STORY_KEY`, `STATUS`, `RISK`, `EPIC_KEY`, `TYPE`, `DEPENDS_ON`, `SUBTASK_COUNT`,
  `SUBTASK_CHECKED`, `AC_COUNT`, `STORY_PATH`). Exit 2 = malformed frontmatter; HALT
  with the script's stderr. The parser reads canonical `key:` / `epic:` frontmatter
  and falls back to the `story_key:` / `epic_key:` alias convention when canonical
  fields are absent (canonical takes precedence; issue #1091) — so story files
  authored under either convention dev-story cleanly. `pr-body.sh` and `commit-msg.sh`
  honour the same alias.
- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/detect-mode.sh {story_path}`.
  Stdout is exactly one of `FRESH | REWORK | RESUME` — capture it as the execution
  mode. Do NOT re-derive the mode from `$STATUS` inline; the script is the single
  source of truth.

**Pre-push ordering read.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh mode` and capture the output as `_review_mode`. Any non-zero exit is a HALT with its stderr: the configured value is not a boolean or the config cannot be resolved, and neither is ever read as the default order. When `_review_mode` is `pre-push`, run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh check-layout --worktree-mode-only`, so an unsupported layout is refused before any TDD time is spent. Exit 1 = HALT naming the layout and both remedies (enable worktree mode with `GAIA_WORKTREE_MODE=1`, or set `dev_story.review_before_merge` to false), with no fallback to the default order. Exit 0 or 3 (non-git workspace) continues. When `_review_mode` is `default` nothing else in this paragraph runs.

**Pre-push re-entry exception.** Before the `detect-mode.sh` RESUME path, check
for the pre-push re-entry condition. When all four of these hold:
  (a) `$STATUS` is `review`,
  (b) `review-order.sh mode` prints `pre-push`,
  (c) this story's worktree still exists on disk and is on this story's branch
      (`feat/{story_key}-<slug>`),
  (d) `gh pr list` for that exact branch returns empty (no open PR for the story branch),
then this story re-enters instead of halting. Read (c) and (d) with:

```bash
_reentry=yes
_wt="$("${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh" find-worktree --story-key {story_key})" || _reentry=no
if [ "$_reentry" = yes ]; then
  STORY_BRANCH="$(git -C "$_wt" branch --show-current)"
  _open_pr="$(cd "$_wt" && gh pr list --head "$STORY_BRANCH" --state open --json number --jq '.[0].number')" || _reentry=no
  [ -z "$_open_pr" ] || _reentry=no
fi
```

`find-worktree` reads the checkpoints written for this `story_key`, newest first,
and falls back to `git worktree list --porcelain`. An empty recorded path, a
missing directory or a branch belonging to another story fails (c), and so does
a checkpoint written for a sibling story. `gh pr list --head` matches a whole
branch name, so it gets the full name, never a prefix. A non-zero `gh` exit is a
HALT, never read as "no open PR". `_reentry=no` means (c) or (d) failed.

Before entering either target, rebind the code path to the recorded worktree.
Step 3a, the only other place that does this, is being skipped:

```bash
PRIMARY_CODE_TREE="${PROJECT_PATH:-.}"
PROJECT_PATH="$_wt"
export PROJECT_PATH
STORY_WORKTREE_PATH="$PROJECT_PATH"
```

The last variable and `PRIMARY_CODE_TREE` are what the Step 13 teardown reads.
Re-entry sets up no exit handler for that teardown: a stopped or halted pre-push
run keeps its worktree.

Then pick the target. The push step needs every Review Gate row bound to HEAD
and verdicts that allow it: a COMPLETE composite, or a recorded accept override.
Rows that are FAILED and bound to HEAD, an unresolved ESCALATE included, go back
to Step 9a:

```bash
_target=step-9a
if "${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh" assert-reviewed-head --story {story_path}; then
  if "${CLAUDE_PLUGIN_ROOT}/scripts/review-gate.sh" review-gate-check --story {story_key} >/dev/null 2>&1; then
    _target=push
  else
    case "$("${CLAUDE_PLUGIN_ROOT}/scripts/review-common/register-write.sh" round-info --story {story_key} 2>/dev/null | awk '$1 == "escalation_state" { print $2 }')" in
      resolved:accept) _target=push ;;
    esac
  fi
fi
```

`_target=push` means re-enter at the push step inside Step 10. `_target=step-9a`
means re-enter at Step 9a (skipping Steps 2 through 9).
When the key is absent
(`review-order.sh mode` prints `default`) and status is `review`, the existing
Step 1 status halt applies — no re-entry exception. The same halt applies when
(c) or (d) fails.
- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/check-deps.sh {story_path}`.
  Exit 0 = all `depends_on:` stories are status `done`; exit 1 = at least one dep is
  not done (stderr lists `<KEY>: <STATUS>`); exit 2 = at least one dep file is missing
  on disk. HALT on exit 1 or 2 — surface stderr to the user before proceeding.

  **`--bypass-deps` flag.** When the operator passes `--bypass-deps`
  to `/gaia-dev-story`, skip the `check-deps.sh` HALT and proceed with a single
  `[BYPASS] dependency check bypassed for {story_key} — depends_on entries not
  validated` line on stderr. Record the bypass in `.gaia/state/sprint-status.yaml`
  under the per-story `overrides:` block (`overrides.{story_key}.bypassed_checks:
  ["check-deps"]`) via `sprint-state.sh override --story {story_key} --add-check
  check-deps --reason "operator --bypass-deps at dev-story launch"` so retro
  reviewers see the bypass count and reason. Bypass MUST NOT be the default —
  the flag has to be explicit on the command line.

**Narrative Fallback (deprecated v1.131.x → v1.132.0):**
For brownfield projects on a stale plugin where these scripts are not yet present,
fall back to the legacy LLM narrative path. Each fallback is gated on the absence
of the new script:

```
if ! command -v story-parse.sh >/dev/null 2>&1; then
  # legacy narrative: read frontmatter inline, derive mode from $STATUS
else
  # new script path (above)
fi
```

This fallback is retained for ONE minor version (v1.131.x → v1.132.0) so brownfield
users with stale plugins do not break mid-upgrade. It will be removed in v1.132.0.
<!-- step1 script-wiring end -->

### Step 2 -- Update Status

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 2 update-status {story_key}` to record the step-boundary event.

- For FRESH mode: run `${CLAUDE_PLUGIN_ROOT}/scripts/transition-story-status.sh {story_key} --to in-progress`.
  - **Single activation path.** For a sprint-bound story (`sprint_id:` set), the
    expected pre-transition status is `ready-for-dev` — the activation
    `backlog → ready-for-dev` is owned by `/gaia-sprint-plan` Step 4a (Val-gated),
    NOT by dev-story. dev-story FRESH mode owns only `ready-for-dev → in-progress`.
    If a sprint-bound story is still `backlog` at this point, that means
    sprint-plan's activation gate did not run or did not pass for it — HALT and
    direct the user to re-run `/gaia-sprint-plan` (Step 4a) or
    `/gaia-validate-story {story_key}`; do NOT silently transition
    `backlog → in-progress` and bypass the validation gate.
  - **Pure backlog dev (`sprint_id: null`).** A backlog dev with no sprint binding
    is the one sanctioned `backlog → in-progress` case (the story-state-machine
    edge exists for exactly this path) — transition directly, no sprint-plan gate
    applies.
- For REWORK/RESUME: skip -- story is already in-progress.

**Step 2a — Auto-activate sprint if planned.** After the story transition completes, run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/activate-story-sprint.sh --story-file <story_file>`. The script resolves the story's own per-sprint state file via `sprint-state.sh resolve-file --sprint <id>` and, when the sprint is `planned`, activates it via `sprint-state.sh transition --sprint <id> --to active`. It updates `.last-activated-sprint` and the compatibility proxy. Skip silently when the sprint is already `active` or when the story has no sprint binding (sprint_id: null / unset — a backlog dev). On non-zero exit: WARN with the message and continue story work (a sprint-state problem should not block development). Step 2a activates the story's own sprint on its first dev-story run and does not depend on whole-sprint readiness; the planned-to-active readiness gate guards the manual / sprint-plan activation route only.

<!-- step 2b atdd gate begin -->
### Step 2b -- ATDD Gate (high-risk stories only)

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/atdd-gate.sh {story_key}`.
- The script reads the story's `risk` frontmatter field (canonical) — `risk_level` is a longhand alias for the same semantic field. If `risk: high`, the script requires at least one ATDD scenarios file: first via `resolve-test-artifact-per-story.sh atdd {story_key} --existing-only` (nested canonical or legacy flat per-story), then exact flat `atdd-{story_key}.md`, then exact epic-level `atdd-{epic_key}.md`. No prefix globs — exact names only. For `medium`, `low`, or unset risk it exits 0 unconditionally.
- On non-zero exit (high-risk story, no ATDD file): HALT with the script's stderr message naming the expected paths under `.gaia/artifacts/test-artifacts/`. Direct the user to `/gaia-atdd {story_key}` to generate the scenarios file before re-running `/gaia-dev-story`.
- On exit 0: proceed to Step 3.
- **Sequencing trade-off:** Step 2b sits AFTER Step 2 (status is already `in-progress`) but BEFORE Step 3 (no feature branch yet). Halting at 2b leaves the story status updated but no branch created — the user reverts status manually (or re-runs /gaia-dev-story after producing the ATDD file) to recover.
<!-- step 2b atdd gate end -->

### Step 3 -- Create Feature Branch

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 3 create-branch {story_key}` to record the step-boundary event.

- The feature branch is created inside the story worktree established by Step 3a. When worktree mode is off, it is created in place exactly as before.
- Step 3a below owns the branch-creating call, so that the worktree exists first.

### Step 3a -- Create Story Worktree

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 3a create-worktree {story_key}` to record the step-boundary event.

Developing two stories in one work tree lets their edits bleed together: the checkout is shared, and scan-based generators read whatever is on disk regardless of which branch is current. A linked git worktree gives each story its own working directory and index while sharing the object store.

**Opt-in, enforced in code.** Worktree mode is active only when `GAIA_WORKTREE_MODE=1`. `worktree_create` refuses outright unless the mode is on — there is no override argument — so a step that forgot to check cannot quietly relocate the story's working directory. Open the step by sourcing the library and opening the gate; the whole of the rest of this step runs inside its `else` arm, so the skip is control flow rather than a comment:

```bash
. "${CLAUDE_PLUGIN_ROOT}/scripts/lib/story-worktree.sh"
if ! worktree_mode_enabled; then
  printf 'worktree mode off — running in place\n' >&2
else
  # ... every worktree action in this step goes here; see the create block below.
  :
fi
```

When the gate reports off, nothing else in the workflow changes.

**Non-git project roots degrade, they do not refuse.** `worktree_create` returns **3** — a code reserved for exactly this — when there is no git work tree to isolate. The fence below treats 3 as skip-with-warning: `PROJECT_PATH` is left untouched and the story runs in place. Any other non-zero code is a real failure and halts, so a degradation is never mistaken for an error or the reverse.

**Re-entry after a session break.** Before creating anything, read the recorded path:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/resume-checkpoint.sh read --skill gaia-dev-story --latest
```

Extract `.key_variables.worktree_path` with `jq -r`. When it is non-empty and `git worktree list --porcelain` still shows it, re-export `PROJECT_PATH` to it and skip creation — the story re-enters the worktree it was already using instead of opening a second one. When the directory is gone but its branch survives, fall through to creation: the branch is re-attached rather than re-created.

**Create and export.** Capture the primary checkout first, because teardown restores to it:

```bash
if ! worktree_mode_enabled; then
  printf 'worktree mode off — running in place\n' >&2
else
  PRIMARY_CODE_TREE="${PROJECT_PATH:-.}"
  if _wt_path="$(worktree_create "$PRIMARY_CODE_TREE" {story_key} {slug})"; then
    PROJECT_PATH="$_wt_path"
    export PROJECT_PATH
    STORY_WORKTREE_PATH="$PROJECT_PATH"
  elif [ "$?" -eq 3 ]; then
    # No git work tree here: degrade, never abort. PROJECT_PATH is untouched and
    # the story runs in place.
    printf 'worktree mode skipped (non-git CWD) — running in place\n' >&2
  else
    printf 'worktree creation failed — halting\n' >&2
    exit 1
  fi
fi
```

The create call sits inside the gate's `else` arm, so running this fence verbatim with the mode off does nothing. `worktree_create` also re-reads the mode itself and refuses when it is off, so the two agree structurally rather than by convention — and a caller that skips the gate entirely is still refused.

`PROJECT_ROOT` is NOT touched: it stays on the shared state tree. Only `PROJECT_PATH`, the code path, moves.

`worktree_create` prunes anything a previously killed run left behind, validates that the worktree parent is a writable sibling on the same filesystem, warns when the primary tree has uncommitted changes (they stay there; the worktree starts from HEAD), caps an over-long slug so the branch name stays inside filesystem limits, and refuses when the branch is already checked out somewhere else.

**Record the path** so a resumed run can find it:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/write-checkpoint.sh gaia-dev-story 3 \
  worktree_path="$PROJECT_PATH" story_key={story_key}
```

**Install the teardown trap, pinned to the captured path.** When the pre-push review opt-in is active (the `review-order.sh mode` read earlier printed `pre-push`), do NOT install this trap: a stop or halt at Step 9a must keep the worktree so the story is resumable. The existing pre-merge teardown at Step 13 handles removal after a successful merge. In default mode (no opt-in), install the trap as before:

```bash
# Default mode only — skip when the review ordering mode is pre-push.
# Re-read the mode from the helper: each SKILL.md step runs in a fresh
# Bash call, so a variable captured earlier is not available here.
if _step3a_mode="$("${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh" mode 2>/dev/null)"; then
  :
else
  # Non-zero exit: the mode could not be determined. Keep the worktree
  # (do not install the teardown trap) and warn; a broken config must
  # never silently destroy a worktree.
  printf 'step3a: review-order.sh mode exited non-zero — keeping worktree (mode unresolvable)\n' >&2
  _step3a_mode="unresolvable"
fi
if [ "$_step3a_mode" != "pre-push" ] && [ "$_step3a_mode" != "unresolvable" ]; then
  trap 'worktree_teardown_trap "$PRIMARY_CODE_TREE" "$STORY_WORKTREE_PATH"' EXIT INT TERM
fi
```

Both arguments MUST be the captured variables. A trap that read a live `PROJECT_PATH` would, after the restore below, aim removal at the primary checkout instead of the story's worktree. The handler fires twice for a signal (once for the signal, once for the EXIT that follows) and is silent on the second pass. Nothing fires on a kill or an out-of-memory stop — the next story start prunes that orphan, which is why reaping is scoped to worktree-mode runs. An operator running with the mode off can inspect leftovers with `git worktree list` and clear them with `git worktree prune`.

**Teardown and restore — the single rule.** When worktree mode is active, the merge step at Step 13 is reached only after:

```bash
worktree_teardown "$PRIMARY_CODE_TREE" "$STORY_WORKTREE_PATH"
```

`PROJECT_PATH` is re-exported to `PRIMARY_CODE_TREE` **if and only if that removal succeeded**. On a failed removal — the refusal that protects uncommitted work — `PROJECT_PATH` deliberately stays at the worktree so the trap's later retry and any manual recovery still have a real target.

Two reasons the ordering matters. The merge deletes the feature branch, and git refuses to delete a branch that a live worktree has checked out. And every step after the merge — Step 14's `verify-pr-merged.sh` and the commit/push/PR/CI/merge retry it can trigger — resolves its working directory from `PROJECT_PATH`, so a path left pointing at a removed directory would fail them at the very gate that certifies the story merged.

**Finally, create the branch:**

- Run `scripts/git-branch.sh {story_key} {slug}` to create a feature branch. Inside a fresh worktree the branch already exists, so the script takes its branch-already-exists resume path and exits 0.
- The script handles collision detection and offers resume if branch exists.

### Step 3b -- Resolve Stack Developer

The engineering work in this workflow — authoring the implementation plan (Step 4) and writing the tests and production code (Steps 5/6/7 TDD Red/Green/Refactor) — is performed by a **stack-matched developer subagent selected from project knowledge**, NOT by the main-turn orchestrator. The orchestrator stays a bridge: it resolves the developer, dispatches the work, and owns the gates (Val plan-validation, the risk-gated TDD review gates, the Step 7b Val-in-TDD pass, and the push/PR/CI/merge tail). This mirrors the proven `/gaia-quick-dev` delegation model — `gaia-dev-story` is the more comprehensive workflow and enforces the same clean-room boundary.

Resolve the developer persona via the shared resolver (it runs in the parent context BEFORE any fork dispatch):

```bash
!${CLAUDE_PLUGIN_ROOT}/scripts/load-stack-persona.sh --story-file {story_path}
```

`eval` the script's stdout to populate `stack`, `agent_file`, and `sidecar_file`. Resolution order inside the script: the story's `stack:` frontmatter field wins; otherwise the stack declared in `project-config.yaml` (`stacks[].language`, e.g. `typescript` → ts-dev) is used when every declared stack maps to the same persona; otherwise (nothing usable declared, or several different stacks) it falls back to filesystem markers under the project root (`angular.json` → angular-dev, `package.json`/`tsconfig.json` → ts-dev, `pom.xml`/`build.gradle` → java-dev, `requirements.txt`/`pyproject.toml` → python-dev, `go.mod` → go-dev, `pubspec.yaml` → flutter-dev, `Podfile`/`AndroidManifest.xml` → mobile-dev, `sdkconfig`/`idf_component.yml`/`platformio.ini`/FreeRTOS-`CMakeLists.txt` → embedded-dev). `bash-dev` is explicit-only — it is never auto-detected from filesystem markers; set `stack: bash-dev` in the story frontmatter, or declare `language: bash` for the project's stack in `project-config.yaml`, to select it. The resolved `agent_file` is the absolute path to the matching `${CLAUDE_PLUGIN_ROOT}/agents/{stack}-dev.md` developer persona.

- **Exit 0:** log `Resolved developer: {stack} (persona {agent_file})` and carry `stack` / `agent_file` forward to Steps 4–7. Derive the subagent registration name from the persona filename — `basename {agent_file} .md` (e.g. `typescript-dev`, `angular-dev`, `flutter-dev`, `java-dev`, `python-dev`, `go-dev`, `mobile-dev`, `bash-dev`, `embedded-dev`). Note the canonical `stack` token `ts-dev` maps to the `typescript-dev` persona/registration name; always dispatch by the filename-derived name, never the raw `ts-dev` token.
- **Exit 2 (unsupported stack / persona file not found):** HALT with the script's stderr. Do NOT silently fall back to a non-stack-aware orchestrator-authored implementation — the absence of a developer persona is a stop condition, not a license to self-implement. Direct the user to set the story's `stack:` frontmatter to one of: ts-dev, angular-dev, flutter-dev, java-dev, python-dev, go-dev, mobile-dev, bash-dev, embedded-dev. For a project with one stack, declaring its language in `stacks[].language` of `project-config.yaml` (via `/gaia-config-stack`) works too.

**Stack-developer dispatch contract (used by Steps 4–7).** Whenever this workflow dispatches the developer, it dispatches the resolved developer subagent via the **main-turn Agent tool** (`subagent_type: gaia:<persona-name>`, where `<persona-name>` is the `basename {agent_file} .md` resolved above — e.g. `gaia:typescript-dev`, `gaia:python-dev`, `gaia:bash-dev`, `gaia:embedded-dev`) with exactly ONE level of subagent nesting. The dispatch prompt MUST carry:

1. **The story context** — the resolved `{story_path}`, the story key, and (for REWORK) the failed review reports the developer must address.
2. **The resolved `project_path`** as an explicit working-directory parameter. The developer MUST write application code to `project_path`, NOT to `project-root` (the CLAUDE.md directory-identity rule). The prompt asserts this discipline verbatim.
3. **The checkpoint path** so the developer records `files_touched` (path + `shasum -a 256` + ISO-8601 `last_modified`) after each significant change — the PostToolUse `checkpoint.sh` hook also fires on the orchestrator side.
4. **JIT shared-skill references** by `{skill}#{section}` selector — never pre-loaded inline. Typical: `gaia-testing-patterns#tdd-cycle`, `gaia-git-workflow#commits`, `gaia-code-review-standards#review-gate-completion`.
5. **The `description` field** — include the story key as the first token in the description field, followed by a colon and a human-readable task summary (e.g. `description: "<story_key>: implement two-project path"`). This convention lets the sprint dashboard map running agents to their stories.

**Nesting discipline.** The developer subagent loads shared skills JIT in-context — it does NOT spawn further nested subagents. The orchestrator's own gate dispatches (Val, `tdd-reviewer`) are sibling single-level dispatches, never nested inside the developer.

**YOLO inheritance.** When the orchestrator is in YOLO mode, it MUST `export GAIA_YOLO_MODE=1` into the developer dispatch's environment — a child does not inherit YOLO intent implicitly (see the Subagent YOLO inheritance note at Step 4).

### Step 3c -- REWORK round guard

In REWORK mode (detect-mode.sh printed REWORK), before dispatching the developer (Step 4), verify the latest review round is complete and bind the correction brief:

1. **Call `round-info --story {key}`.** Exit 1 (no orchestrated round, legacy story): skip `bind-brief`/`supersede-brief` below; `assert-round-complete` will print "no orchestrated round" and exit 0. Exit 0: capture `run_id`, `brief_path` and `brief_sha256` from the output.

2. **Resolve the correction-brief path** via `resolve-review-report-path.sh --key {key} --type correction-brief`. Write the correction brief to the resolved path.

3. **Bind or supersede the brief.** When `round-info` printed `brief_path none`: call `register-write.sh bind-brief --story {key} --run-id {id} --brief {path}`. When `round-info` printed `brief_path <existing-path>` and the file's current SHA-256 equals `brief_sha256`: call `bind-brief` (idempotent no-op, exit 0). Otherwise: call `register-write.sh supersede-brief --story {key} --run-id {id} --brief {path} --rationale <why the brief changed>`.

4. **Call `register-write.sh assert-round-complete --story {key}`.** HALT on any non-zero exit. The only non-zero exit that does not halt REWORK is `round-info` exit 1 in step 1 above (legacy path — `assert-round-complete` then prints "no orchestrated round" and exits 0).

For FRESH and RESUME modes, skip this step.

### Step 4 -- Plan Implementation

<!-- design-gate begin -->
**Design gate effect.** The `setup.sh` pre-start gate has already run before reaching this step. **Two outcomes reach Step 4:**

1. **Design approved:** the story proceeds normally with a current design.
2. **Override (`--force-design`):** the gate accepted the override. Read the current design state via `${CLAUDE_PLUGIN_ROOT}/scripts/design-record.sh status`, take the override reason from `--reason` in `$ARGUMENTS`, and include in the developer's plan brief: the design state, the reason, and a warning that ux-design.md may be outdated. The developer must be aware the design is not approved.
<!-- design-gate end -->

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 4 plan {story_key}` to record the step-boundary event.

> **Developer-authored (Step 3b).** The implementation plan is authored by the resolved `{stack}-dev` developer subagent, dispatched per the Step 3b contract — NOT by the main-turn orchestrator. The orchestrator dispatches the developer to produce the plan, then receives the rendered plan back and runs the planning gate (validation / approval) below. Do NOT have the orchestrator author the plan inline.

- Dispatch the `{stack}-dev` developer subagent (Step 3b contract) to author the plan. The developer loads the playbook (`playbook.md`) for reasoning guidance and produces a detailed implementation plan covering: context, implementation steps, files to modify, testing strategy, risks.
  - For FRESH mode: the developer reads architecture.md and ux-design.md for context.
  - For REWORK mode: the developer reads the failed review reports and focuses the plan on fixing review issues.
  - For RESUME mode: the developer continues from checkpoint state.
- The developer returns the rendered plan to the orchestrator, which renders it to the user and runs the planning gate below. The orchestrator does NOT author or substitute its own plan.

<!-- planning gate begin -->
<!-- plan-structure validator hook -->

**Plan-structure validator:** BEFORE the planning gate halt fires and BEFORE the YOLO auto-validation loop, run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/validate-plan-structure.sh` against the rendered plan. Pass `--rework` when the execution mode is REWORK so the `Root Cause` section is required; otherwise the script enforces 8 sections (REWORK-only `Root Cause` skipped).

- The validator reports the FIRST missing canonical section on stderr and exits non-zero. Do NOT advance to the gate halt or the YOLO branch until the validator passes.
- On non-zero exit: log the missing section, instruct the agent to regenerate the plan with the missing section included, then re-run the validator.
- Cap the regenerate loop at 5 attempts to avoid infinite agent loops on a structurally broken plan template. On cap exhaustion, HALT with the last validator stderr and the attempt count so the user can intervene before the gate fires.
- Homoglyph mitigation: the validator uses `grep -F` with literal ASCII section names — Cyrillic homoglyphs (e.g., `Сontext` U+0421) are correctly treated as MISSING.

After the plan is rendered, the planning gate halts the workflow. YOLO mode detection is the single source of truth that selects the branch -- never re-implement detection inline.

Run `${CLAUDE_PLUGIN_ROOT}/scripts/yolo-mode.sh is_yolo` to detect YOLO mode. The exit status is the verdict (0 = YOLO active, non-zero = interactive).

> **Subagent YOLO inheritance.** `is_yolo` reads `GAIA_YOLO_FLAG` / `GAIA_YOLO_MODE` from the environment (see `yolo-mode.sh` §Precedence). When this skill — or any step — is dispatched as a SUBAGENT, that subagent does NOT automatically inherit the parent's YOLO intent: a child process only sees env vars the parent exported into the dispatch. So when the orchestrator is in YOLO mode and dispatches a subagent, it MUST `export GAIA_YOLO_MODE=1` into that dispatch's environment, otherwise the child's `is_yolo` returns non-zero and silently takes the interactive branch. Do NOT rely on implicit inheritance; set it explicitly per dispatch (and per `feedback_yolo_session_env_export`, export per-subshell or session-wide and verify `yolo-mode.sh is_yolo` exits 0 before each gated step).

If `is_yolo` returns non-zero (non-YOLO branch -- default):
  - The next tool invocation MUST be `AskUserQuestion`. Do NOT invoke any other tool first. In particular, do NOT issue any `Edit` or `Write` tool call to a test file or implementation file between the plan render and the user's response -- the plan the user sees is the plan that gets implemented.
  <!-- three-option prompt body (labels: approve, revise, validate) -->
  - The `AskUserQuestion` prompt body offers exactly three labeled options -- `approve`, `revise`, `validate` -- lowercase, no punctuation, no synonyms. Do NOT add a fourth option (no `skip`, `verify`, `cancel`, etc.).
  - On `approve`: advance to Step 5 TDD Red. Only an explicit `approve` response advances; any other response (including silence) keeps the workflow halted.
  - On `revise`: ask the user for free-form feedback text via a follow-up `AskUserQuestion` (or harness-equivalent). Re-dispatch the `{stack}-dev` developer subagent (Step 3b contract) with the feedback so the developer — the plan author — regenerates the plan reflecting it. Then re-ask the same three-option question. The `revise` loop is user-driven and unbounded -- there is NO iteration cap; the user decides when to `approve`.
  - On `validate`: route the rendered plan to the `gaia-val-validate` skill via the **main-turn Agent tool** (include the story key as the first token in the description field, followed by a colon and a task summary). After the Agent call returns, write the sentinel by passing Val's returned envelope to `write-val-envelope.sh --envelope <json>` and **capture its stdout as `{sentinel_path}`**. Then source `${CLAUDE_PLUGIN_ROOT}/scripts/lib/assert-agent-envelope.sh` and invoke `assert_agent_envelope {sentinel_path}` using the captured path. On non-zero exit, HALT with the canonical error string `HALT: Val agent envelope assertion failed — sentinel absent, malformed, or forged at {path}` — DO NOT fall through to a self-judged validation verdict. Then render Val's findings inline, grouped into CRITICAL / WARNING / INFO buckets, and re-ask the same three-option question. The `validate` loop is user-driven and unbounded -- there is NO iteration cap; the user decides when to `approve` or `revise`. This is intentionally distinct from the YOLO branch's 3-iteration auto-fix cap.
  - Emit a single-line gate log to stderr: `step4_gate: yolo=false verdict=halted` on entry, then `step4_gate: yolo=false verdict=passed` once the user responds with `approve`. Emit `step4_gate: yolo=false verdict=revise` and `step4_gate: yolo=false verdict=validate` per loop iteration on the corresponding branch.

If `is_yolo` returns zero (YOLO branch):
  <!-- YOLO Val auto-validation loop -->
  - The rendered plan auto-routes to Val for up to 3 iterations of CRITICAL+WARNING auto-fix. The YOLO branch MUST NOT issue any user-prompt tool call; the next tool invocation MUST be the `gaia-val-validate` skill on the rendered plan via the **main-turn Agent tool** (include the story key as the first token in the description field, followed by a colon and a task summary). After the Agent call returns, write the sentinel by passing Val's returned envelope to `write-val-envelope.sh --envelope <json>` and **capture its stdout as `{sentinel_path}`**. Then source `${CLAUDE_PLUGIN_ROOT}/scripts/lib/assert-agent-envelope.sh` and invoke `assert_agent_envelope {sentinel_path}` using the captured path; on non-zero exit, HALT with the canonical error — DO NOT fall through to self-judged validation. Plan auto-fixes are applied by re-dispatching the `{stack}-dev` developer subagent (Step 3b contract) — the plan is developer-authored, so its revisions route to the developer, NOT to orchestrator-inline `Edit`/`Write`. The orchestrator owns the loop control; the developer dispatch stays single-level (no nested subagent spawn inside the loop).
  - **Path-traversal mitigation (AC5):** BEFORE constructing the audit-file path, validate `story_key` against the regex `^E[0-9]+-S[0-9]+$`. On mismatch, abort the YOLO branch with a clear error and emit no writes — never sanitize-and-continue. Reference shell idiom: `printf '%s\n' "$story_key" | grep -Eq '^E[0-9]+-S[0-9]+$'`.
  - **Audit file (AC2):** persist findings to `.gaia/memory/checkpoints/{story_key}-yolo-plan-findings.md` on every iteration. Append per iteration — never overwrite, never truncate. Two consecutive YOLO runs on the same story append a fresh set of `## Iteration {N} — {timestamp}` sections under the existing ones; entries from prior runs MUST be preserved verbatim. Each section body is the structured findings JSON or YAML returned by Val.
  - **Checkpoint persistence (AC4):** record the YOLO flag, the current iteration count, and the `last-findings-hash` (sha256 of the latest findings JSON) via `${CLAUDE_PLUGIN_ROOT}/scripts/append-val-iteration.sh` (which delegates to `write-checkpoint.sh`). Comparing `last-findings-hash` across iterations identifies oscillation; log stalls to the Dev Agent Record but DO NOT short-circuit the loop — the 3-iteration cap is the hard backstop.
  - **Canonical pseudocode (DoD documentation requirement):**

```
iteration = 0
while iteration < 3:
  findings = val.validate(plan)            # gaia-val-validate, severity in {CRITICAL, WARNING, INFO}
  critical = filter(findings, severity="CRITICAL")
  warning  = filter(findings, severity="WARNING")
  audit_append(iteration, findings)        # .gaia/memory/checkpoints/{story_key}-yolo-plan-findings.md
  checkpoint_record(yolo=true, iteration, sha256(findings))
  if not critical and not warning:         # INFO-only or empty -> break (AC3)
    break
  dispatch_developer(fixes=critical + warning)  # {stack}-dev subagent revises the plan (single-level)
  iteration += 1
if iteration == 3 and (critical or warning):
  HALT with remaining findings + audit-file path -> /gaia-fix-story  # AC2 cap
else:
  proceed to Step 5
```

  - **Halt-on-exhaust behavior (AC2):** if the loop exhausts the 3-iteration cap with remaining CRITICAL or WARNING findings, HALT with an actionable message that names the remaining findings and points to `.gaia/memory/checkpoints/{story_key}-yolo-plan-findings.md`. Direct the user to `/gaia-fix-story` or to re-run with the audit file as context. YOLO MUST NOT bypass the cap.
  - **INFO-only break (AC3):** if Val returns INFO-only findings (or no findings) on any iteration, break the loop and proceed to Step 5 immediately — INFO findings are advisory and never gating.
  - **Resume semantics (AC4):** when `/gaia-resume` re-enters this branch, read the checkpoint to recover yolo flag + iteration count + last-findings-hash, then re-enter the loop at the recorded iteration. If the next iteration's findings hash matches the recorded one, log the stall and continue.
  - **No inline YOLO detection (AC6):** YOLO detection has already happened at the gate dispatch above. This branch body MUST NOT redefine or re-implement YOLO detection — single-source-of-truth. The branch is selected by the surrounding gate; the body simply consumes the verdict.
  - **`yolo_steps:` wiring:** the per-step YOLO list selects this branch via the wired entry point; if it has not landed, this branch is reached via the script-call fallback at the gate dispatch above — never inline.
  - Emit a single-line gate log to stderr per iteration: `step4_gate: yolo=true iteration={N} outcome={clean|info_only|findings_present}` (the `outcome` enum mirrors `append-val-iteration.sh --revalidation-outcome`). On loop exit emit a terminal verdict: `step4_gate: yolo=true verdict=passed` when the loop broke on clean / info_only, or `step4_gate: yolo=true verdict=halted` when the 3-iteration cap was reached with remaining CRITICAL or WARNING findings.

Backward-compatibility note: a resumed in-progress story with no Step 4 gate-clearance record on the checkpoint is treated as "halt not yet presented" and re-issues the halt -- it does NOT silently advance to Step 5.

<!-- planning gate end -->

### Step 5 -- TDD Red Phase (Write Failing Tests)

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 5 tdd-red {story_key}` to record the step-boundary event.

> [!yolo]
> Step 5 is covered by the declarative `yolo_steps: [5, 6, 7, 15]` frontmatter declaration. Under YOLO, the cumulative TDD diff (Steps 5/6/7) is validated by the single post-Refactor Val pass at Step 7b — that pass owns the 3-iteration auto-fix loop and the cap-exhaustion gate. The Step 5 body itself stays pause-free — the pause-free TDD invariant is non-negotiable. Step 5a (risk-gated TDD review hook) is the separate gate point that fires after Step 5 completes; it is OUTSIDE this YOLO branch's scope.

> **Developer-authored (Step 3b).** The failing tests in this step are written by the resolved `{stack}-dev` developer subagent, dispatched per the Step 3b contract — NOT by the main-turn orchestrator. The orchestrator does NOT write tests or implementation code inline; it dispatches the developer and then runs the Step 5a gate on the result.

- The developer follows the playbook's test strategy reasoning.
- For each subtask: the developer writes failing test(s) that define expected behavior.
- Run the test suite -- verify all new tests FAIL.
- Tests MUST fail because implementation does not exist yet. If a test passes without implementation, it is vacuous and must be rewritten.

### Step 5a -- TDD Review Gate (Red phase)

<!-- step5 tdd-review-gate begin -->
After Step 5 completes with all new tests failing, invoke the risk-gated TDD review hook. The gate is a deterministic SKIP / PROMPT / QA_AUTO decision driven by the story's `risk` frontmatter, the configured `dev_story.tdd_review.threshold` and `phases`, and YOLO mode. The wiring is single-source-of-truth — never re-implement the decision matrix inline.

This gate sits OUTSIDE the Step 5 TDD body so the pause-free TDD invariant is preserved — the body of Step 5 itself contains no `AskUserQuestion` and no `HALT` directive.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/tdd-review-gate.sh {story_key} red`. The script prints exactly one of `SKIP`, `PROMPT`, `QA_AUTO` on stdout; capture it as `decision`.
- **`SKIP`:** Continue silently to Step 6. NO `AskUserQuestion` is presented. Emit a single-line gate log to stderr: `step5_tdd_gate: phase=red verdict=skip`.
- **`PROMPT`:** The next tool invocation MUST be `AskUserQuestion`. The prompt body offers exactly three labeled options — verbatim labels `review-myself`, `route-to-qa`, `proceed-anyway` (case-sensitive, hyphen-sensitive, in that exact order, no synonyms, no fourth option). The question stem names the gate trigger (story risk, configured threshold, current phase = `red`).
  - On `review-myself`: HALT for user-driven review. Resume via `/gaia-resume` re-enters at this same gate point.
  - On `route-to-qa`: dispatch the `tdd-reviewer` subagent (`gaia-framework/plugins/gaia/agents/tdd-reviewer.md`, persona "Tex") in fork context with the Red-phase diff (include the story key as the first token in the description field, followed by a colon and a task summary). Surface the verdict (PASSED / FAILED / UNVERIFIED + findings line-by-line for WARNING-only). HALT on any `severity: CRITICAL` finding — YOLO MUST NOT auto-resolve CRITICAL findings; the halt fires in BOTH YOLO and non-YOLO. Findings persist to `.gaia/memory/checkpoints/{story_key}-tdd-review-findings.md` (append-only).
  - **WARNING-only routing (PASSED verdict).** A WARNING-only verdict is `PASSED`: surface each WARNING line-by-line and CONTINUE to the next phase — WARNINGs are carried to the Step 7b Val-in-TDD pass or captured as Findings. The gate MUST NOT auto-fix a WARNING inside this hook. If a code/test fix is undertaken at all, it routes ONLY by re-dispatching the `{stack}-dev` developer subagent (Step 3b contract, `subagent_type: gaia:<persona>`) — NEVER orchestrator-inline `Edit`/`Write`, and NEVER a bare general-purpose `Agent()` with no `subagent_type`. The orchestrator is the bridge, not the engineer; the `tdd-reviewer` never writes source.
  - On `proceed-anyway`: record a timestamped decision in the dev-story checkpoint via the PostToolUse `checkpoint.sh` write hook — the entry MUST include the timestamp (UTC ISO-8601), the phase (`red`), and the free-form reason captured from the user. Continue to Step 6.
  - Emit `step5_tdd_gate: phase=red verdict=prompt choice={review-myself|route-to-qa|proceed-anyway}` to stderr.
- **`QA_AUTO`:** YOLO + `qa_auto_in_yolo=true` branch. Dispatch the `tdd-reviewer` subagent with the same payload as `route-to-qa`, including the story-key-prefixed description (the only difference is the user did not explicitly choose). Surface the verdict; HALT on CRITICAL in BOTH modes. Emit `step5_tdd_gate: phase=red verdict=qa_auto`.

The hook fires exactly once per Step 5. If the gate returns `SKIP`, no subagent is dispatched and no prompt is presented.
<!-- step5 tdd-review-gate end -->

### Step 5b -- Touch-set Drift Check (concurrent sprints only)

When concurrent sprints are active (`sprint.max_concurrent_active` > 1 AND per-sprint state files exist), run the touch-set drift detector after the TDD Red phase:

- Run `${CLAUDE_PLUGIN_ROOT}/scripts/drift-detect.sh --story "$STORY_FILE"` from inside the story's worktree.
- **Exit 0:** no drift — continue to Step 6.
- **Exit 1:** drift detected. The drifted files are named on stdout. HALT the story. Record a finding: `| N | bug | high | Touch-set drift: files outside predicted_touch_set modified: {file_list} | Update predicted_touch_set and re-run independence check |`. Resume only after the operator updates the touch-set via `${CLAUDE_PLUGIN_ROOT}/scripts/independence-gate.sh edit --story "$STORY_FILE" --set predicted_touch_set=<explicit_paths>` (no new wildcard entries covering the drifted paths).
- **Exit 2:** fail-closed (non-git workspace in concurrent mode, or unresolvable drift base). HALT with the diagnostic.
- **Single-sprint mode:** the script exits 0 immediately.

### Step 6 -- TDD Green Phase (Implement to Pass)

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 6 tdd-green {story_key}` to record the step-boundary event.

> [!yolo]
> Step 6 is covered by the declarative `yolo_steps: [5, 6, 7, 15]` frontmatter declaration. Under YOLO, the cumulative TDD diff (Steps 5/6/7) is validated by the single post-Refactor Val pass at Step 7b — that pass applies the INFO-only break (Green-phase INFO-only findings auto-proceed to Refactor without dev-agent intervention) and counts timed-out Val attempts against the 3-iteration cap. The Step 6 body itself stays pause-free — the pause-free TDD invariant is non-negotiable. Step 6a (risk-gated TDD review hook) is OUTSIDE this YOLO branch's scope.

> **Developer-authored (Step 3b).** The implementation code in this step is written by the resolved `{stack}-dev` developer subagent, dispatched per the Step 3b contract — NOT by the main-turn orchestrator. The orchestrator does NOT write implementation code inline; it dispatches the developer and then runs the Step 6a gate on the result.

- The developer follows the playbook's design approach reasoning.
- For each subtask: the developer implements the minimum code to make failing tests pass.
- Run the test suite -- verify all tests PASS.
- The developer marks each completed subtask in the story file via the sanctioned writer:
  ```bash
  bash "${CLAUDE_PLUGIN_ROOT}/scripts/tick-story-checkbox.sh" \
    --file "$STORY_FILE" --task {N} --subtask {M}
  ```
  After all subtasks of a task are ticked, tick the parent task:
  ```bash
  bash "${CLAUDE_PLUGIN_ROOT}/scripts/tick-story-checkbox.sh" \
    --file "$STORY_FILE" --task {N}
  ```
  The script is idempotent, atomic (temp-file + mv), and concurrent-safe (flock). It exits 0 on success or when the checkbox is already ticked; exit 1 means no matching line was found — surface the error and continue (a tick failure is non-blocking).

### Step 6a -- TDD Review Gate (Green phase)

<!-- step6 tdd-review-gate begin -->
After Step 6 completes with all tests green, invoke the risk-gated TDD review hook. Decision matrix and dispatch contract mirror Step 5a — the only difference is `phase=green`.

This gate sits OUTSIDE the Step 6 TDD body so the pause-free TDD invariant is preserved — the body of Step 6 itself contains no `AskUserQuestion` and no `HALT` directive.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/tdd-review-gate.sh {story_key} green`. Capture stdout as `decision`.
- **`SKIP`:** Continue silently to Step 6b. NO `AskUserQuestion`. Emit `step6_tdd_gate: phase=green verdict=skip`.
- **`PROMPT`:** Next tool invocation MUST be `AskUserQuestion` with the three verbatim labels — `review-myself`, `route-to-qa`, `proceed-anyway` (case-sensitive, hyphen-sensitive, in that order, no fourth option).
  - On `review-myself`: HALT for user-driven review; `/gaia-resume` re-enters at this gate point.
  - On `route-to-qa`: dispatch the `tdd-reviewer` subagent in fork context with the Green-phase diff (include the story key as the first token in the description field, followed by a colon and a task summary). Surface the verdict (line-by-line for WARNING-only). HALT on `severity: CRITICAL` in BOTH YOLO and non-YOLO. Findings append to `.gaia/memory/checkpoints/{story_key}-tdd-review-findings.md`.
  - **WARNING-only routing (PASSED verdict).** A WARNING-only verdict is `PASSED`: surface each WARNING line-by-line and CONTINUE to the next phase — WARNINGs are carried to the Step 7b Val-in-TDD pass or captured as Findings. The gate MUST NOT auto-fix a WARNING inside this hook. If a code/test fix is undertaken at all, it routes ONLY by re-dispatching the `{stack}-dev` developer subagent (Step 3b contract, `subagent_type: gaia:<persona>`) — NEVER orchestrator-inline `Edit`/`Write`, and NEVER a bare general-purpose `Agent()` with no `subagent_type`. The orchestrator is the bridge, not the engineer; the `tdd-reviewer` never writes source.
  - On `proceed-anyway`: record a timestamped decision (UTC ISO-8601 + phase=`green` + reason) in the dev-story checkpoint via the PostToolUse `checkpoint.sh` write hook. Continue to Step 6b.
  - Emit `step6_tdd_gate: phase=green verdict=prompt choice={review-myself|route-to-qa|proceed-anyway}`.
- **`QA_AUTO`:** Dispatch the `tdd-reviewer` subagent with the same payload as `route-to-qa`, including the story-key-prefixed description. Surface the verdict; HALT on CRITICAL in BOTH modes. Emit `step6_tdd_gate: phase=green verdict=qa_auto`.

The hook fires exactly once per Step 6 and ALWAYS BEFORE Step 6b advisory hints.
<!-- step6 tdd-review-gate end -->

### Step 6c -- Touch-set Drift Check (concurrent sprints only)

Same protocol as Step 5b. Run `${CLAUDE_PLUGIN_ROOT}/scripts/drift-detect.sh --story "$STORY_FILE"` after the Green phase. Same halt/resume/finding semantics.

<!-- step 6b begin -->
### Step 6b -- Conditional Check Advisory Hints

After Step 6 Green completes with all tests passing, run a single advisory pass over the staged diff to surface change patterns that commonly carry hidden risk. Step 6b is PURELY ADVISORY — it MUST NOT halt the workflow under any condition. The agent reads the advisory output and either addresses each item within the current story or captures it as a Finding, then proceeds to Step 7 Refactor.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/conditional-check-hints.sh` against the staged diff. The helper reads `git diff --cached --name-only` and emits one advisory line per matched category. Exit code is ALWAYS 0.
- The helper checks three patterns and emits AT MOST one advisory line per category (advisory output is informational; never multiple per category):
  1. **API route changes** — any path matching `*/routes/*.{ts,py,go}` OR `*/api/*.{ts,py,go}` triggers a contract-test advisory.
  2. **Schema/migration changes** — any path matching `*/migrations/*.sql` OR a filename containing `schema` with extension `.ts` / `.py` / `.sql` triggers a migration-script verification advisory.
  3. **Large blast radius** — total staged file count >= `BLAST_RADIUS_THRESHOLD` (default 10) triggers a feature-flag candidacy advisory.
- The advisories run in BOTH YOLO and non-YOLO modes — there is no `is_yolo` gate at Step 6b. The same staged set produces identical output regardless of run mode (distinct from the YOLO-gated steps).
- Each advisory line lists at most 10 file paths; longer lists are truncated with a trailing `,...`. This avoids advisory spam when many files in the same category change.
- **Non-halting contract:** Step 6b MUST NOT halt the workflow. The skill always proceeds to Step 7 Refactor after the advisory pass — even when all three advisories fire.
- Emit a single-line gate log to stderr: `step6b_gate: advisories={count}` where `count` is the number of advisory lines emitted (0, 1, 2, or 3).
<!-- step 6b end -->

### Step 7 -- TDD Refactor Phase

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 7 tdd-refactor {story_key}` to record the step-boundary event.

> [!yolo]
> Step 7 is covered by the declarative `yolo_steps: [5, 6, 7, 15]` frontmatter declaration. Under YOLO, the cumulative TDD diff (Steps 5/6/7) is validated by the single post-Refactor Val pass at Step 7b — that pass surfaces refactor-introduced test regressions (previously-green tests now failing tagged in Val's input context). The 3-iteration auto-fix loop owned by Step 7b enforces the attempt-cap gate: 3 attempts max, cap exhaustion stops with finding list, no silent pass. The Step 7 body itself stays pause-free — the pause-free TDD invariant is non-negotiable. Step 7a (risk-gated TDD review hook) is OUTSIDE this YOLO branch's scope.

> **Developer-authored (Step 3b).** The refactoring in this step is performed by the resolved `{stack}-dev` developer subagent, dispatched per the Step 3b contract — NOT by the main-turn orchestrator. The orchestrator does NOT refactor code inline; it dispatches the developer and then runs the Step 7a gate and the Step 7b Val-in-TDD pass on the result.

- The developer improves code quality while keeping all tests green.
- The developer extracts shared utilities, decomposes large functions, improves naming, removes duplication.
- Run the test suite -- verify all tests STILL PASS.

### Step 7a -- TDD Review Gate (Refactor phase)

<!-- step7 tdd-review-gate begin -->
After Step 7 completes with all tests still green, invoke the risk-gated TDD review hook. Decision matrix and dispatch contract mirror Steps 5a and 6a — the only difference is `phase=refactor`.

This gate sits OUTSIDE the Step 7 TDD body so the pause-free TDD invariant is preserved — the body of Step 7 itself contains no `AskUserQuestion` and no `HALT` directive.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/tdd-review-gate.sh {story_key} refactor`. Capture stdout as `decision`.
- **`SKIP`:** Continue silently to Step 7b. NO `AskUserQuestion`. Emit `step7_tdd_gate: phase=refactor verdict=skip`.
- **`PROMPT`:** Next tool invocation MUST be `AskUserQuestion` with the three verbatim labels — `review-myself`, `route-to-qa`, `proceed-anyway` (case-sensitive, hyphen-sensitive, in that order, no fourth option).
  - On `review-myself`: HALT for user-driven review; `/gaia-resume` re-enters at this gate point.
  - On `route-to-qa`: dispatch the `tdd-reviewer` subagent in fork context with the Refactor-phase diff (include the story key as the first token in the description field, followed by a colon and a task summary). Surface the verdict (line-by-line for WARNING-only). HALT on `severity: CRITICAL` in BOTH YOLO and non-YOLO. Findings append to `.gaia/memory/checkpoints/{story_key}-tdd-review-findings.md`.
  - **WARNING-only routing (PASSED verdict).** A WARNING-only verdict is `PASSED`: surface each WARNING line-by-line and CONTINUE to the next phase — WARNINGs are carried to the Step 7b Val-in-TDD pass or captured as Findings. The gate MUST NOT auto-fix a WARNING inside this hook. If a code/test fix is undertaken at all, it routes ONLY by re-dispatching the `{stack}-dev` developer subagent (Step 3b contract, `subagent_type: gaia:<persona>`) — NEVER orchestrator-inline `Edit`/`Write`, and NEVER a bare general-purpose `Agent()` with no `subagent_type`. The orchestrator is the bridge, not the engineer; the `tdd-reviewer` never writes source.
  - On `proceed-anyway`: record a timestamped decision (UTC ISO-8601 + phase=`refactor` + reason) in the dev-story checkpoint via the PostToolUse `checkpoint.sh` write hook. Continue to Step 7b.
  - Emit `step7_tdd_gate: phase=refactor verdict=prompt choice={review-myself|route-to-qa|proceed-anyway}`.
- **`QA_AUTO`:** Dispatch the `tdd-reviewer` subagent with the same payload as `route-to-qa`, including the story-key-prefixed description. Surface the verdict; HALT on CRITICAL in BOTH modes. Emit `step7_tdd_gate: phase=refactor verdict=qa_auto`.

The hook fires exactly once per Step 7 and ALWAYS BEFORE Step 7b Val-in-TDD pass.
<!-- step7 tdd-review-gate end -->

<!-- step 7b begin -->
### Step 7c -- Touch-set Drift Check (concurrent sprints only)

Same protocol as Step 5b. Run `${CLAUDE_PLUGIN_ROOT}/scripts/drift-detect.sh --story "$STORY_FILE"` after the Refactor phase. Same halt/resume/finding semantics.

### Step 7b -- Val-in-TDD single post-Refactor pass

After Step 7 Refactor completes with all tests green, run a SINGLE Val pass over the diff (artifacts touched during Steps 5-7) before moving on to Step 8 Capture Findings. This restores V1's Val-in-TDD capability without re-introducing per-phase pauses inside the TDD body — Steps 5/6/7 remain pause-free per the contract enforced by `tests/skills/gaia-dev-story-step7b-val.bats`.

This loop runs unconditionally — both YOLO and non-YOLO. There is NO YOLO-mode gate at Step 7b; YOLO-mode detection lives only at the Step 4 planning gate. The body MUST NOT redefine or re-implement YOLO-mode detection — single-source-of-truth.

Loop semantics mirror the planning-gate YOLO loop: 3-iteration cap, CRITICAL+WARNING gating, INFO-only break, audit-file append, HALT-on-exhaustion. The differences are the input (TDD diff vs. plan) and the audit-file name (`{story_key}-tdd-val-findings.md` vs. `{story_key}-yolo-plan-findings.md`).

- The next tool invocation MUST be the `gaia-val-validate` skill on the diff (artifacts touched during Steps 5-7) via the **main-turn Agent tool** (include the story key as the first token in the description field, followed by a colon and a task summary). After the Agent call returns, write the sentinel by passing Val's returned envelope to `write-val-envelope.sh --envelope <json>` and **capture its stdout as `{sentinel_path}`**. Then source `${CLAUDE_PLUGIN_ROOT}/scripts/lib/assert-agent-envelope.sh` and invoke `assert_agent_envelope {sentinel_path}` using the captured path; on non-zero exit, HALT with the canonical error string `HALT: Val agent envelope assertion failed — sentinel absent, malformed, or forged at {path}` — DO NOT fall through to self-judged validation.
- **Auto-fix routes to the developer.** Because the diff is application code (Step 3b: code is developer-authored), each iteration's CRITICAL+WARNING auto-fixes are applied by re-dispatching the `{stack}-dev` developer subagent (Step 3b contract) with the finding set — NOT by the orchestrator's own `Edit`/`Write`. The orchestrator owns the loop control (iteration cap, audit append, HALT-on-exhaustion) but never writes production code itself. The developer dispatch stays single-level (no nested subagent spawn inside the loop).
- **Path-traversal mitigation:** BEFORE constructing the audit-file path, validate `story_key` against the regex `^E[0-9]+-S[0-9]+$`. On mismatch, abort Step 7b with a clear error and emit no writes — never sanitize-and-continue. Reference shell idiom: `printf '%s\n' "$story_key" | grep -Eq '^E[0-9]+-S[0-9]+$'`. The regex check MUST run before any path is constructed and before any audit-file write.
- **Audit file:** persist findings to `.gaia/memory/checkpoints/{story_key}-tdd-val-findings.md` on every iteration. Append per iteration — never overwrite, never truncate. Two consecutive end-of-story runs append a fresh set of `## Iteration {N} — {timestamp}` sections under the existing ones; entries from prior runs MUST be preserved verbatim. Each section body is the structured findings JSON or YAML returned by Val.
- **Auto-fix vocabulary** for diff-level findings: line edits, function-signature corrections, missing test assertions, dead code removal. Anything beyond the diff (e.g., cross-cutting refactors) is logged as Dev Notes and deferred — auto-fix MUST stay scoped to the diff.
- **Canonical pseudocode (DoD documentation requirement):**

```
diff = gather_diff(steps=[5,6,7])
iteration = 0
while iteration < 3:
  findings = val.validate(diff)              # gaia-val-validate, severity in {CRITICAL, WARNING, INFO}
  critical = filter(findings, severity="CRITICAL")
  warning  = filter(findings, severity="WARNING")
  audit_append(iteration, findings)          # .gaia/memory/checkpoints/{story_key}-tdd-val-findings.md
  if not critical and not warning:           # INFO-only or empty -> break
    break
  dispatch_developer(fixes=critical + warning)  # {stack}-dev subagent applies code fixes (single-level)
  iteration += 1
if iteration == 3 and (critical or warning):
  HALT with remaining findings + audit-file path
else:
  proceed to Step 8 (Capture Findings)
```

- **Halt-on-exhaust behavior (AC2):** if the loop exhausts the 3-iteration cap with remaining CRITICAL or WARNING findings, HALT with an actionable message that names the remaining findings and points to `.gaia/memory/checkpoints/{story_key}-tdd-val-findings.md`. Direct the user to `/gaia-fix-story` or to re-run with the audit file as context. The 3-iteration cap MUST NOT be bypassed.
- **INFO-only break:** if Val returns INFO-only findings (or no findings) on any iteration, break the loop and proceed to Step 8 immediately — INFO findings are advisory and never gating.
- **Single Val pass per story:** Step 7b runs Val ONCE per story-end, not once per Refactor cycle. Multiple Refactor iterations within Step 7 are part of the TDD body — they do NOT each trigger a Val pass.
- Emit a single-line gate log to stderr per iteration: `step7b_gate: iteration={N} outcome={clean|info_only|findings_present}`. On loop exit emit a terminal verdict: `step7b_gate: verdict=passed` when the loop broke on clean / info_only, or `step7b_gate: verdict=halted` when the 3-iteration cap was reached with remaining CRITICAL or WARNING findings.
<!-- step 7b end -->

### Step 8 -- Capture Findings

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 8 capture-findings {story_key}` to record the step-boundary event.

- Review any out-of-scope issues discovered during implementation.
- Add findings to the story file's Findings table.

<!-- step 9 dod-check wire begin -->
### Step 9 -- Definition of Done

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 9 definition-of-done {story_key}` to record the step-boundary event.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/dod-check.sh` (export `STORY_FILE` to the absolute story path so the subtask check fires). The script runs build / tests / lint / secrets / subtask checks plus an informational PR-merge applicability row, and emits one YAML row per check: `- { item: <name>, status: PASSED|FAILED, output: <captured output> }`. Exit 0 = all PASSED; non-zero = at least one FAILED.
- **Tool-presence guards.** Any optional tool invoked from
  `dod-check.sh` (coverage, mypy, ruff, black, eslint, etc.) MUST be wrapped
  with a presence guard before invocation. Pattern:
  ```bash
  if command -v coverage >/dev/null 2>&1; then
    coverage report || true
  else
    echo "[WARN] coverage not installed; skipping coverage report" >&2
  fi
  ```
  Without the guard, a missing tool produces a fatal `command not found`
  that the DoD loop counts as a FAILED row and burns an auto-fix iteration
  on a non-actionable error. Guard each optional tool individually — do
  not stack them under one umbrella `command -v` because partial chains
  (coverage installed, mypy missing) still need to run coverage.
- Parse the YAML output and render a human-readable summary; the helper script holds the deterministic mechanics — DO NOT re-implement build/test/lint/secrets/subtask checks inline in this skill.
- On any FAILED row: auto-fix the underlying issue (test failure, lint warning, staged secret, unchecked subtask) and re-run `dod-check.sh`. Cap at 3 auto-fix iterations; on cap exhaustion, HALT with the failing rows and direct the user to intervene.
- ACs met / docs updated remain LLM-evaluated since they are intent-level checks, not script-checkable.
- **PR-merge DoD item adapts to the promotion chain.** The `pr_merge` row is always SKIPPED and never blocks. When its output starts with `not applicable:` (no promotion chain configured, no git remote, or no git work tree), there is no PR to merge: mark the story's PR-merge Definition of Done item as `- [x] ... — N/A (<reason from the row>)` so the checklist can be completed. When it starts with `pending:`, leave the item unchecked here and tick it only after the merge is verified (Step 14).
<!-- step 9 dod-check wire end -->

<!-- step 9a pre-push review begin -->
### Step 9a -- Pre-push review (opt-in)

This sub-step is gated on the `dev_story.review_before_merge` config key. Run
`${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh mode` to
read the active ordering. Any non-zero exit is a HALT with its stderr, naming the
key: a bad value or an unresolvable config is never read as the default order.
When it prints `default`, skip this sub-step entirely
and fall through to Step 10 (today's default order, unchanged). When it prints
`pre-push`, first run
`${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/review-order.sh check-layout --story {story_file}`.
Exit 1 = HALT before any status change, commit or review, naming the layout and
both remedies: enable worktree mode with `GAIA_WORKTREE_MODE=1`, or set
`dev_story.review_before_merge` to false. Never fall back to the default order.
Any other non-zero exit except 3 (non-git workspace, continue) is also a HALT.
Then execute the following sequence:

1. **Promotion-chain guard.** Run
   `(cd "${PROJECT_PATH:-.}" && "${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/promotion-chain-guard.sh")`.
   Its results mean what they mean in Step 10. On `PRESENT:<branch>`, capture the
   branch as `$PR_BASE`. `ABSENT` does not halt here: the reviews still run on
   the local tree and both ancestor checks are skipped. On the non-git skip,
   mirror the `[NOTICE] non-git workspace` line from Step 10, continue, and skip
   both ancestor checks.

2. **Commit.** Build the commit message with `commit-msg.sh` and commit locally
   in the worktree. Do NOT push yet. A clean tree skips this item: a resumed run
   arrives with its commit already made, and `git commit` would fail with nothing
   to commit. In a non-git workspace there is nothing to commit; skip this item.
   Stage tracked modifications and any new files named in the story's File List.
   HALT and name any untracked file outside the File List rather than committing
   it silently:
   ```bash
   if [ -n "$(git -C "${PROJECT_PATH:-.}" status --porcelain)" ]; then
     # Stage tracked modifications (modified and deleted files).
     git -C "${PROJECT_PATH:-.}" add -u
     # Stage new files that the story's File List names. The File List is the
     # source of truth for expected new files; anything not in it is a stray.
     _file_list="$(awk '
       /^###[[:space:]]+File List/ { s=1; lvl=3; next }
       /^##[[:space:]]+File List/  { s=1; lvl=2; next }
       s && lvl==3 && /^###?[[:space:]]/ { s=0 }
       s && lvl==3 && /^#[[:space:]]/    { s=0 }
       s && lvl==2 && /^##?[[:space:]]/  { s=0 }
       s && /^- / { sub(/^- /,""); gsub(/`/,""); sub(/[[:space:]].*/,""); if (length($0)>0) print }
     ' {story_file})"
     if [ -n "$_file_list" ]; then
       while IFS= read -r _fl_entry; do
         [ -n "$_fl_entry" ] || continue
         if [ -e "${PROJECT_PATH:-.}/$_fl_entry" ]; then
           git -C "${PROJECT_PATH:-.}" add -- "$_fl_entry" 2>/dev/null || true
         fi
       done <<< "$_file_list"
     fi
     # Check for remaining untracked files. HALT if any exist outside the
     # File List. Secret-pattern exclusions stay as defence in depth.
     _untracked="$(git -C "${PROJECT_PATH:-.}" ls-files --others --exclude-standard \
       -- ':!.env' ':!.env.*' ':!*.pem' ':!*.key' ':!*.tmp')"
     if [ -n "$_untracked" ]; then
       printf 'HALT: untracked files found that are not in the File List:\n%s\n' "$_untracked" >&2
       printf 'Add them to .gitignore, remove them, or add them to the story File List and stage them.\n' >&2
       exit 1
     fi
     _msg="$("${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/commit-msg.sh" {story_file})"
     git -C "${PROJECT_PATH:-.}" commit -qF - <<<"$_msg"
   fi
   ```

3. **Preflight gate.** Run the preflight commands (same runner as Step 10):
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/run-configured-commands.sh" \
     --key preflight_commands --workdir "${PROJECT_PATH:-.}"
   ```
   On failure, HALT. After the preflight succeeds, verify the working tree is
   still clean (`git status --porcelain` empty in `${PROJECT_PATH:-.}`). If the
   preflight modified tracked files (for example a formatter adding a trailing
   newline), HALT before the review — tell the developer the working tree does
   not match the committed HEAD and to commit the change and re-run. In a
   non-git workspace skip the clean-tree check.

4. **Transition to review.** Run
   `${CLAUDE_PLUGIN_ROOT}/scripts/transition-story-status.sh {story_key} --to review`.

5. **Seed Review Gate.** Run
   `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/init-review-gate.sh {story_file}`.

6. **Interactive gate (non-YOLO).** When `yolo-mode.sh is_yolo` returns
   non-zero, ask the user (AskUserQuestion) whether to run the six reviews now
   or stop. On stop: the story stays in `review`, nothing is pushed, the
   worktree and branch and local commit are preserved, and the output includes
   the exact `/gaia-dev-story {story_key}` command to resume. When no story
   worktree exists (no promotion chain, or a non-git workspace), the command
   to print is `/gaia-run-all-reviews {story_key}` instead. On proceed (or
   in YOLO mode): continue to the next sub-step.

7. **Ancestor check (pre-review).** When the guard in item 1 returned
   `PRESENT:<branch>`, run
   `review-order.sh ancestor-check --base "$PR_BASE"`. Exit 0 = ok; exit 1 =
   HALT before review, naming the base tip and HEAD and telling the developer
   to rebase or merge the base and re-review (never rebase automatically);
   exit 3 = skipped (non-git CWD, proceed).

8. **Six-gate review.** Invoke `/gaia-run-all-reviews {story_key}` with
   `--bind-head "$(git -C "${PROJECT_PATH:-.}" rev-parse HEAD)"` so that every
   reviewer's PASSED verdict is bound to the committed HEAD and stale rows
   from prior fix cycles are re-reviewed. In a non-git workspace there is no
   HEAD to bind: omit `--bind-head`.

9. **Fix loop.** On a non-COMPLETE composite (from `review-gate.sh
   review-gate-check`), dispatch the resolved `{stack}-dev` developer (the
   Step 3b contract) with the failed review reports. The fixes are committed
   in the worktree while the story stays in `review`. Re-run reviews via
   `/gaia-run-all-reviews {story_key} --bind-head <new HEAD>`, which uses
   `review-skip-check.sh --bind-head <new HEAD>` to put stale PASSED rows
   into the `run` partition. Round counting and ESCALATE are routed through
   the fix-cycle cap's count-and-decide step in `/gaia-run-all-reviews` — no
   second counter.

   On ESCALATE, ask the user to descope or accept override. On descope:
   nothing is pushed and the story follows the cap's sanctioned transition
   route. On accept override: push and PR proceed, but `merge.sh` still
   refuses the merge unless the composite is COMPLETE or the operator
   confirms the existing terminal bypass — the run reports that the merge is
   waiting on the operator. On ESCALATE during a YOLO or autonomous sprint
   run, HALT on AskUserQuestion with the story in `review`, the worktree
   kept and nothing pushed.

10. **Ancestor check (pre-push).** When the guard in item 1 returned
    `PRESENT:<branch>`, re-run `review-order.sh ancestor-check
    --base "$PR_BASE"` immediately before push. If the base advanced during the
    review, HALT before push even with a COMPLETE composite — the reviewed
    commit would fail the merge-time stale-base guard.

11. **Reviewed-head assertion.** When the guard in item 1 returned `ABSENT`,
    skip this item: nothing is pushed and the story ends in `review`. Otherwise run
    `review-order.sh assert-reviewed-head --story {story_file}`. If the
    working tree is dirty or any Review Gate row is bound to a SHA other than
    HEAD, HALT before push naming the mismatch. Exit 3 = skipped (non-git
    workspace, proceed).

After Step 9a completes, fall through to Step 10 (which skips its own commit,
preflight, and `--to review` transition in pre-push mode — they already ran).
<!-- step 9a pre-push review end -->

<!-- step 10 git-push wire begin -->
### Step 10 -- Commit and Push

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 10 commit-push {story_key}` to record the step-boundary event.

**Touch-set drift check (concurrent sprints only).** Before staging files for commit, run `${CLAUDE_PLUGIN_ROOT}/scripts/drift-detect.sh --story "$STORY_FILE"`. Same halt/resume/finding protocol as Step 5b. This catches drift introduced during the TDD cycle that was not caught by the per-phase checks.

**Pre-push mode guard.** A non-zero exit from `review-order.sh mode` is a HALT. When `review-order.sh mode` prints `pre-push`, whether Step 10 is reached from Step 9a or by re-entry at the push step, Step 10 skips the commit (already built in Step 9a), the preflight gate (already ran in Step 9a), and the `--to review` transition at the end (already in `review`). The promotion-chain guard, push, and everything after the push are NOT skipped — they run as usual. The `step 10 git-push wire` marker pair is kept intact.

<!-- step10 script-wiring begin -->
At the top of the CI section — before any commit / push action — the orchestrator
MUST consult the deterministic promotion-chain guard. This replaces the LLM
narrative that previously inferred CI configuration inline.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/promotion-chain-guard.sh`.
  Exit 0 with `PRESENT:<branch>` on stdout = resolved first promotion-chain branch;
  exit 1 = `ABSENT` (stderr names the missing config and points to `/gaia-ci-edit`);
  exit 0 with empty stdout AND a `skipped (non-git CWD)` line on stderr = non-git
  workspace skip (the project-root `docs/` layout is outside any git work tree).
  On `ABSENT` or non-git skip, Steps 10–13 (push, PR, CI, merge) MUST be skipped —
  the story can still complete locally but the promotion gates do not fire. On
  `PRESENT`, capture the branch as `$PR_BASE` for use by `pr-create.sh --base`.

  **Non-git skip surface.** When the guard emits the `skipped
  (non-git CWD)` stderr line, the orchestrator MUST mirror it as a top-level
  `[NOTICE] non-git workspace — promotion gates skipped (CWD outside any git
  tree)` operator surface line before continuing. Otherwise the skip is
  invisible in the run log and operators only discover Steps 10–13 didn't
  fire after the fact.
- For commit-message construction, run
  `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/commit-msg.sh {story_path} [--scope <product_scope>]`
  and feed its stdout to `git commit -F -`. Do NOT compose Conventional Commit
  subject lines inline — `commit-msg.sh` is the single source of truth.

  **Scope choice rule.** The `--scope` flag accepts the lowercase name of the
  main skill or script area the change touches; omit only when the change
  spans many areas. The scope must NOT be a story key — story keys belong
  in the `Story:` body line.

  The script emits:
  ```
  <type>[(<scope>)]: <title>

  Story: <story_key>
  ```
  The story key is in the body `Story:` line, never in the subject scope.
  The no-`Claude` / no-`AI` / no-`Co-Authored-By` policy from CLAUDE.md is enforced.

**Narrative Fallback (deprecated v1.131.x → v1.132.0):**
For brownfield projects on a stale plugin where these scripts are not yet present,
fall back to the legacy LLM narrative path:

```
if ! command -v promotion-chain-guard.sh >/dev/null 2>&1; then
  # legacy narrative: infer CI config from project-config.yaml inline
fi
if ! command -v commit-msg.sh >/dev/null 2>&1; then
  # legacy narrative: compose Conventional Commit subject inline
fi
```

This fallback is retained for ONE minor version (v1.131.x → v1.132.0) so brownfield
users with stale plugins do not break mid-upgrade. It will be removed in v1.132.0.
<!-- step10 script-wiring end -->

**Skill rename advisory (optional).** If the story involves renaming a skill directory or test file, run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/skill-rename-preflight.sh --old <old-name> --new <new-name>` before pushing. The helper scans CI workflows, knowledge CSVs, lifecycle YAML, both test directories, and the renamed SKILL.md for stale references. It always exits 0 (advisory, non-blocking).

- Run `scripts/git-branch.sh` to verify branch state.
- Stage and commit with conventional commit format.

**Preflight gate (opt-in).** Before pushing, run the project-configured preflight commands. The gate is a deterministic runner, not agent judgement — it executes each configured command sequentially and halts on first failure.

```bash
bash "${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/run-configured-commands.sh" \
  --key preflight_commands --workdir "${PROJECT_PATH:-.}"
```

Exit 0 = all commands passed (or none configured) — proceed to push. Exit 1 = a command failed — HALT the push. The runner names the failing command and its exit code on stderr. When no `preflight_commands` key exists in project config, the gate is a silent no-op. The commands run unsandboxed with the user's own privileges from the project config; timeouts are the user's responsibility (wrap with `timeout`).

**Lint pack (opt-in preflight command).** The deterministic lint pack (`scripts/lint-pack.sh`) catches known mechanical bug types — leaked internal identifiers, spliced `yq`/`jq` values, hardcoded credentials, bash-4-only constructs, `sed -i ''`, `|| skip` in red tests, and syntax errors. To enable it, add it to `preflight_commands` in project config. Use `--diff` mode so only lines added in the current branch are checked, avoiding false positives on pre-existing content. A syntax error is still reported wherever bash finds it in a changed file, and a file git treats as binary is checked whole, because git gives no line data for it. Replace `<base-branch>` with your project's base branch (e.g. `main` or `staging`).

For projects that contain the plugin source tree (e.g. the framework repository itself):

```yaml
preflight_commands:
  - 'set --; [ -f .gaia/lint-pack.yaml ] && set -- --config .gaia/lint-pack.yaml; bash plugins/gaia/scripts/lint-pack.sh "$@" --diff "origin/<base-branch>...HEAD"'
```

For user projects where the lint pack is installed via the plugin cache, use a runtime discovery pattern:

```yaml
preflight_commands:
  - 'p=""; for f in "$HOME"/.claude/plugins/cache/gaiastudio-ai-gaia-framework/gaia/*/scripts/lint-pack.sh; do p="$f"; done; [ -f "$p" ] || { echo "lint-pack: plugin not installed" >&2; exit 1; }; set --; [ -f .gaia/lint-pack.yaml ] && set -- --config .gaia/lint-pack.yaml; bash "$p" "$@" --diff "origin/<base-branch>...HEAD"'
```

The leaked-identifier rule is configured through the `lint_pack.leaked_identifiers` key in project config or via a `.gaia/lint-pack.yaml`, which these commands pass with `--config` only when it exists. Without configuration, the rule is off and reported as skipped. All other rules are unconditional. Pass `--exclude <rule-id>` to suppress a rule; pass `--report <path>` to control the JSON report location (default: a temp file, never inside the working tree). See the recipes page for full usage.

- **Pre-push guards (pre-push mode only).** Immediately before `git-push.sh`, run `review-order.sh ancestor-check --base "$PR_BASE"`, then `review-order.sh assert-reviewed-head --story {story_path}`. Exit 1 from either = HALT before push, and never rebase automatically. A re-entry at the push step skips Step 9a, so these are its only checks. In default mode neither runs.
- Run `${CLAUDE_PLUGIN_ROOT}/scripts/git-push.sh` to push the current branch to `origin`. The shared helper (a) refuses to push from `main` / `staging` (delegating to `lib/dev-story-security-invariants.sh::assert_branch_not_protected` when present), (b) retries ONCE on transient network errors (e.g., `Could not resolve host`, `Operation timed out`) with a 5-second backoff, (c) retries a temporary remote rejection (e.g., a locked ref) up to 3 times with growing delays — a network error during those retries uses up one of them; `GAIA_GIT_PUSH_MAX_RETRIES` (maximum 5) and `GAIA_GIT_PUSH_BACKOFF_BASE` (maximum 30 seconds) adjust this, and a value that is invalid or above the maximum is refused before any push — and (d) fails LOUDLY with no retry on auth / permission errors, permanent rejections (e.g., a declined hook or a protected branch), and unrecognised errors. DO NOT inline `git push` here — the helper is the single source of truth. The helper acts on `${PROJECT_PATH:-.}`, so in worktree mode it pushes the story worktree's branch; with the variable unset it uses the current directory exactly as before.
- Run `${CLAUDE_PLUGIN_ROOT}/scripts/transition-story-status.sh {story_key} --to review` after all gates pass.
<!-- step 10 git-push wire end -->

### Step 11 -- Create PR

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 11 create-pr {story_key}` to record the step-boundary event.

<!-- step 11a forbidden-sentinel scan begin -->

**Step 11a — Forbidden-sentinel scan.**

BEFORE invoking `pr-body.sh` / `pr-create.sh`, scan the production-path slice of the diff (feature branch vs the promotion-chain base) for any forbidden sentinel listed in the taxonomy SSOT at `knowledge/taxonomy/forbidden-sentinels.txt`. The scan is implemented in `scripts/lib/forbidden-sentinel-scan.sh` — the LLM does NOT inline the taxonomy or re-implement the matcher.

```bash
# $PROMOTION_BASE is captured in Step 10 via promotion-chain-guard.sh.
# Optional --allow-stub <reason> is forwarded from the dev-story args.
ALLOW_STUB_REASON="$(bash ${CLAUDE_PLUGIN_ROOT}/scripts/lib/forbidden-sentinel-scan.sh \
  --base-ref "$PROMOTION_BASE" \
  ${ALLOW_STUB:+--allow-stub "$ALLOW_STUB"})" || exit 1
```

**Behaviour:**
- exits 0 if no forbidden sentinels in the production-path diff slice (or `--allow-stub` accepted).
- exits 1 with canonical stderr `HALT: forbidden sentinel <S> in <path>:<line> — add a Finding row or pass --allow-stub=<reason> to /gaia-dev-story` on a production-path match.
- exits 1 with `--allow-stub reason must cite a story ID (Ex-Sx) or AI ID (AI-YYYY-MM-DD-N) — got: <reason>` on a malformed `--allow-stub` value.

**Production-path filter (AC6):** the scan EXEMPTS `gaia-framework/plugins/gaia/tests/**`, any `**/tests/fixtures/**` subtree, `.gaia/memory/**`, `docs/**`, `.github/**`, and any `*.bats` file (defense-in-depth).

**`--allow-stub` reason regex (AC4):** `^(E[0-9]+-S[0-9]+|AI-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]+):` — must end with a colon so the reason is at minimum `<id>: <prose>`. Bare prose is rejected.

**HALT delivery:** inline `printf` to stderr + `exit 1`. `halt-event.sh` is gaia-meeting-scoped (not a shared library); a future relocation to `scripts/lib/` is a separate cross-cutting refactor and explicitly out of scope here.

**Reason forwarding (AC5):** on `--allow-stub` accept, the helper echoes the reason on stdout. The Step 11 caller MUST capture it and forward it to `pr-body.sh` via `--allow-stub-reason "$ALLOW_STUB_REASON"` so the override appears as a fifth section in the PR body.

<!-- step 11a forbidden-sentinel scan end -->

<!-- step11 script-wiring begin -->
The PR body is sourced from `pr-body.sh` — the LLM no longer composes the body
inline.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/pr-body.sh {story_path}
  [--allow-stub-reason "$ALLOW_STUB_REASON"]` and capture stdout as `$PR_BODY`.
  The script emits the four canonical Markdown sections (Acceptance Criteria,
  Definition of Done, Diff Stat, Story-link); when `--allow-stub-reason` is
  supplied (forwarded from Step 11a), pr-body.sh emits a fifth
  section `## Allow-stub override` containing the reason.
- Then invoke `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/pr-create.sh
  {story_key} "$PR_TITLE" --body-file <(printf '%s\n' "$PR_BODY")` where
  `$PR_TITLE` is the first line (subject) of the Step 10 commit message.
  The `--body-file` flag passes `$PR_BODY` (the pre-rendered body from
  `pr-body.sh`) so that `pr-create.sh` consumes it rather than constructing
  one inline. Do NOT hand-craft the PR body in chat — `pr-body.sh` is the single
  source of truth.

  **Resumed-run instruction.** When Step 11 runs after a context break (the
  Step 10 commit message is no longer in the conversation context), re-run
  `commit-msg.sh {story_path} [--scope <product_scope>]` with the same
  `--scope` used in Step 10. Extract `$PR_TITLE` from the first line of the
  fresh output. Do NOT guess the title or omit the scope.

**Narrative Fallback (deprecated v1.131.x → v1.132.0):**
For brownfield projects on a stale plugin where `pr-body.sh` is not yet present,
fall back to the legacy LLM narrative path:

```
if ! command -v pr-body.sh >/dev/null 2>&1; then
  # legacy narrative: pr-create.sh composes a default body from $STORY_KEY
fi
```

This fallback is retained for ONE minor version (v1.131.x → v1.132.0) so brownfield
users with stale plugins do not break mid-upgrade. It will be removed in v1.132.0.
<!-- step11 script-wiring end -->

- `pr-create.sh` targets the first promotion chain environment as resolved by `promotion-chain-guard.sh` in Step 10.

### Step 12 -- Wait for CI

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 12 wait-ci {story_key}` to record the step-boundary event.

- **Preferred (background):** Run `scripts/ci-wait.sh {pr_number}` as a background command (no `--timeout` — the script honours the config value or its 30-minute default internally). Wait for the background command's completion notice before evaluating the result; never start Step 13 before the script finishes.
- **Fallback (foreground):** If background running is unavailable, fall back to bounded foreground runs. The total budget equals the configured `ci_wait_timeout_minutes` or the 30-minute default. Run `scripts/ci-wait.sh {pr_number} --timeout {T}` with `{T}` = min(8, remaining budget in minutes) and the Bash tool timeout set to 600000 ms (10 minutes). After each run, apply the outcome rules below; on a "timed out" result with budget remaining, re-run with the next min(8, remaining).
- **Outcome rules (both paths):**
  - **Exit 0** with stdout containing "passed" → CI checks passed. Proceed to Step 13.
  - **Exit 1** with stderr containing "timed out" and budget remaining (foreground only) → re-run as described above.
  - **Exit 1** with stderr containing "timed out" and no budget remaining → HALT the story run (CI has not passed).
  - **Exit 1** with other stderr → CI check failed. Report the failure, name the failing checks from stderr, and HALT the story run.
- The script polls required checks via `gh pr checks --required` on each poll until the `gh` version reports the flag unsupported, then falls back to all checks (with a note on stderr). It validates JSON with jq, handles cancel buckets as failures, applies a two-poll stability rule to prevent early exit on late-registering checks, and respects a configurable grace window for repos where checks take time to appear.

**Post-CI smoke hook (opt-in).** After CI goes green and before merge, run the project-configured post-CI smoke commands. The hook uses the same deterministic runner as the preflight gate.

```bash
bash "${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/run-configured-commands.sh" \
  --key post_ci_smoke_commands --workdir "${PROJECT_PATH:-.}"
```

Exit 0 = all smoke commands passed (or none configured) — proceed to merge. Exit 1 = a command failed — HALT the merge. The smoke runs against the CI-verified commit; branch-drift detection is out of this step's scope. When no `post_ci_smoke_commands` key exists, nothing extra runs. The commands run unsandboxed with the user's own privileges.

### Step 13 -- Merge PR

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 13 merge-pr {story_key}` to record the step-boundary event.

- Run `scripts/merge.sh {pr_number} {story_key}` to merge the PR.
- The script handles conflict detection, branch protection, strategy selection, and — in concurrent mode — serialized promotion-merge locking and post-merge verification.
- **Exit code handling:**
  - **Exit 0:** Merge succeeded (and verified in concurrent mode). Proceed to Step 14.
  - **Exit 1:** Merge or verification failed. Report the failure and halt.
  - **Exit 3:** Merge deferred due to promotion-lock contention. The story stays in `review`, the worktree and branch are kept. Report "deferred" to the caller or orchestrator. **Step 14 is skipped when Step 13 returns exit 3.**
  - **Exit 4, 5, 7:** Lock errors (symlink detected, identity mismatch, or lock directory failure). Surface the error and halt.

### Step 14 -- Post-Completion Gate

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 14 post-completion-gate {story_key}` to record the step-boundary event.

- After Step 13 exits 0, verify that the story's feature-branch PR has actually been merged on the target branch, before any transition to `done` is accepted.
- Run `scripts/verify-pr-merged.sh {story_key} {target_branch}` where `{target_branch}` is derived from `ci_cd.promotion_chain[0].branch` in global.yaml. The target may include a remote prefix (e.g. `origin/staging`); the script strips it for the API check and keeps it for fallback.
- If no promotion chain is configured, pass `--no-chain` instead of a branch name. The script exits 3 (skip) and the gate passes silently for backward compatibility.
- In worktree mode this step runs against the primary checkout: Step 3a's teardown restores `PROJECT_PATH` there after a successful removal, so this gate and the retry it can trigger both act on a real tree.
- **Exit code 0 (pass):** The feature-branch PR is confirmed merged via the GitHub API. Proceed to Step 15.
- **Exit code 2 (fail):** PR not merged or not found. The orchestrator re-runs Steps 10-13 (commit, push, create PR, wait for CI, merge) in the main orchestrator context before advancing the story to done. This handles the case where the subagent completed implementation but failed to push or merge.
- **API-first verification:** The script queries `gh pr list` with a head-branch search to find the feature PR, then checks its merge state and target branch via `--jq` filtering. When `gh` is unavailable or the API call fails, it falls back to commit-grep with a WARNING. The fallback is auditable — a WARNING always appears in stderr.
- **Branch-prefix disambiguation:** The head-branch filter uses a trailing-dash delimiter (`feat/<key>-`) so a shorter key does not match a longer one sharing the same prefix.
- **Historical failure modes that motivated this gate:**
  - **No push:** Dev-story subagent completed implementation but never pushed commits. Orchestrator accepted `status=done` at face value. Sprint closed with unmerged code.
  - **Reviews without merge:** Dev-story subagent completed all reviews but skipped push/PR/merge steps. Same outcome -- orchestrator trusted the status and sprint closed without the code landing.

<!-- step 14b cache-refresh advisory begin -->
### Step 14b -- Post-merge cache-refresh advisory (non-blocking)

After Step 14's post-completion gate confirms the merge commit landed, surface a single advisory line if the PR diff touched any cacheable plugin file (SKILL.md, scripts/*.sh, agents/*.md, hooks/*.json). The advisory mirrors Step 6b's non-blocking contract — it MUST NOT halt the workflow under any condition.

- Build the touched-files list from the merged feature branch: `git diff --name-only "$PROMOTION_BASE..HEAD"` (or the squash-commit's name-only listing on the target branch).
- Pipe the list through `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/cache-refresh-advisory.sh --diff-files <path>` (or via stdin). The helper applies the deterministic filter and emits AT MOST one `step14b_advisory: plugin-cache refresh recommended — touched files: <list>` line to stderr.
- Exit code is ALWAYS 0 — the advisory never blocks Step 15. The reminder points the operator at the README's "Plugin cache refresh after merge" section.
- Why this matters: the Claude Code substrate caches plugin SKILL.md / scripts at `~/.claude/plugins/cache/gaiastudio-ai-gaia-framework/gaia/<version>/` at session start. Without a refresh, the same-session re-invocation of a changed skill runs the PRE-merge code (dogfooding-loop-specific friction). See the README's playbook section.

Emit a single-line gate log to stderr: `step14b_gate: advisories={count}` where `count` is 0 or 1.
<!-- step 14b cache-refresh advisory end -->

<!-- step 15 init-review-gate wire begin -->
### Step 15 -- Update Review Gate

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 15 update-review-gate {story_key}` to record the step-boundary event.

- Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/init-review-gate.sh {story_file}` to seed the Review Gate table. The helper is non-destructive: existing verdicts are preserved and only missing canonical rows are seeded with UNVERIFIED. The table uses a four-column format (`Review | Status | Report | Reviewed SHA`); the fourth column binds each verdict to the commit SHA it was reviewed on. Re-running on a complete table is a no-op.
- Update story status to `review` via `${CLAUDE_PLUGIN_ROOT}/scripts/transition-story-status.sh {story_key} --to review`.

> **Grace window note.** Within
> the **7-day post-flip grace window** after `/gaia-bridge-enable` flips
> `test_execution_bridge.bridge_enabled: true`, a review→done transition is
> permitted even when the composite `review-gate-check` returns PENDING
> (i.e. one or more of the six Review Gate rows is still UNVERIFIED) —
> the transition emits a WARNING rather than BLOCKING. This is the
> documented graceful-onboarding behavior for projects that just turned
> the bridge on: it gives operators a week to backfill the three
> test-execution gates (qa-tests, test-review, test-automate-review) on
> stories that completed dev BEFORE the bridge was wired. After 7 days
> the same composite PENDING verdict is BLOCKING: review→done is refused
> until every row is PASSED. To verify the active mode at any moment,
> run `${CLAUDE_PLUGIN_ROOT}/scripts/review-common/gating-flip-guard.sh
> --scan --impl-dir <impl-artifacts-dir>` — it enumerates status:review
> stories whose Review Gate still has non-PASSED rows. Mid-window
> approval is correct-by-spec but worth flagging in retro: a not-all-
> PASSED composite does NOT block done within the grace window.
<!-- step 15 init-review-gate wire end -->

<!-- step 16 begin -->
### Step 16 -- Auto-Reviews (YOLO-only)

**Timing.** Run `${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/emit-step-boundary.sh 16 auto-reviews {story_key}` to record the step-boundary event.

> [!yolo]
> Step 16 honors the declarative `yolo_steps: [15]` frontmatter declaration (the dispatch is logically the post-Step-15 hook; the framework split the dispatch into Step 16). Under YOLO, the six review skills run sequentially via the aggregator and ALL FAILED verdicts surface in the user-visible `## Review Summary` block — YOLO never silences a FAILED review. The Step 14 Post-Completion Gate remains a hard gate — `yolo_steps` does NOT include `14`.

YOLO-gated invocation of the six reviews that populate the Review Gate. Non-YOLO runs MUST NOT auto-fire reviews — the user manually invokes each review from the Review Gate UNVERIFIED rows. Silently auto-firing reviews in non-YOLO would erase user oversight.

**Pre-push skip guard.** A non-zero exit from `review-order.sh mode` is a HALT. When `review-order.sh mode` prints `pre-push` and every Review Gate row is already bound to the PR head (the reviewed worktree HEAD — with squash merges the commit on the base differs), skip Step 16 entirely. The reviews already ran in Step 9a; re-running them here would be redundant. Emit `step16_gate: pre-push=true verdict=skipped (reviews bound to HEAD)` and proceed.

- Run `${CLAUDE_PLUGIN_ROOT}/scripts/yolo-mode.sh is_yolo` to detect YOLO mode (single source of truth — never re-implement detection inline).

- If `is_yolo` returns non-zero (non-YOLO branch — default):
  - SKIP Step 16 entirely. Review Gate rows remain UNVERIFIED for manual user review.
  - Emit a single-line gate log to stderr: `step16_gate: yolo=false verdict=skipped`.
  - Proceed to skill end.

- If `is_yolo` returns zero (YOLO branch):
  - Invoke `gaia-run-all-reviews` via Skill-to-Skill delegation. The aggregator runs all six reviews (Code Review, QA Tests, Security Review, Test Automation, Test Review, Performance Review) sequentially in subagents.
  - Each review writes its verdict (PASSED / FAILED) into the matching Review Gate row via `review-gate.sh update`, which automatically binds the worktree HEAD as the reviewed SHA in the fourth column. After the aggregator completes, the Review Gate table is fully populated — no row remains UNVERIFIED.
  - Emit `step16_gate: yolo=true verdict=invoked` on entry and `step16_gate: yolo=true verdict=complete` on aggregator return.

- **FAILED-verdict surfacing.** After the aggregator returns, emit a `## Review Summary` block to the user. The block MUST list every review verdict on its own line (`- {review_name}: {PASSED|FAILED} — {report_path}`); the literal `FAILED` token is uppercase so downstream scanners can grep it. Then surface the composite verdict from `${CLAUDE_PLUGIN_ROOT}/scripts/review-gate.sh review-gate-check`: exit 0 → `**Composite Review Gate:** COMPLETE`; exit 1 → `**Composite Review Gate:** BLOCKED — {N} FAILED review(s) must be addressed before merge.`; exit 2 → `**Composite Review Gate:** PENDING — {N} UNVERIFIED row(s) remain.` YOLO MUST NOT collapse a BLOCKED verdict into a PASS.

- **Dispatch-failure error path.** If the aggregator fails to dispatch entirely (skill not installed, subagent errors before returning verdicts, or dispatch times out), emit the canonical YOLO dispatch failed error: `**YOLO dispatch failed:** auto-run-reviews dispatch did not return verdicts ({reason}). Review Gate rows remain UNVERIFIED. Run \`/gaia-run-all-reviews {story_key}\` manually.` YOLO MUST NOT silent-pass a dispatch failure as if reviews completed successfully — the user must be in the loop for the manual fallback.

- **Sequencing invariant (AC4):** Step 14 (post-completion gate) MUST run BEFORE Step 16. Step 16 NEVER precedes Step 14. The skill ordering above enforces this — Step 14's begin marker precedes Step 16's begin marker.
<!-- step 16 end -->

**Pre-push tail: move to `done`.** In pre-push mode only (`review-order.sh mode` prints `pre-push`), when Step 13 exited 0 and Step 14 exited 0, the last action of the run is `${CLAUDE_PLUGIN_ROOT}/scripts/transition-story-status.sh {story_key} --to done`. Step 15's `--to review` before it is a no-op. The tool's existing gates still apply, and exit 9 means the PR is not verified merged: report the refusal and leave the story in `review`. Step 13 exit 3 (merge deferred) and a project with no promotion chain end in `review` without this transition. In default mode this paragraph does not run.

### Step timing — sub-step instrumentation scope

The 16 principal `### Step N` boundaries above are instrumented with `step_boundary` lifecycle events for per-step wall-clock derivation. The following 10 lettered sub-steps are explicitly **out of scope for v1** and do not emit timing events: 2a, 2b, 3b, 5a, 6a, 6b, 7a, 7b, 9a, 14b. Sub-step instrumentation is a documented follow-up.

## Changelog

- **2026-05-14 — Step 11a forbidden-sentinel scan.** Added Step 11a between Step 10 (Commit and Push) and the existing Step 11 (Create PR) body. The new step invokes `scripts/lib/forbidden-sentinel-scan.sh --base-ref "$PROMOTION_BASE" [--allow-stub <reason>]` which sources the taxonomy SSOT (`knowledge/taxonomy/forbidden-sentinels.txt`) and scans the production-path slice of the feature-branch-vs-base diff for forbidden sentinels (STUB, MOCK, FIXME, XXX). Production-path filter EXEMPTS `tests/`, `**/tests/fixtures/`, `_memory/`, `docs/`, `.github/`, and any `*.bats` file (defense-in-depth). The `--allow-stub <reason>` override is gated on a story-ID or action-item-ID prefix regex; bare prose is rejected. Accepted reasons are forwarded to `pr-body.sh --allow-stub-reason` and emitted as a fifth `## Allow-stub override` section in the PR body. The scan fires BEFORE the PR is opened. HALT delivery is inline `printf + exit 1` (NOT halt-event.sh) — halt-event.sh is gaia-meeting-scoped, not a shared library; a future relocation is a separate refactor.
- **2026-05-13 — Sentinel-Write Writer Shift.** The Val sentinel write has been relocated from the Val sub-agent context to the orchestrator's main turn at three callsites in this skill: Step 4 `validate` user-branch, Step 4 YOLO auto-validation loop, and Step 7b Val-in-TDD post-Refactor pass. Val now RETURNS the sentinel content inside the envelope; each callsite writes the sentinel via the helper `plugins/gaia/scripts/lib/write-val-envelope.sh` BEFORE invoking `assert_agent_envelope`. The writer accepts Val's returned envelope shape DIRECTLY — it unwraps a nested `sentinel_envelope` (passing `persona_sig` through verbatim) or accepts a flat top-level sentinel, so each callsite pipes Val's returned envelope straight into the writer with no caller-side reshaping. Forgery resistance preserved via `persona_sig` binding to validator.md's on-disk sha256. Closes the substrate content-integrity false-fire that affected all three Val dispatch sites.
- **2026-05-12 — Val Bridge Migration.** Retargeted three Val dispatch sites to the main-turn Agent-tool dispatch model: Step 4 `validate` user-branch (planning gate), Step 4 YOLO auto-validation loop, and Step 7b Val-in-TDD post-Refactor pass. Each dispatch site now sources `assert-agent-envelope.sh` and invokes `assert_agent_envelope` immediately after the Agent call with HALT on assertion failure. Steps 10-16 (push/PR/CI/merge/review-gate) are intentionally untouched — they don't dispatch Val. Forgery resistance and promotion-chain regression are covered by `plugins/gaia/tests/val-bridge-migration.bats`.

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

This skill is Mode B-ready. Under the team-orchestration mode, the stack-developer work that the prose above describes as inline subagent dispatch is instead routed through the shared execution bridge library at `${CLAUDE_PLUGIN_ROOT}/scripts/lib/execution-mode-b-bridge.sh`, which itself layers on the shared dispatch library `${CLAUDE_PLUGIN_ROOT}/scripts/lib/dispatch-teammate.sh`.

- **Spawn seam.** The auto-detected stack developer authors the implementation. The orchestration runs `execution_spawn_subagent <stack-dev-persona> "gaia-dev-story"` ONCE to obtain a persistent teammate handle. That single teammate then carries context across the plan, implement, test, and PR-creation phases — it is never re-created between phases. Each phase is driven against the same handle, so the developer's context (from stack-persona load through to PR body) persists end-to-end.
- **Relay seam.** Each phase turn is relayed verbatim to the team lead via `execution_relay_turn <handle> <payload>`, so the produced artifacts (code, story file, PR body) are identical to the Mode A subagent-dispatch path — only the dispatch seam differs, never the produced output.
- **Shutdown seam.** At skill exit the orchestration runs `execution_shutdown`, which delegates to `shutdown_all` so no teammate pane is left orphaned.
- **Honest fallback.** Live Mode B is not exercisable in every Claude Code context. When the substrate is absent the bridge degrades to the existing Mode A foreground dispatch and emits a single `MODE_B_FALLBACK` token to stderr; the Mode A behaviour documented above remains the source of truth.

## Finalize

!${CLAUDE_PLUGIN_ROOT}/skills/gaia-dev-story/scripts/finalize.sh
