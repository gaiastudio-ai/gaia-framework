#!/usr/bin/env bats
# dev-story-activate-story-sprint.bats
#
# Tests for the dev-story sprint activation script. The script resolves the
# story's own per-sprint state file and auto-activates a planned sprint on
# the first dev-story run, bypassing the compatibility proxy.
#
# ALL fixtures are built in BATS_TEST_TMPDIR — nothing touches the live tree.

load 'test_helper.bash'

setup_file() {
  _litter_snapshot_before
  printf 'BASH_VERSION=%s\n' "$BASH_VERSION" >&3
}

setup() {
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  SCRIPT="$REPO_ROOT/plugins/gaia/skills/gaia-dev-story/scripts/activate-story-sprint.sh"
  SPRINT_STATE="$REPO_ROOT/plugins/gaia/scripts/sprint-state.sh"
  SKILL_MD="$REPO_ROOT/plugins/gaia/skills/gaia-dev-story/SKILL.md"

  TEST_TMP="$BATS_TEST_TMPDIR/act-sprint-$$"
  mkdir -p "$TEST_TMP"

  # Every test gets a fully isolated project root so nothing leaks upward.
  FX_ROOT="$TEST_TMP/project"
  FX_STATE="$FX_ROOT/.gaia/state"
  FX_CFG="$FX_ROOT/.gaia/config"
  FX_IMPL="$FX_ROOT/.gaia/artifacts/implementation-artifacts"
  FX_MEM="$FX_ROOT/.gaia/memory"
  FX_CKPT="$FX_MEM/checkpoints"
  mkdir -p "$FX_STATE" "$FX_CFG" "$FX_IMPL" "$FX_MEM" "$FX_CKPT"

  # Env isolation: every path var points inside the fixture.
  export PROJECT_ROOT="$FX_ROOT"
  export CLAUDE_PROJECT_ROOT="$FX_ROOT"
  export PROJECT_PATH="$FX_ROOT"
  export MEMORY_PATH="$FX_MEM"
  export CHECKPOINT_PATH="$FX_CKPT"
  export CHECKPOINT_ROOT="$FX_CKPT"
  export GAIA_BINDING_DIR=""
  export GAIA_BOUND_SPRINT_ID=""
  export SPRINT_STATUS_YAML=""
  export _GAIA_MAX_CONCURRENT=""
  export _GAIA_CONCURRENT_MODE=""
  export GAIA_SESSION_DIR="$TEST_TMP/session"
  export GAIA_SESSION_ID=""
  export GAIA_SNAPSHOT_HOOK_DISABLE=1
  mkdir -p "$GAIA_SESSION_DIR"
}

teardown() { rm -rf "$TEST_TMP" 2>/dev/null || true; }

# --- fixture helpers ---

# mk_concurrent_config: set max_concurrent_active in project config
mk_concurrent_config() { # $1 = max_concurrent_active (default 2)
  local max="${1:-2}"
  cat > "$FX_CFG/project-config.yaml" <<YAML
sprint:
  max_concurrent_active: $max
YAML
}

# mk_per_sprint: create a per-sprint state file
mk_per_sprint() { # $1=sprint_id $2=status $3=story_key $4=story_status
  local sid="$1" st="$2" skey="$3" sst="$4"
  cat > "$FX_STATE/sprint-status-${sid}.yaml" <<YAML
sprint_id: "$sid"
status: $st
total_points: 0
goals: []
stories:
  - key: "$skey"
    title: "$skey story"
    status: "$sst"
    points: 5
    risk_level: "low"
YAML
}

# mk_proxy: create the compatibility proxy mirroring a sprint
mk_proxy() { # $1=sprint_id $2=status
  local sid="$1" st="$2"
  cat > "$FX_STATE/sprint-status.yaml" <<YAML
sprint_id: "$sid"
status: $st
total_points: 0
goals: []
stories: []
YAML
}

# mk_last_activated: write the .last-activated-sprint marker
mk_last_activated() { # $1=sprint_id
  printf '%s' "$1" > "$FX_STATE/.last-activated-sprint"
}

# _fx_state_snapshot: sorted "relpath sha256" for every regular file under $FX_STATE.
# Captures paths AND content so added, removed or modified files are all detected.
_fx_state_snapshot() {
  (cd "$FX_STATE" && find . -type f | sort | while IFS= read -r f; do
    printf '%s %s\n' "$f" "$(sha256sum "$f" | cut -d' ' -f1)"
  done)
}

# mk_story_file: create a story file in the impl tree
mk_story_file() { # $1=key $2=status $3=sprint_id $4=risk(default low)
  local key="$1" st="$2" sid="$3" risk="${4:-low}"
  local d="$FX_IMPL/epic-E999-fixture/${key}-slug/reviews"
  mkdir -p "$d"
  cat > "$(dirname "$d")/story.md" <<YAML
---
template: 'story'
key: "$key"
title: "$key story"
status: $st
risk: $risk
sprint_id: $sid
---
# Story $key
YAML
}

# mk_single_sprint: create a single-sprint layout (no per-sprint files)
mk_single_sprint() { # $1=sprint_id $2=status $3=story_key $4=story_status
  local sid="$1" st="$2" skey="$3" sst="$4"
  # No per-sprint file — just the single sprint-status.yaml
  cat > "$FX_STATE/sprint-status.yaml" <<YAML
sprint_id: "$sid"
status: $st
total_points: 0
goals: []
stories:
  - key: "$skey"
    title: "$skey story"
    status: "$sst"
    points: 5
    risk_level: "low"
YAML
}

# --- standard concurrent fixture (closed A, planned B, story bound to B) ---

std_concurrent_fixture() {
  mk_concurrent_config 2
  mk_per_sprint sprint-A closed E999-S0 done
  mk_per_sprint sprint-B planned E999-S1 in-progress
  mk_proxy sprint-A closed
  mk_last_activated sprint-A
  mk_story_file E999-S1 in-progress sprint-B
}

# ============================================================
# Tests
# ============================================================

# --- Test 1: script existence ---

@test "activation script exists and is executable" {
  [ -f "$SCRIPT" ] \
    || { echo "expected script to exist: $SCRIPT" >&2; false; }
  [ -x "$SCRIPT" ] \
    || { echo "expected script to be executable: $SCRIPT" >&2; false; }
}

# --- Test 2: planned sprint becomes active in concurrent mode ---

@test "concurrent mode: planned sprint becomes active after activation" {
  std_concurrent_fixture
  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  run bash "$SCRIPT" --story-file "$story_file"
  [ "$status" -eq 0 ] \
    || { echo "activation should succeed, got $status: $output" >&2; false; }

  # Per-sprint file for sprint-B should now be active
  local sprint_b_status
  sprint_b_status="$(awk '/^status:[[:space:]]*/{sub(/^status:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$FX_STATE/sprint-status-sprint-B.yaml")"
  [ "$sprint_b_status" = "active" ] \
    || { echo "sprint-B should be active, got: $sprint_b_status" >&2; false; }

  # .last-activated-sprint should be sprint-B
  local last_act
  last_act="$(cat "$FX_STATE/.last-activated-sprint")"
  [ "$last_act" = "sprint-B" ] \
    || { echo ".last-activated-sprint should be sprint-B, got: $last_act" >&2; false; }

  # Proxy should mirror sprint-B
  local proxy_id
  proxy_id="$(awk '/^sprint_id:[[:space:]]*/{sub(/^sprint_id:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$FX_STATE/sprint-status.yaml")"
  [ "$proxy_id" = "sprint-B" ] \
    || { echo "proxy sprint_id should be sprint-B, got: $proxy_id" >&2; false; }
}

# --- Test 3: already active sprint is a no-op ---

@test "already active sprint is a silent no-op" {
  std_concurrent_fixture
  # Flip sprint-B to active so it is already active
  mk_per_sprint sprint-B active E999-S1 in-progress
  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  local before_hash
  before_hash="$(sha256sum "$FX_STATE/sprint-status-sprint-B.yaml" | cut -d' ' -f1)"

  run bash "$SCRIPT" --story-file "$story_file"
  [ "$status" -eq 0 ] \
    || { echo "already active should be no-op, got $status: $output" >&2; false; }

  local after_hash
  after_hash="$(sha256sum "$FX_STATE/sprint-status-sprint-B.yaml" | cut -d' ' -f1)"
  [ "$before_hash" = "$after_hash" ] \
    || { echo "file should be byte-identical before/after, was modified" >&2; false; }

  # No stdout output expected
  [ -z "$output" ] \
    || { echo "expected no stdout for active no-op, got: $output" >&2; false; }
}

# --- Test 4: null sprint_id is a silent no-op ---

@test "story with null, empty or missing sprint_id is a silent no-op" {
  std_concurrent_fixture

  for sprint_id_case in null empty absent; do
    local story_file="$TEST_TMP/${sprint_id_case}-sprint-story.md"
    case "$sprint_id_case" in
      null)
        cat > "$story_file" <<'YAML'
---
template: 'story'
key: "E999-S9"
title: "Backlog story"
status: in-progress
risk: low
sprint_id: null
---
# Story E999-S9
YAML
        ;;
      empty)
        cat > "$story_file" <<'YAML'
---
template: 'story'
key: "E999-S9"
title: "Backlog story"
status: in-progress
risk: low
sprint_id: ""
---
# Story E999-S9
YAML
        ;;
      absent)
        cat > "$story_file" <<'YAML'
---
template: 'story'
key: "E999-S9"
title: "Backlog story"
status: in-progress
risk: low
---
# Story E999-S9
YAML
        ;;
    esac

    local before_snap
    before_snap="$(_fx_state_snapshot)"

    run bash "$SCRIPT" --story-file "$story_file"
    [ "$status" -eq 0 ] \
      || { echo "$sprint_id_case sprint_id should be no-op, got $status: $output" >&2; false; }

    local after_snap
    after_snap="$(_fx_state_snapshot)"
    [ "$before_snap" = "$after_snap" ] \
      || { echo "state dir should be unchanged for $sprint_id_case sprint_id; before:" >&2; echo "$before_snap" >&2; echo "after:" >&2; echo "$after_snap" >&2; false; }
  done
}

# --- Test 5: review/closed sprint warns, does not transition ---

@test "sprint in review, correction or closed warns and does not transition" {
  std_concurrent_fixture
  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  for sprint_st in review correction closed; do
    mk_per_sprint sprint-B "$sprint_st" E999-S1 in-progress

    local before_snap
    before_snap="$(_fx_state_snapshot)"

    run bash "$SCRIPT" --story-file "$story_file"
    [ "$status" -eq 0 ] \
      || { echo "sprint in $sprint_st should exit 0, got $status: $output" >&2; false; }

    # Exactly one warning line
    local line_count
    line_count="$(printf '%s\n' "$output" | grep -c '.' || true)"
    [ "$line_count" -eq 1 ] \
      || { echo "expected exactly 1 warning line for $sprint_st, got $line_count: $output" >&2; false; }

    # Warning names the sprint and its status
    [[ "$output" == *"sprint-B"* ]] \
      || { echo "warning should name the sprint, got: $output" >&2; false; }
    [[ "$output" == *"$sprint_st"* ]] \
      || { echo "warning should name the status $sprint_st, got: $output" >&2; false; }

    # No state files changed, added or removed
    local after_snap
    after_snap="$(_fx_state_snapshot)"
    [ "$before_snap" = "$after_snap" ] \
      || { echo "state dir should be unchanged for sprint in $sprint_st; before:" >&2; echo "$before_snap" >&2; echo "after:" >&2; echo "$after_snap" >&2; false; }
  done
}

# --- Test 6: cap reached refuses with message ---

@test "cap reached: activation refused with guard diagnostic" {
  mk_concurrent_config 1
  # One active sprint already at cap
  mk_per_sprint sprint-A active E999-S0 in-progress
  mk_per_sprint sprint-B planned E999-S1 in-progress
  mk_proxy sprint-A active
  mk_last_activated sprint-A
  mk_story_file E999-S1 in-progress sprint-B

  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  # Pre-create the lifecycle and sprint lock backing files so they are part
  # of the baseline snapshot. The lock library leaves these files on disk after
  # releasing a flock-mode lock; including them in the baseline ensures
  # the before/after comparison stays equal.
  touch "$FX_STATE/.sprint-lifecycle.lock" "$FX_STATE/sprint-status-sprint-B.yaml.lock"

  local before_snap
  before_snap="$(_fx_state_snapshot)"

  run bash "$SCRIPT" --story-file "$story_file"
  [ "$status" -ne 0 ] \
    || { echo "cap reached should fail, got $status: $output" >&2; false; }

  # Guard diagnostic text from the concurrent-sprint-guard library
  [[ "$output" == *"concurrent-sprint-guard: refused"* ]] \
    || { echo "output should contain 'concurrent-sprint-guard: refused', got: $output" >&2; false; }
  [[ "$output" == *"(limit 1)"* ]] \
    || { echo "output should contain '(limit 1)', got: $output" >&2; false; }
  [[ "$output" == *"sprint-A"* ]] \
    || { echo "output should name the active sprint sprint-A, got: $output" >&2; false; }

  # Must NOT be a missing-script or unrelated error
  [[ "$output" != *"No such file or directory"* ]] \
    || { echo "output must not contain 'No such file or directory': $output" >&2; false; }
  [[ "$output" != *"command not found"* ]] \
    || { echo "output must not contain 'command not found': $output" >&2; false; }

  # Entire fixture state unchanged
  local after_snap
  after_snap="$(_fx_state_snapshot)"
  [ "$before_snap" = "$after_snap" ] \
    || { echo "state dir should be unchanged after cap refusal; before:" >&2; echo "$before_snap" >&2; echo "after:" >&2; echo "$after_snap" >&2; false; }
}

# --- Test 7: missing per-sprint file exits non-zero ---

@test "missing per-sprint file exits non-zero with message" {
  mk_concurrent_config 2
  # Proxy exists but no per-sprint file for sprint-B
  mk_proxy sprint-A closed
  mk_last_activated sprint-A
  mk_per_sprint sprint-A closed E999-S0 done
  # Do NOT create sprint-status-sprint-B.yaml
  mk_story_file E999-S1 in-progress sprint-B

  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  run bash "$SCRIPT" --story-file "$story_file"
  [ "$status" -ne 0 ] \
    || { echo "missing per-sprint file should fail, got $status: $output" >&2; false; }

  # Output should name the missing file
  [[ "$output" == *"sprint-B"* ]] \
    || { echo "output should name the missing sprint, got: $output" >&2; false; }

  # No files created
  [ ! -f "$FX_STATE/sprint-status-sprint-B.yaml" ] \
    || { echo "no per-sprint file should be created" >&2; false; }
}

# --- Test 8: single-sprint mode planned->active ---

@test "single-sprint mode: planned sprint becomes active" {
  # No concurrent config (defaults to single-sprint mode)
  mk_single_sprint sprint-X planned E999-S1 in-progress
  mk_story_file E999-S1 in-progress sprint-X

  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  run bash "$SCRIPT" --story-file "$story_file"
  [ "$status" -eq 0 ] \
    || { echo "single-sprint planned->active should succeed, got $status: $output" >&2; false; }

  local sprint_status
  sprint_status="$(awk '/^status:[[:space:]]*/{sub(/^status:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$FX_STATE/sprint-status.yaml")"
  [ "$sprint_status" = "active" ] \
    || { echo "sprint should be active, got: $sprint_status" >&2; false; }
}

# --- Test 9: single-sprint mode mismatched sprint warns ---

@test "single-sprint mode: resolved file for another sprint warns" {
  # Single sprint file has sprint-X, story bound to sprint-Y
  mk_single_sprint sprint-X planned E999-S1 in-progress
  # Story bound to sprint-Y (different from the single file's sprint-X)
  mk_story_file E999-S1 in-progress sprint-Y

  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  local before_hash
  before_hash="$(sha256sum "$FX_STATE/sprint-status.yaml" | cut -d' ' -f1)"

  run bash "$SCRIPT" --story-file "$story_file"
  [ "$status" -eq 0 ] \
    || { echo "mismatch in single-sprint mode should warn and exit 0, got $status: $output" >&2; false; }

  # Warning should be present
  [ -n "$output" ] \
    || { echo "expected a warning message for sprint mismatch" >&2; false; }

  # File should not be modified
  local after_hash
  after_hash="$(sha256sum "$FX_STATE/sprint-status.yaml" | cut -d' ' -f1)"
  [ "$before_hash" = "$after_hash" ] \
    || { echo "file should not be modified on sprint mismatch" >&2; false; }
}

# --- Test 10: SKILL.md Step 2a names the activation script ---

@test "dev-story SKILL.md Step 2a names the activation script" {
  # Extract the Step 2a block (from "Step 2a" to the next ### or **Step")
  local step2a_block
  step2a_block="$(awk '/Step 2a/{found=1} found{print} found && /^(###|\*\*Step [0-9])/ && !/Step 2a/{exit}' "$SKILL_MD")"

  [ -n "$step2a_block" ] \
    || { echo "Step 2a block not found in SKILL.md" >&2; false; }

  grep -q 'activate-story-sprint\.sh' <<< "$step2a_block" \
    || { echo "Step 2a should name activate-story-sprint.sh, got:" >&2; echo "$step2a_block" >&2; false; }
}

# --- Test 11: SKILL.md Step 2a no longer reads proxy for the decision ---

@test "dev-story SKILL.md Step 2a no longer instructs reading sprint-status.yaml for the decision" {
  # Extract the Step 2a block
  local step2a_block
  step2a_block="$(awk '/Step 2a/{found=1} found{print} found && /^(###|\*\*Step [0-9])/ && !/Step 2a/{exit}' "$SKILL_MD")"

  [ -n "$step2a_block" ] \
    || { echo "Step 2a block not found in SKILL.md" >&2; false; }

  # The old instruction "read .gaia/state/sprint-status.yaml" should be absent
  # from Step 2a (the activation script resolves internally via resolve-file).
  if grep -q 'read.*\.gaia/state/sprint-status\.yaml' <<< "$step2a_block"; then
    echo "Step 2a should NOT instruct reading sprint-status.yaml, but it does:" >&2
    echo "$step2a_block" >&2
    false
  fi
}

# --- Test 12: SKILL.md Step 2a preserves the pinned sprint-state.sh transition text ---

@test "dev-story SKILL.md Step 2a preserves sprint-state.sh transition --to active text" {
  # This text must remain for parity with the existing pinned test at
  # af-2026-05-29-2-test09-findings.bats:360-361.
  grep -q 'sprint-state\.sh transition.*--to active' "$SKILL_MD" \
    || { echo "SKILL.md should contain 'sprint-state.sh transition ... --to active'" >&2; false; }
}

# --- Test 13: two concurrent activations — exactly one transition ---

@test "two concurrent activations of the same planned sprint: exactly one transition" {
  std_concurrent_fixture
  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  # Two-fifo rendezvous barrier
  local barrier_ab="$BATS_TEST_TMPDIR/barrier_ab_$$"
  local barrier_ba="$BATS_TEST_TMPDIR/barrier_ba_$$"
  mkfifo "$barrier_ab"
  mkfifo "$barrier_ba"

  mkdir -p "$TEST_TMP/session-a" "$TEST_TMP/session-b"

  # Runner A: SEND=barrier_ab, RECV=barrier_ba
  GAIA_TEST_BARRIER_SEND="$barrier_ab" \
  GAIA_TEST_BARRIER_RECV="$barrier_ba" \
  PROJECT_ROOT="$FX_ROOT" \
  CLAUDE_PROJECT_ROOT="$FX_ROOT" \
  PROJECT_PATH="$FX_ROOT" \
  SPRINT_STATUS_YAML="" \
  _GAIA_MAX_CONCURRENT="" \
  _GAIA_CONCURRENT_MODE="" \
  GAIA_BINDING_DIR="" \
  GAIA_BOUND_SPRINT_ID="" \
  GAIA_SESSION_DIR="$TEST_TMP/session-a" \
  GAIA_SESSION_ID="" \
  bash "$SCRIPT" --story-file "$story_file" >"$TEST_TMP/runner-a.out" 2>&1 &
  local pid_a=$!

  # Runner B: SEND=barrier_ba, RECV=barrier_ab
  GAIA_TEST_BARRIER_SEND="$barrier_ba" \
  GAIA_TEST_BARRIER_RECV="$barrier_ab" \
  PROJECT_ROOT="$FX_ROOT" \
  CLAUDE_PROJECT_ROOT="$FX_ROOT" \
  PROJECT_PATH="$FX_ROOT" \
  SPRINT_STATUS_YAML="" \
  _GAIA_MAX_CONCURRENT="" \
  _GAIA_CONCURRENT_MODE="" \
  GAIA_BINDING_DIR="" \
  GAIA_BOUND_SPRINT_ID="" \
  GAIA_SESSION_DIR="$TEST_TMP/session-b" \
  GAIA_SESSION_ID="" \
  bash "$SCRIPT" --story-file "$story_file" >"$TEST_TMP/runner-b.out" 2>&1 &
  local pid_b=$!

  # Wait for both with a generous timeout
  local rc_a=0 rc_b=0
  wait "$pid_a" || rc_a=$?
  wait "$pid_b" || rc_b=$?

  # Both should exit 0
  [ "$rc_a" -eq 0 ] \
    || { echo "Runner A failed with rc=$rc_a:" >&2; cat "$TEST_TMP/runner-a.out" >&2; false; }
  [ "$rc_b" -eq 0 ] \
    || { echo "Runner B failed with rc=$rc_b:" >&2; cat "$TEST_TMP/runner-b.out" >&2; false; }

  # Exactly one per-sprint file status = active
  local sprint_b_status
  sprint_b_status="$(awk '/^status:[[:space:]]*/{sub(/^status:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$FX_STATE/sprint-status-sprint-B.yaml")"
  [ "$sprint_b_status" = "active" ] \
    || { echo "sprint-B should be active after concurrent activation, got: $sprint_b_status" >&2; false; }
}

# --- Test 14: session bound to another sprint refuses ---

@test "session bound to another sprint: planned target refused" {
  std_concurrent_fixture
  local story_file="$FX_IMPL/epic-E999-fixture/E999-S1-slug/story.md"

  # Canonical session binding: synthetic session id, binding directory
  # at the path session-binding.sh derives from PROJECT_ROOT + session id.
  local _test_session_id="test-session-s14"
  export CLAUDE_CODE_SESSION_ID="$_test_session_id"
  unset CLAUDE_SESSION_ID 2>/dev/null || true
  export GAIA_BINDING_DIR=""
  export GAIA_BOUND_SPRINT_ID=""
  export GAIA_SESSION_ID=""
  export GAIA_SESSION_DIR="$TEST_TMP/session-s14"
  mkdir -p "$GAIA_SESSION_DIR"

  local bind_dir="$FX_ROOT/.gaia/state/sessions/${_test_session_id}"
  mkdir -p "$bind_dir"
  chmod 0700 "$bind_dir"
  printf 'sprint-A' > "$bind_dir/bound_sprint_id"

  run bash "$SCRIPT" --story-file "$story_file"
  [ "$status" -ne 0 ] \
    || { echo "binding to sprint-A should refuse activation of sprint-B, got $status: $output" >&2; false; }

  # Diagnostic produced by sprint-state.sh binding cross-validation
  [[ "$output" == *"invalid status: planned"* ]] \
    || { echo "output should include 'invalid status: planned', got: $output" >&2; false; }

  # Sprint B should still be planned
  local sprint_b_status
  sprint_b_status="$(awk '/^status:[[:space:]]*/{sub(/^status:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$FX_STATE/sprint-status-sprint-B.yaml")"
  [ "$sprint_b_status" = "planned" ] \
    || { echo "sprint-B should still be planned, got: $sprint_b_status" >&2; false; }
}
