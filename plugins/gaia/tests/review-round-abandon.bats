#!/usr/bin/env bats
# review-round-abandon.bats — the abandon-round subcommand of register-write.sh.
#
# A review round that was stopped part-way, or whose evidence turned out to be
# obsolete, must be closable on purpose with a recorded reason. Once
# abandoned, the round is closed to further writes, its evidence is never
# carried into a later round, it does not hide the previous valid round from
# round-info or assert-round-complete, and it does not use up a fix cycle
# unless a gate actually ran in it.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

RUN_A="round-20261201T100000Z-1001"
RUN_B="round-20261201T110000Z-1002"
RUN_C="round-20261201T120000Z-1003"

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/review-common/register-write.sh"
  REPORT_PATH="$SCRIPTS_DIR/resolve-review-report-path.sh"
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
  _write_story "$IMPLEMENTATION_ARTIFACTS/epic-test/stories/TEST-S1-test-story.md"
}

teardown() {
  common_teardown
}

_write_story() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<'STORY'
---
template: 'story'
key: "TEST-S1"
title: "Test Story"
status: review
epic: "TEST"
---
# Story: Test Story

## Acceptance Criteria

- [ ] AC1: The system does something.

## Review Gate

| Review | Status | Report |
|--------|--------|--------|
| Code Review | UNVERIFIED | — |

## Findings

| # | Type | Severity | Finding | Suggested Action |
|---|------|----------|---------|-----------------|
| — | — | — | — | — |
STORY
}

_reg() {
  "$REPORT_PATH" --key TEST-S1 --type findings-register
}

_start_round() {
  "$SCRIPT" record-round --story TEST-S1 --run-id "$1" --repo "$REPO" \
    --gate "code-review=initial"
}

# _pass_gate <run-id> <verdict> — record a completed code-review run and report.
_pass_gate() {
  local rid="$1" verdict="${2:-PASSED}"
  local rep="$TEST_TMP/report-$rid.md"
  printf 'report for %s\nVerdict: %s\n' "$rid" "$verdict" > "$rep"
  "$SCRIPT" record-run --story TEST-S1 --run-id "$rid" --gate code-review --outcome completed
  "$SCRIPT" record-round-report --story TEST-S1 --run-id "$rid" --gate code-review \
    --report "$rep" --verdict "$verdict"
}

_complete() {
  "$SCRIPT" complete-round --story TEST-S1 --run-id "$1" --repo "$REPO" --verdict "${2:-PASSED}"
}

# ---------------------------------------------------------------------------
# The command itself
# ---------------------------------------------------------------------------

@test "abandon-round closes an open round and records reason, time and prior status" {
  _start_round "$RUN_A"
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "session lost before any gate ran"
  [ "$status" -eq 0 ]
  local reg; reg="$(_reg)"
  [ "$(yq '.rounds[0].status' "$reg")" = "abandoned" ]
  [ "$(yq '.rounds[0].abandonment.reason' "$reg")" = "session lost before any gate ran" ]
  [ "$(yq '.rounds[0].abandonment.prior_status' "$reg")" = "open" ]
  [[ "$(yq '.rounds[0].abandonment.at' "$reg")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

@test "abandon-round can retire a complete round whose evidence is obsolete" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  [ "$status" -eq 0 ]
  local reg; reg="$(_reg)"
  [ "$(yq '.rounds[0].status' "$reg")" = "abandoned" ]
  [ "$(yq '.rounds[0].abandonment.prior_status' "$reg")" = "complete" ]
}

@test "abandon-round is idempotent for the same reason and refuses a different one" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  local before; before="$(cat "$(_reg)")"
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  [ "$status" -eq 0 ]
  [ "$(cat "$(_reg)")" = "$before" ]
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "another reason"
  [ "$status" -eq 1 ]
  [[ "$output" == *"already abandoned"* ]]
  [ "$(cat "$(_reg)")" = "$before" ]
}

@test "abandon-round requires a single-line, non-empty reason" {
  _start_round "$RUN_A"
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A"
  [ "$status" -eq 1 ]
  [[ "$output" == *"--reason is required"* ]]
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "   "
  [ "$status" -eq 1 ]
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason $'two\nlines'
  [ "$status" -eq 1 ]
  [ "$(yq '.rounds[0].status' "$(_reg)")" = "open" ]
}

@test "abandon-round refuses an unknown round, a bad run-id and a missing register" {
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "x"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no register"* ]]
  _start_round "$RUN_A"
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_B" --reason "x"
  [ "$status" -eq 1 ]
  [[ "$output" == *"round not found"* ]]
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "not-a-round" --reason "x"
  [ "$status" -eq 1 ]
  [[ "$output" == *"invalid round run-id"* ]]
}

@test "the register stays structurally valid after a round is abandoned" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  run "$SCRIPT" count-rounds --story TEST-S1 --max 2
  [ "$status" -eq 0 ]
}

@test "help lists abandon-round" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"abandon-round --story <key> --run-id <id>"* ]]
}

# ---------------------------------------------------------------------------
# An abandoned round is closed to further writes
# ---------------------------------------------------------------------------

@test "an abandoned round refuses reports, completion, briefs, escalation and runs" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  local rep="$TEST_TMP/late-report.md"
  printf 'late\nVerdict: PASSED\n' > "$rep"

  run "$SCRIPT" record-round-report --story TEST-S1 --run-id "$RUN_A" --gate code-review --report "$rep" --verdict PASSED
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]

  run "$SCRIPT" complete-round --story TEST-S1 --run-id "$RUN_A" --repo "$REPO" --verdict PASSED
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]

  run "$SCRIPT" bind-brief --story TEST-S1 --run-id "$RUN_A" --brief "$rep"
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]

  run "$SCRIPT" record-escalation --story TEST-S1 --run-id "$RUN_A" --round-count 2 --max-cycles 2
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]

  run "$SCRIPT" record-run --story TEST-S1 --run-id "$RUN_A" --gate code-review --outcome completed
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]

  run "$SCRIPT" record-accept-override --story TEST-S1 --run-id "$RUN_A" --decision "accept" \
    --user tester --round 1 --timestamp 2026-12-01T10:00:00Z
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]

  [ "$(yq '.rounds[0].status' "$(_reg)")" = "abandoned" ]
  [ "$(yq '.gate_runs | length' "$(_reg)")" = "0" ]
}

@test "record-round refuses to reuse the run-id of an abandoned round" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  run _start_round "$RUN_A"
  [ "$status" -eq 1 ]
  [[ "$output" == *"abandoned"* ]]
}

@test "a new round starts cleanly after the open round is abandoned" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  run _start_round "$RUN_B"
  [ "$status" -eq 0 ]
  local reg; reg="$(_reg)"
  [ "$(yq '.rounds[0].status' "$reg")" = "abandoned" ]
  [ "$(yq '.rounds[0].superseded_by' "$reg")" = "null" ]
  [ "$(yq '.rounds[1].status' "$reg")" = "open" ]
}

# ---------------------------------------------------------------------------
# Readers skip abandoned rounds
# ---------------------------------------------------------------------------

@test "round-info without a run-id reports the latest round that is not abandoned" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  _start_round "$RUN_B"
  "$SCRIPT" record-escalation --story TEST-S1 --run-id "$RUN_B" --round-count 2 --max-cycles 2
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_B" --reason "obsolete"
  run "$SCRIPT" round-info --story TEST-S1
  [ "$status" -eq 0 ]
  [[ "$output" == *"run_id $RUN_A"* ]]
  [[ "$output" == *"status complete"* ]]
  [[ "$output" == *"escalation_state none"* ]]
}

@test "round-info with an explicit run-id still shows the abandoned round" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  run "$SCRIPT" round-info --story TEST-S1 --run-id "$RUN_A"
  [ "$status" -eq 0 ]
  [[ "$output" == *"status abandoned"* ]]
}

@test "round-info behaves as if there were no round when every round is abandoned" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  run "$SCRIPT" round-info --story TEST-S1
  [ "$status" -eq 1 ]
  [[ "$output" == *"last_completed_run code-review none"* ]]
  [[ "$output" != *"run_id"* ]]
}

@test "round-info never offers evidence from an abandoned round for carry-forward" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  _start_round "$RUN_B"
  _pass_gate "$RUN_B"
  _complete "$RUN_B"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_B" --reason "evidence found invalid"
  run "$SCRIPT" round-info --story TEST-S1
  [ "$status" -eq 0 ]
  [[ "$output" == *"last_completed_run code-review $RUN_A"* ]]

  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  _start_round "$RUN_C"
  run "$SCRIPT" round-info --story TEST-S1
  [[ "$output" == *"last_completed_run code-review none"* ]]
}

@test "assert-round-complete looks past an abandoned latest round" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  _start_round "$RUN_B"
  run "$SCRIPT" assert-round-complete --story TEST-S1
  [ "$status" -eq 1 ]
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_B" --reason "stopped"
  run "$SCRIPT" assert-round-complete --story TEST-S1
  [ "$status" -eq 0 ]
}

@test "assert-round-complete reports no orchestrated round when every round is abandoned" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  run "$SCRIPT" assert-round-complete --story TEST-S1
  [ "$status" -eq 0 ]
  [[ "$output" == *"no orchestrated round"* ]]
}

# ---------------------------------------------------------------------------
# Fix-cycle accounting
# ---------------------------------------------------------------------------

@test "an abandoned round in which no gate ran does not count as a fix cycle" {
  _start_round "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped before any gate ran"
  _start_round "$RUN_B"
  run "$SCRIPT" count-rounds --story TEST-S1 --max 2 --current-verdict FAILED
  [ "$status" -eq 0 ]
  [[ "$output" == *"round_count 1"* ]]
  [[ "$output" == *"escalate false"* ]]
}

@test "an abandoned round in which a gate ran still counts as a fix cycle" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A" FAILED
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "obsolete"
  _start_round "$RUN_B"
  run "$SCRIPT" count-rounds --story TEST-S1 --max 2 --current-verdict FAILED
  [ "$status" -eq 0 ]
  [[ "$output" == *"round_count 2"* ]]
  [[ "$output" == *"escalate true"* ]]
}

@test "abandoning a passed round cannot be used to drop a fix cycle" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A" PASSED
  _complete "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  _start_round "$RUN_B"
  run "$SCRIPT" count-rounds --story TEST-S1 --max 2 --current-verdict FAILED
  [ "$status" -eq 0 ]
  [[ "$output" == *"round_count 2"* ]]
}
