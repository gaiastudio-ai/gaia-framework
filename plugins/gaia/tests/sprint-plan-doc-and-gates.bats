#!/usr/bin/env bats
# sprint-plan-doc-and-gates.bats
#
# Locks three sprint-plan behaviors:
#   * the sprint-plan stub that `sprint-state.sh init` seeds is marked as a
#     stub and does not claim it is filled in "on the next invocation";
#   * plan-doc-check.sh refuses a missing plan, a stub plan, and a plan with
#     an empty Goals or Selected stories section, and accepts a written plan;
#   * the skill and its docs page document the plan-document check, the
#     main-turn envelope rule for story validation, and the lifecycle-gate
#     `--bypass` flag with its audit file.

load 'test_helper.bash'

setup() {
  common_setup
  CANONICAL="$SCRIPTS_DIR/sprint-state.sh"
  WRAPPER="$(cd "$BATS_TEST_DIRNAME/../skills/gaia-dev-story/scripts" && pwd)/sprint-state.sh"
  SKILL_DIR="$(cd "$BATS_TEST_DIRNAME/../skills/gaia-sprint-plan" && pwd)"
  CHECK="$SKILL_DIR/scripts/plan-doc-check.sh"
  SKILL_MD="$SKILL_DIR/SKILL.md"
  DOC_PAGE="$(cd "$BATS_TEST_DIRNAME/../../../documentation/commands" && pwd)/gaia-sprint-plan.html"
  export SPRINT_STATE_SCRIPT_DIR="$SCRIPTS_DIR"
  export MEMORY_PATH="$TEST_TMP/_memory"
  export PROJECT_PATH="$TEST_TMP"
  export PROJECT_ROOT="$TEST_TMP"
  ART="$TEST_TMP/impl-artifacts"
  export IMPLEMENTATION_ARTIFACTS="$ART"
  mkdir -p "$ART" "$MEMORY_PATH"
  export GAIA_SKIP_ORPHAN_SWEEP=1
}
teardown() { common_teardown; }

write_plan() {
  # write_plan <sprint_id> <goals body> <stories body>
  mkdir -p "$ART/sprint-plan"
  {
    printf -- '---\nartifact_type: sprint-plan\nsprint_id: "%s"\n---\n\n' "$1"
    printf '# Sprint plan: %s\n\n' "$1"
    printf '## Goals\n\n%s\n\n' "$2"
    printf '## Selected stories\n\n%s\n\n' "$3"
    printf '## Notes\n\nnone\n'
  } > "$ART/sprint-plan/$1-plan.md"
}

# ---------- stub marker ----------

@test "init stub is marked plan_status: stub and does not promise a later run (canonical)" {
  export SPRINT_STATUS_YAML="$TEST_TMP/sprint-status.yaml"
  run "$CANONICAL" init --sprint-id "sprint-9"
  [ "$status" -eq 0 ]
  stub="$ART/sprint-plan/sprint-9-plan.md"
  [ -f "$stub" ]
  grep -qx 'plan_status: stub' "$stub"
  run grep -F 'next invocation' "$stub"
  [ "$status" -ne 0 ]
}

@test "init stub is marked plan_status: stub (dev-story wrapper copy)" {
  export SPRINT_STATUS_YAML="$TEST_TMP/sprint-status.yaml"
  run "$WRAPPER" init --sprint-id "sprint-9"
  [ "$status" -eq 0 ]
  grep -qx 'plan_status: stub' "$ART/sprint-plan/sprint-9-plan.md"
}

@test "the wrapper copy of sprint-state.sh stays byte-identical to the canonical script" {
  cmp "$CANONICAL" "$WRAPPER"
}

# ---------- plan-doc-check.sh ----------

@test "plan-doc-check fails when the plan document is missing" {
  run "$CHECK" --sprint-id sprint-3
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing"* ]]
}

@test "plan-doc-check fails on the stub that init seeds" {
  export SPRINT_STATUS_YAML="$TEST_TMP/sprint-status.yaml"
  "$CANONICAL" init --sprint-id "sprint-4" >/dev/null 2>&1
  run "$CHECK" --sprint-id sprint-4
  [ "$status" -eq 1 ]
  [[ "$output" == *"stub"* ]]
}

@test "plan-doc-check fails on a stub written by an older plugin (placeholder text only)" {
  write_plan sprint-5 '_(populated by /gaia-sprint-plan Step 4)_' '- E1-S1'
  run "$CHECK" --sprint-id sprint-5
  [ "$status" -eq 1 ]
  [[ "$output" == *"placeholder"* ]]
}

@test "plan-doc-check fails when Selected stories is empty" {
  write_plan sprint-6 '- ship login' ''
  run "$CHECK" --sprint-id sprint-6
  [ "$status" -eq 1 ]
  [[ "$output" == *"Selected stories"* ]]
}

@test "plan-doc-check fails when Goals is empty" {
  write_plan sprint-7 '' '- E1-S1 (phase 1): first story of the login epic'
  run "$CHECK" --sprint-id sprint-7
  [ "$status" -eq 1 ]
  [[ "$output" == *"Goals"* ]]
}

@test "plan-doc-check passes on a written plan" {
  write_plan sprint-8 '- ship login' '- E1-S1 (phase 1): first story of the login epic'
  run "$CHECK" --sprint-id sprint-8
  [ "$status" -eq 0 ]
}

@test "plan-doc-check rejects a missing or unsafe sprint id with a usage error" {
  run "$CHECK"
  [ "$status" -eq 2 ]
  run "$CHECK" --sprint-id '../x'
  [ "$status" -eq 2 ]
}

# ---------- SKILL.md contract ----------

@test "SKILL.md Step 7 replaces the stub and runs plan-doc-check" {
  run awk '/^### Step 7 /{f=1;next} /^### Step 8 /{f=0} f' "$SKILL_MD"
  [[ "$output" == *"plan-doc-check.sh"* ]]
  [[ "$output" == *"plan_status: stub"* ]]
}

@test "SKILL.md Step 4a writes the plan document before its HALT" {
  run awk '/^### Step 4a /{f=1;next} /^### Step 5 /{f=0} f' "$SKILL_MD"
  [[ "$output" == *"plan-doc-check.sh"* ]]
  [[ "$output" == *"before"*"HALT"* ]]
}

@test "SKILL.md Step 4a keeps story validation and envelope writes in the main turn" {
  run awk '/^### Step 4a /{f=1;next} /^### Step 5 /{f=0} f' "$SKILL_MD"
  [[ "$output" == *"main turn"* ]]
  [[ "$output" == *"write-val-envelope.sh"* ]]
  [[ "$output" == *"never inside a dispatched subagent"* ]]
}

@test "SKILL.md Step 5 records why each story was selected" {
  run awk '/^### Step 5 /{f=1;next} /^### Step 6 /{f=0} f' "$SKILL_MD"
  [[ "$output" == *"why it was selected"* ]]
}

@test "SKILL.md documents the lifecycle-gate bypass flag and its audit file" {
  grep -qF -- '--bypass gaia-readiness-check --reason' "$SKILL_MD"
  grep -qF '.gaia/state/lifecycle-overrides.yaml' "$SKILL_MD"
  grep -qF 'lifecycle-overrides.sh append' "$SKILL_MD"
}

# ---------- docs page ----------

@test "docs page names the nested plan path, the bypass flag and the audit file" {
  grep -qF '.gaia/artifacts/implementation-artifacts/sprint-plan/{sprint_id}-plan.md' "$DOC_PAGE"
  run grep -F '.gaia/artifacts/implementation-artifacts/{sprint_id}-plan.md' "$DOC_PAGE"
  [ "$status" -ne 0 ]
  grep -qF -- '--bypass' "$DOC_PAGE"
  grep -qF '.gaia/state/lifecycle-overrides.yaml' "$DOC_PAGE"
}

# ---------- plan-doc-check: section structure ----------

write_raw_plan() {
  # write_raw_plan <sprint_id> : body read from stdin, written under $ART
  mkdir -p "$ART/sprint-plan"
  cat > "$ART/sprint-plan/$1-plan.md"
}

@test "plan-doc-check fails when Selected stories holds only a phase subheading" {
  write_raw_plan sprint-10 <<'PLAN'
---
artifact_type: sprint-plan
---
## Goals

- ship login

## Selected stories

### Phase 1

## Notes

none
PLAN
  run "$CHECK" --sprint-id sprint-10
  [ "$status" -eq 1 ]
  [[ "$output" == *"Selected stories"* ]]
}

@test "plan-doc-check fails when Goals ends at a higher-level heading with no body" {
  write_raw_plan sprint-11 <<'PLAN'
## Goals
# Appendix

text that belongs to the appendix, not to Goals

## Selected stories

- E1-S1: first story of the login epic
PLAN
  run "$CHECK" --sprint-id sprint-11
  [ "$status" -eq 1 ]
  [[ "$output" == *"Goals"* ]]
}

@test "plan-doc-check does not count comments or separator lines as section body" {
  write_raw_plan sprint-12 <<'PLAN'
## Goals

<!-- goals go here -->
<!--
  multi-line comment
-->
---
***

## Selected stories

- E1-S1: first story of the login epic
PLAN
  run "$CHECK" --sprint-id sprint-12
  [ "$status" -eq 1 ]
  [[ "$output" == *"Goals"* ]]
}

@test "plan-doc-check passes on a real phase-grouped plan (positive control)" {
  write_raw_plan sprint-13 <<'PLAN'
---
artifact_type: sprint-plan
sprint_id: "sprint-13"
---

# Sprint plan: sprint-13

## Goals

- Users can sign in with email and password.

## Selected stories

### Phase 1

- E1-S1 (3 pts): login form. Selected: sprint goal.

### Phase 2

- E1-S2 (2 pts): session cookie. Selected: depends on E1-S1.

## Notes

none
PLAN
  run "$CHECK" --sprint-id sprint-13
  [ "$status" -eq 0 ]
}

@test "plan-doc-check recognises quoted stub markers" {
  for v in '"stub"' "'stub'" 'stub   # seeded by init'; do
    write_raw_plan sprint-14 <<PLAN
---
plan_status: $v
---
## Goals

- ship login

## Selected stories

- E1-S1: first story
PLAN
    run "$CHECK" --sprint-id sprint-14
    [ "$status" -eq 1 ]
    [[ "$output" == *"stub"* ]]
  done
}

@test "plan-doc-check refuses an unreadable plan document" {
  write_plan sprint-15 '- ship login' '- E1-S1: first story'
  chmod 000 "$ART/sprint-plan/sprint-15-plan.md"
  run "$CHECK" --sprint-id sprint-15
  chmod 600 "$ART/sprint-plan/sprint-15-plan.md"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read"* ]]
}

@test "plan-doc-check refuses when its text tool fails instead of passing" {
  write_plan sprint-16 '- ship login' '- E1-S1: first story'
  mkdir -p "$TEST_TMP/badbin"
  printf '#!/bin/sh\nexit 2\n' > "$TEST_TMP/badbin/awk"
  chmod +x "$TEST_TMP/badbin/awk"
  PATH="$TEST_TMP/badbin:$PATH" run "$CHECK" --sprint-id sprint-16
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not evaluate"* ]]
}

# ---------- plan-doc-check: path resolution matches sprint-state.sh ----------

@test "plan-doc-check finds the init stub via PROJECT_PATH only, from another cwd" {
  proj="$TEST_TMP/proj-pp"
  mkdir -p "$proj/.gaia/artifacts/implementation-artifacts" "$TEST_TMP/elsewhere"
  cd "$TEST_TMP/elsewhere"
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT IMPLEMENTATION_ARTIFACTS
  export PROJECT_PATH="$proj"
  export SPRINT_STATUS_YAML="$TEST_TMP/pp-sprint-status.yaml"
  "$CANONICAL" init --sprint-id sprint-20 >/dev/null 2>&1
  [ -f "$proj/.gaia/artifacts/implementation-artifacts/sprint-plan/sprint-20-plan.md" ]
  run "$CHECK" --sprint-id sprint-20
  [ "$status" -eq 1 ]
  [[ "$output" == *"stub"* ]]
}

@test "plan-doc-check resolves CLAUDE_PROJECT_ROOT from another cwd" {
  proj="$TEST_TMP/proj-cpr"
  ART="$proj/.gaia/artifacts/implementation-artifacts"
  write_plan sprint-21 '- ship login' '- E1-S1: first story'
  mkdir -p "$TEST_TMP/elsewhere"
  cd "$TEST_TMP/elsewhere"
  unset PROJECT_ROOT PROJECT_PATH IMPLEMENTATION_ARTIFACTS
  export CLAUDE_PROJECT_ROOT="$proj"
  run "$CHECK" --sprint-id sprint-21
  [ "$status" -eq 0 ]
}

@test "plan-doc-check falls back to the legacy docs/implementation-artifacts layout" {
  proj="$TEST_TMP/proj-legacy"
  ART="$proj/docs/implementation-artifacts"
  write_plan sprint-22 '- ship login' '- E1-S1: first story'
  unset CLAUDE_PROJECT_ROOT PROJECT_PATH IMPLEMENTATION_ARTIFACTS
  export PROJECT_ROOT="$proj"
  run "$CHECK" --sprint-id sprint-22
  [ "$status" -eq 0 ]
}

@test "an explicit IMPLEMENTATION_ARTIFACTS wins over the project layout" {
  proj="$TEST_TMP/proj-explicit"
  ART="$proj/.gaia/artifacts/implementation-artifacts"
  write_plan sprint-23 '- ship login' '- E1-S1: first story'
  unset CLAUDE_PROJECT_ROOT PROJECT_PATH
  export PROJECT_ROOT="$proj"
  export IMPLEMENTATION_ARTIFACTS="$TEST_TMP/explicit-impl"
  mkdir -p "$IMPLEMENTATION_ARTIFACTS"
  run "$CHECK" --sprint-id sprint-23
  [ "$status" -eq 1 ]
  [[ "$output" == *"$TEST_TMP/explicit-impl/sprint-plan/sprint-23-plan.md"* ]]
}

# ---------- bypass documentation precision ----------

@test "SKILL.md bypass example passes the requested skill, not a fixed one" {
  run grep -F -- '--skill "{bypassed_skill}"' "$SKILL_MD"
  [ "$status" -eq 0 ]
  run grep -F -- '--skill gaia-readiness-check --reason' "$SKILL_MD"
  [ "$status" -ne 0 ]
}

@test "SKILL.md and docs page name the cases where the gates only warn or skip" {
  grep -qF 'no status: field' "$SKILL_MD"
  grep -qF 'no overrides ledger' "$SKILL_MD"
  grep -qF 'no <code>status:</code> field' "$DOC_PAGE"
}
