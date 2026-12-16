#!/usr/bin/env bats
# test-automate-approval-pending-hint.bats
#
# When /gaia-test-automate ends without a recorded approval (the user aborts,
# does not answer, or YOLO mode pauses), nothing is written to the review
# gate. The run summary must then say so: the Test Automation row stays
# UNVERIFIED, and it must name the exact step that approves the plan.
# The assertions read only the Approval Gate section, so wording elsewhere in
# the file (for example the --scaffold notes) cannot satisfy them.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

SKILL_FILE="$BATS_TEST_DIRNAME/../skills/gaia-test-automate/SKILL.md"

setup() {
  common_setup
  GATE_SECTION="$(awk '/^## Approval Gate$/{on=1} /^## Finalize$/{on=0} on' "$SKILL_FILE")"
  PENDING_SECTION="$(awk '/^### Pending-approval summary$/{on=1; print; next} on && /^### /{on=0} on' "$SKILL_FILE")"
}

teardown() {
  common_teardown
}

@test "approval gate has a pending-approval summary step" {
  [ -n "$GATE_SECTION" ]
  grep -qx '### Pending-approval summary' <<<"$GATE_SECTION"
}

@test "pending-approval summary covers abort, no answer and YOLO pauses" {
  [ -n "$PENDING_SECTION" ]
  grep -qF 'Abort' <<<"$PENDING_SECTION"
  grep -qiF 'no answer' <<<"$PENDING_SECTION"
  grep -qF 'YOLO' <<<"$PENDING_SECTION"
}

@test "pending-approval summary says the Test Automation row stays UNVERIFIED" {
  grep -qF 'Test Automation' <<<"$PENDING_SECTION"
  grep -qF 'stays UNVERIFIED' <<<"$PENDING_SECTION"
}

@test "pending-approval summary names the exact approval step" {
  grep -qF '/gaia-test-automate {story_key}' <<<"$PENDING_SECTION"
  grep -qF '[a] Approve at the Approval Gate prompt' <<<"$PENDING_SECTION"
}

@test "pending-approval summary says nothing was recorded" {
  grep -qiF 'nothing was recorded' <<<"$PENDING_SECTION"
}

@test "abort branch routes to the pending-approval summary" {
  abort_block="$(awk '/^- On \*\*Abort\*\*:/{on=1} on && /^### /{on=0} on' <<<"$GATE_SECTION")"
  [ -n "$abort_block" ]
  grep -qF 'Pending-approval summary' <<<"$abort_block"
}

@test "approved-plan report says the row stays UNVERIFIED until execution" {
  passed_block="$(awk '/^- On \*\*PASSED\*\*/{on=1} /^- On \*\*FAILED\*\*/{on=0} on' <<<"$GATE_SECTION")"
  [ -n "$passed_block" ]
  grep -qF 'stays UNVERIFIED' <<<"$passed_block"
}
