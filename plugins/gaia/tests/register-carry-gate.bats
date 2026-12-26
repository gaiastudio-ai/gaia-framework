#!/usr/bin/env bats
# register-carry-gate.bats -- the carry-gate subcommand of register-write.sh.
#
# An operator can turn a selected gate of an open round into a carry from an
# earlier round, with a rationale, without abandoning the round.  The gate
# moves from selected_gates to carried_gates under the register lock.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

# Run IDs and story key built at load time so every invocation is unique.
_TS="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_A="round-${_TS}-$$01"
RUN_B="round-${_TS}-$$02"
RUN_C="round-${_TS}-$$03"
RUN_D="round-${_TS}-$$04"
RUN_E="round-${_TS}-$$05"
SKEY="CG-$$"

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/review-common/register-write.sh"
  [ -f "$SCRIPT" ] || fail "register-write.sh not found at $SCRIPT"
  REPORT_PATH="$SCRIPTS_DIR/resolve-review-report-path.sh"
  LOCK_HELPER="$SCRIPTS_DIR/lib/acquire-lock.sh"
  export IMPLEMENTATION_ARTIFACTS="$TEST_TMP"
  export PROJECT_ROOT="$TEST_TMP/project"
  mkdir -p "$PROJECT_ROOT"
  REPO="$TEST_TMP/repo"
  mkdir -p "$REPO"
  git -C "$REPO" init -q
  git -C "$REPO" config user.email "test@example.com"
  git -C "$REPO" config user.name "Test"
  printf 'init\n' > "$REPO/README.md"
  git -C "$REPO" add README.md
  git -C "$REPO" commit -q -m init
  local story_dir="$IMPLEMENTATION_ARTIFACTS/epic-cg/stories"
  local slug
  slug="$(printf '%s' "$SKEY" | tr '[:upper:]' '[:lower:]')"
  _write_story "$story_dir/${SKEY}-${slug}-fixture.md"
}

teardown() {
  # Reap any background lock holder left by a failed test.
  if [ -n "${_LOCK_PID:-}" ] && kill -0 "$_LOCK_PID" 2>/dev/null; then
    kill "$_LOCK_PID" 2>/dev/null; wait "$_LOCK_PID" 2>/dev/null || true
  fi
  common_teardown
}

# ---- helpers ----

_write_story() {
  mkdir -p "$(dirname "$1")"
  local k="$SKEY"
  cat > "$1" <<STORY
---
template: 'story'
key: "${k}"
title: "Carry Gate Fixture"
status: review
epic: "CG"
---
# Story: Carry Gate Fixture

## Acceptance Criteria

- [ ] The system does something.

## Review Gate

| Review | Status | Report |
|--------|--------|--------|
| Code Review | UNVERIFIED | --- |

## Findings

| # | Type | Severity | Finding | Suggested Action |
|---|------|----------|---------|-----------------|
STORY
}

_reg() {
  "$REPORT_PATH" --key "$SKEY" --type findings-register
}

# Print the actual status in an exit-code assertion failure.
_assert_rc() {
  local expected="$1"
  if [ "$status" -ne "$expected" ]; then
    echo "expected exit $expected, got $status: $output"
    return 1
  fi
}

# Start a round with two selected gates (code-review and test-automate).
_start_round_2() {
  "$SCRIPT" record-round --story "$SKEY" --run-id "$1" --repo "$REPO" \
    --gate "code-review=initial" --gate "test-automate=initial"
}

# Start a round with one selected gate (code-review only).
_start_round_1() {
  "$SCRIPT" record-round --story "$SKEY" --run-id "$1" --repo "$REPO" \
    --gate "code-review=initial"
}

# Record a completed gate run and report for a named gate.
_pass_gate() {
  local rid="$1" gate="$2" verdict="${3:-PASSED}"
  local rep="$TEST_TMP/report-${rid}-${gate}.md"
  printf 'report for %s gate %s\nVerdict: %s\n' "$rid" "$gate" "$verdict" > "$rep"
  "$SCRIPT" record-run --story "$SKEY" --run-id "$rid" --gate "$gate" --outcome completed
  "$SCRIPT" record-round-report --story "$SKEY" --run-id "$rid" --gate "$gate" \
    --report "$rep" --verdict "$verdict"
}

_complete() {
  "$SCRIPT" complete-round --story "$SKEY" --run-id "$1" --repo "$REPO" --verdict "${2:-PASSED}"
}

_reg_bytes() {
  cat "$(_reg)"
}

# Read a yq expression from a register with the run-id passed via env.
# The caller sets _RG_RID in the environment before calling, and the
# yq program is always single-quoted (no shell splicing).
# Fails the test when the result is empty or null.
# Usage: export _RG_RID="$some_run_id"
#        val="$(_yq_env '<single-quoted yq program using strenv(_RG_RID)>' "$file")"
_yq_env() {
  local _ye_val
  _ye_val="$(yq "$1" "$2")" || { echo "FAIL: yq read failed: $1" >&2; return 1; }
  [ -n "$_ye_val" ] && [ "$_ye_val" != "null" ] || { echo "FAIL: empty yq result: $1" >&2; return 1; }
  printf '%s' "$_ye_val"
}

# ---- success tests ----

@test "carry-gate turns a selected gate into a carry with source and rationale" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "same commit, report still applies"
  _assert_rc 0
  local reg
  reg="$(_reg)"
  # test-automate removed from selected
  export _RG_RID="$RUN_B"
  local sel_count
  sel_count="$(_yq_env '[(.rounds[] | select(.run_id == strenv(_RG_RID))).selected_gates[] | select(.gate == "test-automate")] | length' "$reg")"
  [ "$sel_count" = "0" ] || { echo "selected count: $sel_count"; return 1; }
  # test-automate present in carried
  local car_gate car_from car_rat
  car_gate="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).carried_gates[0].gate' "$reg")"
  car_from="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).carried_gates[0].from_run' "$reg")"
  car_rat="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).carried_gates[0].applicability_rationale' "$reg")"
  [ "$car_gate" = "test-automate" ] || { echo "gate: $car_gate"; return 1; }
  [ "$car_from" = "$RUN_A" ] || { echo "from: $car_from"; return 1; }
  [ "$car_rat" = "same commit, report still applies" ] || { echo "rat: $car_rat"; return 1; }
  # code-review still selected
  local remaining
  remaining="$(_yq_env '[(.rounds[] | select(.run_id == strenv(_RG_RID))).selected_gates[]] | length' "$reg")"
  unset _RG_RID
  [ "$remaining" = "1" ] || { echo "remaining: $remaining"; return 1; }
}

@test "carry-gate result matches a record-round carry (whole round, round-info, gate-status)" {
  # Register A: round with carry via record-round --carry.
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=initial" --carry "test-automate=$RUN_A:same commit"
  local reg_a
  reg_a="$(_reg)"
  # Extract round B as JSON, replace run-specific ids with placeholders.
  local a_round a_gs_out a_ri_out
  export _RG_RID="$RUN_B"
  local a_sha a_rv a_av
  a_sha="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).commit_sha' "$reg_a")"
  a_rv="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).requirement_version' "$reg_a")"
  a_av="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).accepted_version' "$reg_a")"
  a_round="$(yq -o=json '(.rounds[] | select(.run_id == strenv(_RG_RID)))' "$reg_a")"
  unset _RG_RID
  [ -n "$a_round" ] || { echo "a_round is empty"; return 1; }
  a_round="$(printf '%s' "$a_round" | sed "s/$RUN_B/ROUND_X/g; s/$RUN_A/SOURCE/g; s/$a_sha/SHA/g; s/$a_rv/VER/g; s/$a_av/VER/g")"
  a_gs_out="$("$SCRIPT" gate-status --story "$SKEY" --run-id "$RUN_B" --gate test-automate)"
  # Filter out run_id, commit_sha, version and ordinal lines (they differ between registers).
  a_ri_out="$("$SCRIPT" round-info --story "$SKEY" --run-id "$RUN_B" | grep -v '^run_id \|^commit_sha \|^accepted_version \|^current_version \|^round_ordinal ' | sed "s/$RUN_A/SOURCE/g")"

  # Register B: start fresh, then use carry-gate.
  rm -rf "$IMPLEMENTATION_ARTIFACTS/epic-cg"
  local slug
  slug="$(printf '%s' "$SKEY" | tr '[:upper:]' '[:lower:]')"
  _write_story "$IMPLEMENTATION_ARTIFACTS/epic-cg/stories/${SKEY}-${slug}-fixture.md"
  _start_round_2 "$RUN_C"
  _pass_gate "$RUN_C" code-review
  _pass_gate "$RUN_C" test-automate
  _complete "$RUN_C"
  _start_round_2 "$RUN_D"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_D" --gate test-automate \
    --from-run "$RUN_C" --rationale "same commit"
  local reg_b
  reg_b="$(_reg)"
  local b_round b_gs_out b_ri_out
  export _RG_RID="$RUN_D"
  local b_sha b_rv b_av
  b_sha="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).commit_sha' "$reg_b")"
  b_rv="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).requirement_version' "$reg_b")"
  b_av="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).accepted_version' "$reg_b")"
  b_round="$(yq -o=json '(.rounds[] | select(.run_id == strenv(_RG_RID)))' "$reg_b")"
  unset _RG_RID
  [ -n "$b_round" ] || { echo "b_round is empty"; return 1; }
  b_round="$(printf '%s' "$b_round" | sed "s/$RUN_D/ROUND_X/g; s/$RUN_C/SOURCE/g; s/$b_sha/SHA/g; s/$b_rv/VER/g; s/$b_av/VER/g")"
  b_gs_out="$("$SCRIPT" gate-status --story "$SKEY" --run-id "$RUN_D" --gate test-automate)"
  b_ri_out="$("$SCRIPT" round-info --story "$SKEY" --run-id "$RUN_D" | grep -v '^run_id \|^commit_sha \|^accepted_version \|^current_version \|^round_ordinal ' | sed "s/$RUN_C/SOURCE/g")"

  # Compare the whole round (with ids replaced), gate-status and round-info.
  [ "$a_round" = "$b_round" ] || { printf 'round mismatch:\n--- record-round --carry:\n%s\n--- carry-gate:\n%s\n' "$a_round" "$b_round"; return 1; }
  [ "$a_gs_out" = "$b_gs_out" ] || { echo "gate-status mismatch: $a_gs_out vs $b_gs_out"; return 1; }
  [ "$a_ri_out" = "$b_ri_out" ] || { echo "round-info mismatch"; return 1; }
  # Verify from_run points to the right source in each register.
  local a_from b_from
  export _RG_RID="$RUN_B"
  a_from="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).carried_gates[0].from_run' "$reg_a")"
  unset _RG_RID
  export _RG_RID="$RUN_D"
  b_from="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).carried_gates[0].from_run' "$reg_b")"
  unset _RG_RID
  [ "$a_from" = "$RUN_A" ] || { echo "a from_run: $a_from"; return 1; }
  [ "$b_from" = "$RUN_C" ] || { echo "b from_run: $b_from"; return 1; }
}

@test "complete-round succeeds after carry-gate when the source report is intact" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "same commit"
  _pass_gate "$RUN_B" code-review
  run _complete "$RUN_B"
  _assert_rc 0
}

@test "complete-round refuses after carry-gate when the source report was edited" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "same commit"
  _pass_gate "$RUN_B" code-review
  # Tamper with the source report on disk.
  local src_report
  export _RG_RID="$RUN_A"
  src_report="$(yq '(.rounds[] | select(.run_id == strenv(_RG_RID))).selected_gates[] | select(.gate == "test-automate") | .report_path' "$(_reg)")"
  unset _RG_RID
  printf 'tampered content\n' >> "$src_report"
  run _complete "$RUN_B"
  _assert_rc 1
  [[ "$output" == *"SHA mismatch"* ]] || { echo "expected SHA mismatch: $output"; return 1; }
}

@test "source round that itself carries the gate from an earlier round with a report" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  # Round B: carry test-automate from A.
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=rework" --carry "test-automate=$RUN_A:unchanged"
  _pass_gate "$RUN_B" code-review
  _complete "$RUN_B"
  # Round C: carry-gate test-automate from B (chain: C -> B -> A).
  _start_round_2 "$RUN_C"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_C" --gate test-automate \
    --from-run "$RUN_B" --rationale "still applies through chain"
  _assert_rc 0
}

@test "rationale with special characters is stored verbatim" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local special='quotes "here", colon: ok, backslash \\ dollar $HOME .gate == strenv(x)'
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "$special"
  _assert_rc 0
  local stored
  export _RG_RID="$RUN_B"
  stored="$(_yq_env '(.rounds[] | select(.run_id == strenv(_RG_RID))).carried_gates[0].applicability_rationale' "$(_reg)")"
  unset _RG_RID
  [ "$stored" = "$special" ] || { printf 'stored: %s\nexpected: %s\n' "$stored" "$special"; return 1; }
}

@test "carry-gate waits for the register lock" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"

  local reg_path lock_path held_marker
  reg_path="$(_reg)"
  lock_path="${reg_path}.lock"
  held_marker="$TEST_TMP/lock-held"
  local released_marker="$TEST_TMP/lock-released"

  # Background process: acquire the register lock, hold it for about 2 seconds,
  # then release. Works with both flock and the ln-fallback.
  (
    # shellcheck source=../scripts/lib/acquire-lock.sh
    . "$LOCK_HELPER"
    acquire_lock "$lock_path" 15 8
    printf 'held\n' > "$held_marker"
    sleep 2
    release_lock 8
    printf 'released\n' > "$released_marker"
  ) &
  _LOCK_PID=$!

  # Wait until the background holder has acquired the lock (up to 5 seconds).
  local waited=0
  while [ ! -f "$held_marker" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  [ -f "$held_marker" ] || { echo "lock holder never acquired"; kill "$_LOCK_PID" 2>/dev/null; return 1; }

  # carry-gate should block on the lock and succeed only after the holder releases.
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "waited for lock"
  _assert_rc 0

  # The released marker must exist by the time carry-gate returns.
  [ -f "$released_marker" ] || { echo "carry-gate returned before lock was released"; return 1; }

  wait "$_LOCK_PID" 2>/dev/null || true
  _LOCK_PID=""
}

# ---- refusal tests ----

@test "refused: carry cycle" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=rework" --carry "test-automate=$RUN_A:unchanged"
  _pass_gate "$RUN_B" code-review
  _complete "$RUN_B"
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_C" --repo "$REPO" \
    --gate "code-review=rework" --carry "test-automate=$RUN_B:unchanged"
  _pass_gate "$RUN_C" code-review
  _complete "$RUN_C"
  _start_round_2 "$RUN_D"
  # Forge a cycle: patch round A so test-automate is carried from C instead of
  # selected. This creates the chain D -> C -> B -> A -> C (cycle).
  local reg
  reg="$(_reg)"
  export _PATCH_RID="$RUN_A" _PATCH_GATE="test-automate" _PATCH_FROM="$RUN_C"
  yq -i '
    del((.rounds[] | select(.run_id == strenv(_PATCH_RID))).selected_gates[] | select(.gate == strenv(_PATCH_GATE))) |
    (.rounds[] | select(.run_id == strenv(_PATCH_RID))).carried_gates += [{"gate": strenv(_PATCH_GATE), "from_run": strenv(_PATCH_FROM), "applicability_rationale": "forged"}]
  ' "$reg"
  unset _PATCH_RID _PATCH_GATE _PATCH_FROM
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_D" --gate test-automate \
    --from-run "$RUN_C" --rationale "cycle test"
  _assert_rc 1
  [[ "$output" == *"does not resolve to a recorded report"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused: chain ends without a report" {
  # Round A: select test-automate but do NOT record a report for it.
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  # Round B: carry test-automate from A (A has no report for it).
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=rework" --carry "test-automate=$RUN_A:assumed ok"
  _start_round_2 "$RUN_C"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_C" --gate test-automate \
    --from-run "$RUN_B" --rationale "chain test"
  _assert_rc 1
  [[ "$output" == *"does not resolve to a recorded report"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when round is not open" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  _pass_gate "$RUN_B" code-review
  _pass_gate "$RUN_B" test-automate
  _complete "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"not open"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when round is abandoned" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" abandon-round --story "$SKEY" --run-id "$RUN_B" --reason "stopped"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"not open"* ]] || { echo "unexpected msg: $output"; return 1; }
  [[ "$output" == *"abandoned"* ]] || { echo "expected abandoned in msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when rationale is empty, whitespace-only or multi-line" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A"
  _assert_rc 1
  [[ "$output" == *"rationale"* ]] || { echo "empty: unexpected msg: $output"; return 1; }
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "   "
  _assert_rc 1
  [[ "$output" == *"rationale"* ]] || { echo "whitespace: unexpected msg: $output"; return 1; }
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale $'line one\nline two'
  _assert_rc 1
  [[ "$output" == *"rationale"* ]] || { echo "multi-line: unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when source round is unknown" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_C" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"source round"*"not found"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when source round is abandoned" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  "$SCRIPT" abandon-round --story "$SKEY" --run-id "$RUN_A" --reason "bad evidence"
  _start_round_2 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"abandoned"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when source chain passes through an abandoned round" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=rework" --carry "test-automate=$RUN_A:unchanged"
  _pass_gate "$RUN_B" code-review
  _complete "$RUN_B"
  "$SCRIPT" abandon-round --story "$SKEY" --run-id "$RUN_A" --reason "bad evidence"
  _start_round_2 "$RUN_C"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_C" --gate test-automate \
    --from-run "$RUN_B" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"abandoned"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when gate already has a report recorded in this round" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  _pass_gate "$RUN_B" test-automate
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"already has a report"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when gate is the last selected gate" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_1 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate code-review \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"no selected gate"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when gate already has a gate run recorded in this round" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" record-run --story "$SKEY" --run-id "$RUN_B" --gate test-automate --outcome completed
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"gate run recorded"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when gate already has an errored gate run recorded in this round" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" record-run --story "$SKEY" --run-id "$RUN_B" --gate test-automate --outcome errored
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"gate run recorded"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when source round has no report for the gate" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  # test-automate selected but no report recorded for it.
  _start_round_2 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"does not resolve"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when gate is neither selected nor carried in the round" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  # security-review is not in the round at all.
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate security-review \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"not found in selected gates"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when gate name is invalid" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate not-a-real-gate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"unknown gate"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "cross-round reuse guard still refuses an identical report without a carry" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local orig_report
  export _RG_RID="$RUN_A"
  orig_report="$(yq '(.rounds[] | select(.run_id == strenv(_RG_RID))).selected_gates[] | select(.gate == "test-automate") | .report_path' "$(_reg)")"
  unset _RG_RID
  run "$SCRIPT" record-round-report --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --report "$orig_report" --verdict PASSED
  _assert_rc 1
  [[ "$output" == *"already recorded on another round"* ]] || { echo "unexpected msg: $output"; return 1; }
}

@test "duplicate gate entries from record-round: both removed when another gate remains" {
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_A" --repo "$REPO" \
    --gate "code-review=reason-a" --gate "code-review=reason-b" --gate "test-automate=initial"
  local cr_count
  export _RG_RID="$RUN_A"
  cr_count="$(_yq_env '[(.rounds[] | select(.run_id == strenv(_RG_RID))).selected_gates[] | select(.gate == "code-review")] | length' "$(_reg)")"
  unset _RG_RID
  [ "$cr_count" = "2" ] || { echo "expected 2 code-review entries, got $cr_count"; return 1; }
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=reason-a" --gate "code-review=reason-b" --gate "test-automate=initial"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate code-review \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 0
  local reg
  reg="$(_reg)"
  export _RG_RID="$RUN_B"
  local remaining_cr
  remaining_cr="$(_yq_env '[(.rounds[] | select(.run_id == strenv(_RG_RID))).selected_gates[] | select(.gate == "code-review")] | length' "$reg")"
  [ "$remaining_cr" = "0" ] || { echo "code-review entries remaining: $remaining_cr"; return 1; }
  local remaining_ta
  remaining_ta="$(_yq_env '[(.rounds[] | select(.run_id == strenv(_RG_RID))).selected_gates[] | select(.gate == "test-automate")] | length' "$reg")"
  [ "$remaining_ta" = "1" ] || { echo "test-automate remaining: $remaining_ta"; return 1; }
  local carried
  carried="$(_yq_env '[(.rounds[] | select(.run_id == strenv(_RG_RID))).carried_gates[] | select(.gate == "code-review")] | length' "$reg")"
  unset _RG_RID
  [ "$carried" = "1" ] || { echo "carried count: $carried"; return 1; }
}

@test "duplicate gate entries: refused when it is the only gate name" {
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_A" --repo "$REPO" \
    --gate "code-review=reason-a" --gate "code-review=reason-b"
  _pass_gate "$RUN_A" code-review
  _complete "$RUN_A"
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=reason-a" --gate "code-review=reason-b"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate code-review \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"no selected gate"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "same call twice is idempotent and register is byte-identical" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "same commit"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "same commit"
  _assert_rc 0
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on idempotent call"; return 1; }
}

@test "conflicting source is refused and register is unchanged" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  _pass_gate "$RUN_B" code-review
  _pass_gate "$RUN_B" test-automate
  _complete "$RUN_B"
  _start_round_2 "$RUN_C"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_C" --gate test-automate \
    --from-run "$RUN_A" --rationale "same commit"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_C" --gate test-automate \
    --from-run "$RUN_B" --rationale "same commit"
  _assert_rc 1
  [[ "$output" == *"different source or rationale"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "conflicting rationale is refused" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "reason one"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "reason two"
  _assert_rc 1
  [[ "$output" == *"different source or rationale"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "refused when --from-run equals --run-id" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local before
  before="$(_reg_bytes)"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_B" --rationale "self ref"
  _assert_rc 1
  [[ "$output" == *"must differ"* ]] || { echo "unexpected msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed on refusal"; return 1; }
}

@test "malformed register exits 2" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  local reg
  reg="$(_reg)"
  printf 'not: [valid: yaml\n' > "$reg"
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 2
}

# ---- yq failure tests ----

# Build a yq wrapper that intercepts calls whose expression matches a pattern.
# Mode "fail": exit 1 with no output.  Mode "empty": exit 0 with no output.
# The shim skips the first <skip> matching calls (default 0) so a shared
# expression can target a later caller.
# Usage: _yq_shim <pattern> [skip] [mode]
_yq_shim() {
  local pat="$1" skip="${2:-0}" mode="${3:-fail}"
  local dir="$TEST_TMP/yq-shim-${RANDOM}" real counter
  real="$(command -v yq)"
  mkdir -p "$dir"
  counter="$dir/.counter"
  printf '0\n' > "$counter"
  cat > "$dir/yq" <<SHIM
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in *'$pat'*)
    n=\$(cat "$counter")
    n=\$((n + 1))
    printf '%s\n' "\$n" > "$counter"
    if [ "\$n" -gt $skip ]; then
      if [ "$mode" = "empty" ]; then exit 0; fi
      echo "yq shim: injected failure" >&2; exit 1
    fi
  ;; esac
done
exec "$real" "\$@"
SHIM
  chmod +x "$dir/yq"
  printf '%s' "$dir"
}

# Set up a register with an open round ready for carry-gate, then return.
_prepare_carry_fixture() {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
}

# Shared body for every yq-failure test. Prepares the fixture, builds the shim,
# runs carry-gate and asserts exit 2, the expected message, unchanged register,
# and no leftover tmp files.
# Usage: _assert_yq_read_failure <fragment> <skip> <mode> <expected_msg_substr>
_assert_yq_read_failure() {
  local frag="$1" skip="$2" mode="$3" expected="$4"
  _prepare_carry_fixture
  local shim before
  shim="$(_yq_shim "$frag" "$skip" "$mode")"
  before="$(_reg_bytes)"
  run env PATH="$shim:$PATH" "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" \
    --gate test-automate --from-run "$RUN_A" --rationale "test"
  _assert_rc 2
  [[ "$output" == *"$expected"* ]] || { echo "expected '$expected': $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed"; return 1; }
  local tmp_files
  tmp_files="$(find "$(dirname "$(_reg)")" -name '*.tmp.*' 2>/dev/null)"
  [ -z "$tmp_files" ] || { echo "leftover tmp: $tmp_files"; return 1; }
}

# Each yq read in carry-gate and its chain helper must exit 2 on failure.
# The shim intercepts a yq expression fragment unique to that read; the skip
# count lets a shared fragment pass earlier callers (e.g. the abandoned-chain
# helper shares an expression with the report-chain helper).
#
# Fragments and skip counts (one test per read path):
#   round status:                "strenv(_RW_RUN_ID))).status"                        skip 0
#   carried_gates count:         "carried_gates[] | select(.gate"                     skip 0
#   selected_gates count:        "selected_gates[] | select(.gate == strenv(_RW_GATE))] | length"  skip 0
#   report_path count:           "report_path"                                        skip 0
#   gate_runs count:             "gate_runs[] | select(.run_id"                       skip 0
#   remaining gates count:       "select(.gate != strenv(_RW_GATE))] | length"        skip 0
#   source round exists count:   "select(.run_id == strenv(_RW_FROM))] | length"      skip 0
#   chain helper selected count: "select(.gate == strenv(_RW_CC_GATE))] | length"     skip 1 (first hit is the abandoned helper)
#   chain helper report count:   "_RW_CC_GATE) and .report_path"                      skip 0
#   chain helper carried from:   "select(.gate == strenv(_RW_CC_GATE)) | .from_run"   skip 1 (only on chained source; skip the abandoned helper's hop)
#   existing from_run:           "select(.gate == strenv(_RW_GATE)) | .from_run"      skip 0 (only when gate already carried)
#   existing rationale:          ".applicability_rationale"                            skip 0 (only when gate already carried)
#   empty output on count:       "carried_gates[] | select(.gate"                     skip 0  mode=empty

@test "yq read failure: round status" {
  _assert_yq_read_failure 'strenv(_RW_RUN_ID))).status' 0 fail 'failed to read round status'
}

@test "yq read failure: carried_gates count" {
  _assert_yq_read_failure 'carried_gates[] | select(.gate' 0 fail 'failed to read carried_gates count'
}

@test "yq read failure: selected_gates count" {
  _assert_yq_read_failure 'selected_gates[] | select(.gate == strenv(_RW_GATE))] | length' 0 fail 'failed to read selected_gates count'
}

@test "yq read failure: report_path count" {
  _assert_yq_read_failure 'report_path' 0 fail 'failed to read report_path count'
}

@test "yq read failure: gate_runs count" {
  _assert_yq_read_failure 'gate_runs[] | select(.run_id' 0 fail 'failed to read gate_runs count'
}

@test "yq read failure: remaining gates count" {
  _assert_yq_read_failure 'select(.gate != strenv(_RW_GATE))] | length' 0 fail 'failed to read remaining gates count'
}

@test "yq read failure: source round exists count" {
  _assert_yq_read_failure 'select(.run_id == strenv(_RW_FROM))] | length' 0 fail 'failed to read source round query'
}

@test "yq read failure: chain helper selected count" {
  # skip 1: the abandoned-chain helper uses the same expression first.
  _assert_yq_read_failure 'select(.gate == strenv(_RW_CC_GATE))] | length' 1 fail 'failed to read source chain'
}

@test "yq read failure: chain helper report count" {
  _assert_yq_read_failure '_RW_CC_GATE) and .report_path' 0 fail 'failed to read source chain'
}

@test "yq read failure: chain helper carried from_run on chained source" {
  # The chain helper reads from_run only when it follows a carry hop.
  # Build a chain: A reported, B carries from A, then carry-gate from B.
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  "$SCRIPT" record-round --story "$SKEY" --run-id "$RUN_B" --repo "$REPO" \
    --gate "code-review=rework" --carry "test-automate=$RUN_A:unchanged"
  _pass_gate "$RUN_B" code-review
  _complete "$RUN_B"
  _start_round_2 "$RUN_C"
  local shim before
  # skip 1: the abandoned-chain helper reads from_run once for the B -> A hop.
  shim="$(_yq_shim 'select(.gate == strenv(_RW_CC_GATE)) | .from_run' 1 fail)"
  before="$(_reg_bytes)"
  run env PATH="$shim:$PATH" "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_C" \
    --gate test-automate --from-run "$RUN_B" --rationale "test"
  _assert_rc 2
  [[ "$output" == *"failed to read source chain"* ]] || { echo "expected source chain msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed"; return 1; }
}

@test "yq read failure: existing from_run on a gate already carried" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "first carry"
  local shim before
  # The idempotency check reads from_run for the already-carried gate.
  shim="$(_yq_shim 'select(.gate == strenv(_RW_GATE)) | .from_run' 0 fail)"
  before="$(_reg_bytes)"
  run env PATH="$shim:$PATH" "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" \
    --gate test-automate --from-run "$RUN_A" --rationale "first carry"
  _assert_rc 2
  [[ "$output" == *"failed to read existing from_run"* ]] || { echo "expected from_run msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed"; return 1; }
}

@test "yq read failure: existing rationale on a gate already carried" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_2 "$RUN_B"
  "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate test-automate \
    --from-run "$RUN_A" --rationale "first carry"
  local shim before
  shim="$(_yq_shim '.applicability_rationale' 0 fail)"
  before="$(_reg_bytes)"
  run env PATH="$shim:$PATH" "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" \
    --gate test-automate --from-run "$RUN_A" --rationale "first carry"
  _assert_rc 2
  [[ "$output" == *"failed to read existing rationale"* ]] || { echo "expected rationale msg: $output"; return 1; }
  [ "$(_reg_bytes)" = "$before" ] || { echo "register changed"; return 1; }
}

@test "yq returning empty on a count read exits 2" {
  _assert_yq_read_failure 'carried_gates[] | select(.gate' 0 empty 'failed to read carried_gates count'
}

@test "yq returning empty in chain helper selected count exits 2" {
  # skip 1: the abandoned-chain helper uses the same expression first.
  _assert_yq_read_failure 'select(.gate == strenv(_RW_CC_GATE))] | length' 1 empty 'failed to read source chain'
}

@test "no leftover tmp file after a refusal, and next lock-taking command succeeds" {
  _start_round_2 "$RUN_A"
  _pass_gate "$RUN_A" code-review
  _pass_gate "$RUN_A" test-automate
  _complete "$RUN_A"
  _start_round_1 "$RUN_B"
  # This will be refused (last selected gate).
  run "$SCRIPT" carry-gate --story "$SKEY" --run-id "$RUN_B" --gate code-review \
    --from-run "$RUN_A" --rationale "test"
  _assert_rc 1
  [[ "$output" == *"no selected gate"* ]] || { echo "unexpected msg: $output"; return 1; }
  local reg_dir
  reg_dir="$(dirname "$(_reg)")"
  local tmp_files
  tmp_files="$(find "$reg_dir" -name '*.tmp.*' -o -name '*.tmp' 2>/dev/null)"
  [ -z "$tmp_files" ] || { echo "leftover tmp files: $tmp_files"; return 1; }
  # A lock-taking command should succeed promptly.
  run "$SCRIPT" record-run --story "$SKEY" --run-id "$RUN_B" --gate code-review --outcome completed
  _assert_rc 0
}
