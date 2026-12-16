#!/usr/bin/env bats
# test-review-main-turn-only.bats -- /gaia-review-test must start one reviewer
# per invocation. A subagent cannot be told apart from the main turn by its
# shell environment, so the skill documents the rule instead: invoke from the
# main turn only, and a dispatched agent reviews inline without the fork.

load 'test_helper.bash'

setup() {
  common_setup
  SKILL_MD="$BATS_TEST_DIRNAME/../skills/gaia-test-review/SKILL.md"
  DOC_HTML="$BATS_TEST_DIRNAME/../../../documentation/commands/gaia-review-test.html"
}

teardown() { common_teardown; }

@test "test-review SKILL.md states the main-turn-only rule in Critical Rules" {
  rules="$(awk '/^## Critical Rules/{f=1;next} /^## /{f=0} f' "$SKILL_MD")"
  grep -qF 'Invoke `/gaia-review-test` from the main turn only' <<<"$rules"
}

@test "test-review SKILL.md tells a dispatched agent not to dispatch the reviewer fork" {
  rules="$(awk '/^## Critical Rules/{f=1;next} /^## /{f=0} f' "$SKILL_MD")"
  grep -qF 'do NOT dispatch the Phase 3B reviewer fork' <<<"$rules"
  grep -qF 'you ARE the reviewer' <<<"$rules"
}

@test "test-review doc page carries the main-turn-only note" {
  [ -f "$DOC_HTML" ] || skip "documentation tree not present in this layout"
  grep -qF 'from the main turn only' "$DOC_HTML"
}
