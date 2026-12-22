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

# ---------------------------------------------------------------------------
# Helpers for carry chains, failure injection and the security reader
# ---------------------------------------------------------------------------

# _run_gate <run-id> <gate> [verdict] [outcome] — record a run and its report.
_run_gate() {
  local rid="$1" gate="$2" verdict="${3:-PASSED}" outcome="${4:-completed}"
  local rep="$TEST_TMP/report-$rid-$gate.md"
  printf 'report for %s %s\nVerdict: %s\n' "$rid" "$gate" "$verdict" > "$rep"
  "$SCRIPT" record-run --story TEST-S1 --run-id "$rid" --gate "$gate" --outcome "$outcome"
  "$SCRIPT" record-round-report --story TEST-S1 --run-id "$rid" --gate "$gate" \
    --report "$rep" --verdict "$verdict"
}

# _round_carrying <run-id> <carried-gate> <from-run> — new round that selects
# test-review and carries <carried-gate> from <from-run>.
_round_carrying() {
  "$SCRIPT" record-round --story TEST-S1 --run-id "$1" --repo "$REPO" \
    --gate "test-review=changed" --carry "$2=$3:still applies"
}

# _yq_fail_on <pattern> — PATH dir whose yq fails when an argument contains
# <pattern> and runs the real yq otherwise.
_yq_fail_on() {
  local dir="$TEST_TMP/yq-shim" real
  real="$(command -v yq)"
  mkdir -p "$dir"
  printf '%s' "$1" > "$dir/.pattern"
  cat > "$dir/yq" <<SHIM
#!/usr/bin/env bash
pat="\$(cat "$dir/.pattern")"
for a in "\$@"; do
  case "\$a" in *"\$pat"*) echo "yq shim: injected failure" >&2; exit 1 ;; esac
done
exec "$real" "\$@"
SHIM
  chmod +x "$dir/yq"
  printf '%s' "$dir"
}

_reg_sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$(_reg)" | cut -d' ' -f1
  else shasum -a 256 "$(_reg)" | cut -d' ' -f1; fi
}

SEC_READER_REL="review-common/security-report-reader.sh"

# ---------------------------------------------------------------------------
# Carried evidence from an abandoned round is never accepted
# ---------------------------------------------------------------------------

@test "record-round refuses to carry a gate directly from an abandoned round" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  local before; before="$(_reg_sha)"
  run _round_carrying "$RUN_B" code-review "$RUN_A"
  [ "$status" -eq 1 ]
  [[ "$output" == *"abandoned"* ]]
  [ "$(_reg_sha)" = "$before" ]
}

@test "record-round refuses a carry whose chain passes through an abandoned round" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  _round_carrying "$RUN_B" code-review "$RUN_A"
  _run_gate "$RUN_B" test-review
  _complete "$RUN_B"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  run _round_carrying "$RUN_C" code-review "$RUN_B"
  [ "$status" -eq 1 ]
  [[ "$output" == *"abandoned"* ]]
}

@test "complete-round refuses a carried gate whose source was abandoned after the carry" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  _round_carrying "$RUN_B" code-review "$RUN_A"
  _run_gate "$RUN_B" test-review
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  run _complete "$RUN_B"
  [ "$status" -eq 1 ]
  [[ "$output" == *"abandoned"* ]]
  [ "$(yq '.rounds[1].status' "$(_reg)")" = "open" ]
}

@test "complete-round refuses a multi-hop carry chain through an abandoned round" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  _round_carrying "$RUN_B" code-review "$RUN_A"
  _run_gate "$RUN_B" test-review
  _complete "$RUN_B"
  "$SCRIPT" record-round --story TEST-S1 --run-id "$RUN_C" --repo "$REPO" \
    --gate "security-review=changed" --carry "code-review=$RUN_B:still applies"
  _run_gate "$RUN_C" security-review
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  run _complete "$RUN_C"
  [ "$status" -eq 1 ]
  [[ "$output" == *"abandoned"* ]]
}

@test "a complete round whose carried source is abandoned later no longer counts as complete" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  _round_carrying "$RUN_B" code-review "$RUN_A"
  _run_gate "$RUN_B" test-review
  _complete "$RUN_B"
  run "$SCRIPT" assert-round-complete --story TEST-S1
  [ "$status" -eq 0 ]
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  local before; before="$(_reg_sha)"
  run "$SCRIPT" assert-round-complete --story TEST-S1
  [ "$status" -eq 1 ]
  [[ "$output" == *"abandoned"* ]]
  run _complete "$RUN_B"
  [ "$status" -eq 1 ]
  [[ "$output" == *"abandoned"* ]]
  # Old evidence is reported, never rewritten.
  [ "$(_reg_sha)" = "$before" ]
}

# ---------------------------------------------------------------------------
# Remaining transitions and refusals
# ---------------------------------------------------------------------------

@test "abandon-round accepts a superseded round and records its prior status" {
  _start_round "$RUN_A"
  _start_round "$RUN_B"
  [ "$(yq '.rounds[0].status' "$(_reg)")" = "superseded" ]
  run "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  [ "$status" -eq 0 ]
  [ "$(yq '.rounds[0].status' "$(_reg)")" = "abandoned" ]
  [ "$(yq '.rounds[0].abandonment.prior_status' "$(_reg)")" = "superseded" ]
  [ "$(yq '.rounds[1].status' "$(_reg)")" = "open" ]
}

@test "an abandoned round refuses resolve-escalation and supersede-brief" {
  _start_round "$RUN_A"
  local brief="$TEST_TMP/brief-1.md" brief2="$TEST_TMP/brief-2.md"
  printf 'brief one\n' > "$brief"
  printf 'brief two\n' > "$brief2"
  "$SCRIPT" bind-brief --story TEST-S1 --run-id "$RUN_A" --brief "$brief"
  "$SCRIPT" record-escalation --story TEST-S1 --run-id "$RUN_A" --round-count 2 --max-cycles 2
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  local before; before="$(_reg_sha)"
  run "$SCRIPT" resolve-escalation --story TEST-S1 --run-id "$RUN_A" --choice accept
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]
  run "$SCRIPT" supersede-brief --story TEST-S1 --run-id "$RUN_A" --brief "$brief2" --rationale "wider"
  [ "$status" -eq 1 ]; [[ "$output" == *"abandoned"* ]]
  [ "$(_reg_sha)" = "$before" ]
}

# ---------------------------------------------------------------------------
# Failure to read a round's status never permits a write
# ---------------------------------------------------------------------------

@test "a failed abandoned-status lookup stops record-run, record-round and resolve-escalation" {
  _start_round "$RUN_A"
  "$SCRIPT" record-escalation --story TEST-S1 --run-id "$RUN_A" --round-count 2 --max-cycles 2
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  local shim before
  shim="$(_yq_fail_on '_RW_AB_CHECK_RID')"
  before="$(_reg_sha)"

  run env PATH="$shim:$PATH" "$SCRIPT" record-run --story TEST-S1 --run-id "$RUN_A" \
    --gate code-review --outcome completed
  [ "$status" -ne 0 ]
  [ "$(_reg_sha)" = "$before" ]
  [ "$(yq '.gate_runs | length' "$(_reg)")" = "0" ]

  run env PATH="$shim:$PATH" "$SCRIPT" record-round --story TEST-S1 --run-id "$RUN_A" \
    --repo "$REPO" --gate "code-review=initial"
  [ "$status" -ne 0 ]
  [ "$(_reg_sha)" = "$before" ]

  run env PATH="$shim:$PATH" "$SCRIPT" resolve-escalation --story TEST-S1 --run-id "$RUN_A" --choice accept
  [ "$status" -ne 0 ]
  [ "$(_reg_sha)" = "$before" ]
}

# ---------------------------------------------------------------------------
# Fix-cycle accounting: "a gate ran" is detected from any evidence, and a
# failed read never drops a cycle
# ---------------------------------------------------------------------------

@test "an abandoned round with only a gate run (no report) counts even if its run-id read fails" {
  _start_round "$RUN_A"
  "$SCRIPT" record-run --story TEST-S1 --run-id "$RUN_A" --gate code-review --outcome completed
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "stopped"
  _start_round "$RUN_B"
  run "$SCRIPT" count-rounds --story TEST-S1 --max 2 --current-verdict FAILED
  [[ "$output" == *"round_count 2"* ]]
  local shim; shim="$(_yq_fail_on '.rounds[0].run_id')"
  run env PATH="$shim:$PATH" "$SCRIPT" count-rounds --story TEST-S1 --max 2 --current-verdict FAILED
  [ "$status" -eq 0 ]
  [[ "$output" == *"round_count 2"* ]]
  [[ "$output" == *"escalate true"* ]]
}

@test "an abandoned round with only an errored gate run counts as a fix cycle" {
  _start_round "$RUN_A"
  "$SCRIPT" record-run --story TEST-S1 --run-id "$RUN_A" --gate code-review --outcome errored
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "gate crashed"
  _start_round "$RUN_B"
  run "$SCRIPT" count-rounds --story TEST-S1 --max 2 --current-verdict FAILED
  [ "$status" -eq 0 ]
  [[ "$output" == *"round_count 2"* ]]
}

@test "an abandoned round with only a recorded report counts as a fix cycle" {
  _start_round "$RUN_A"
  local rep="$TEST_TMP/report-only.md"
  printf 'report only\nVerdict: FAILED\n' > "$rep"
  "$SCRIPT" record-round-report --story TEST-S1 --run-id "$RUN_A" --gate code-review \
    --report "$rep" --verdict FAILED
  [ "$(yq '.gate_runs | length' "$(_reg)")" = "0" ]
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "obsolete"
  _start_round "$RUN_B"
  run "$SCRIPT" count-rounds --story TEST-S1 --max 2 --current-verdict FAILED
  [ "$status" -eq 0 ]
  [[ "$output" == *"round_count 2"* ]]
}

# ---------------------------------------------------------------------------
# Security gate state never rests on abandoned evidence
# ---------------------------------------------------------------------------

@test "security reader ignores a completed security report in an abandoned latest round" {
  _start_round "$RUN_A"
  _pass_gate "$RUN_A"
  _complete "$RUN_A"
  "$SCRIPT" record-round --story TEST-S1 --run-id "$RUN_B" --repo "$REPO" \
    --gate "security-review=changed"
  _run_gate "$RUN_B" security-review
  _complete "$RUN_B"
  run "$SCRIPTS_DIR/$SEC_READER_REL" --story TEST-S1
  [[ "$output" == *"security_gate_state assessed"* ]]
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_B" --reason "evidence found invalid"
  run "$SCRIPTS_DIR/$SEC_READER_REL" --story TEST-S1
  [ "$status" -eq 0 ]
  [[ "$output" == *"security_gate_state unassessed"* ]]
}

@test "security reader reports no round when every round is abandoned" {
  "$SCRIPT" record-round --story TEST-S1 --run-id "$RUN_A" --repo "$REPO" \
    --gate "security-review=initial"
  _run_gate "$RUN_A" security-review
  _complete "$RUN_A"
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  run "$SCRIPTS_DIR/$SEC_READER_REL" --story TEST-S1
  [ "$status" -eq 0 ]
  [[ "$output" == *"security_gate_state no_round"* ]]
}

@test "security reader does not accept an abandoned source behind a carry chain" {
  "$SCRIPT" record-round --story TEST-S1 --run-id "$RUN_A" --repo "$REPO" \
    --gate "security-review=initial"
  _run_gate "$RUN_A" security-review
  _complete "$RUN_A"
  _round_carrying "$RUN_B" security-review "$RUN_A"
  _run_gate "$RUN_B" test-review
  _complete "$RUN_B"
  "$SCRIPT" record-round --story TEST-S1 --run-id "$RUN_C" --repo "$REPO" \
    --gate "code-review=changed" --carry "security-review=$RUN_B:still applies"
  run "$SCRIPTS_DIR/$SEC_READER_REL" --story TEST-S1
  [[ "$output" == *"security_gate_state assessed"* ]]
  "$SCRIPT" abandon-round --story TEST-S1 --run-id "$RUN_A" --reason "evidence found invalid"
  run "$SCRIPTS_DIR/$SEC_READER_REL" --story TEST-S1
  [ "$status" -eq 0 ]
  [[ "$output" == *"security_gate_state unassessed"* ]]
}
