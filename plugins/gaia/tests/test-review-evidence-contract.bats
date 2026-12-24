#!/usr/bin/env bats
# test-review-evidence-contract.bats — where a PASSED Test Review gets its
# execution evidence, and which entry point the Test Automation slot runs.
#
# Rule under test: a PASSED Test Review uses the Test Automation evidence of
# the same commit. review-gate.sh records it only when the story's Test
# Automation row is PASSED and bound to the commit the Test Review row is
# being bound to, and the evidence names that commit and ran a test.
#
# The text checks hold the run-all-reviews dispatch table, its consolidation
# table, the Test Review skill and the two command pages to that one rule, and
# hold the Test Automation slot to its review-only entry points.
#
# Every test fails, never skips, when the file it checks is missing.

load 'test_helper.bash'

setup_file() {
  _litter_snapshot_before
  printf '%s\n' "$BASH_VERSION" >&3
}

setup() {
  common_setup
  PLUGIN_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  REPO_DIR="$(cd "$PLUGIN_DIR/../.." && pwd)"
  SCRIPT="$PLUGIN_DIR/scripts/review-gate.sh"
  RAR_SKILL="$PLUGIN_DIR/skills/gaia-run-all-reviews/SKILL.md"
  TR_SKILL="$PLUGIN_DIR/skills/gaia-test-review/SKILL.md"
  TA_SKILL="$PLUGIN_DIR/skills/gaia-test-automate/SKILL.md"
  TR_PAGE="$REPO_DIR/documentation/commands/gaia-review-test.html"
  RAR_PAGE="$REPO_DIR/documentation/commands/gaia-review-all.html"
  TA_PAGE="$REPO_DIR/documentation/commands/gaia-test-automate.html"

  # Made-up story key; not a real project story.
  KEY="TRV-S1"
  PROJ="$TEST_TMP/project"
  export PROJECT_ROOT="$PROJ" CLAUDE_PROJECT_ROOT="$PROJ" PROJECT_PATH="$PROJ"
  unset REVIEW_GATE_PROOF_OF_EXECUTION
  mkdir -p "$PROJ/.gaia/config"
  printf 'project:\n  name: fixture\n' > "$PROJ/.gaia/config/project-config.yaml"
  export PROJECT_CONFIG="$PROJ/.gaia/config/project-config.yaml"

  git -C "$PROJ" init -q
  git -C "$PROJ" config user.email "fixture@example.invalid"
  git -C "$PROJ" config user.name "Fixture"
  printf 'one\n' > "$PROJ/code.txt"
  git -C "$PROJ" add code.txt
  git -C "$PROJ" commit -q -m one
  SHA_A="$(git -C "$PROJ" rev-parse HEAD)"
  printf 'two\n' > "$PROJ/code.txt"
  git -C "$PROJ" commit -q -am two
  SHA_B="$(git -C "$PROJ" rev-parse HEAD)"

  STORY_DIR="$PROJ/.gaia/artifacts/implementation-artifacts/epic-fixture/${KEY}-fixture-story"
  mkdir -p "$STORY_DIR"
  STORY="$STORY_DIR/story.md"
  cat > "$STORY" <<EOF
---
template: 'story'
key: "${KEY}"
status: review
---

# Story: fixture

## Review Gate

| Review | Status | Report | Reviewed SHA |
|--------|--------|--------|--------------|
| Code Review | UNVERIFIED | — | absent |
| QA Tests | UNVERIFIED | — | absent |
| Security Review | UNVERIFIED | — | absent |
| Test Automation | UNVERIFIED | — | absent |
| Test Review | UNVERIFIED | — | absent |
| Performance Review | UNVERIFIED | — | absent |
EOF
  OUT="$TEST_TMP/out"
  mkdir -p "$OUT"
  printf 'report\n' > "$OUT/ta-report.md"
  printf 'report\n' > "$OUT/tr-report.md"
}

teardown() { common_teardown; }

# _evidence <path> <head_sha> [pass_count]
_evidence() {
  printf '{"head_sha":"%s","skipped":false,"suites":[{"name":"bats","required":true,"exit_code":0,"pass_count":%s,"fail_count":0}]}\n' \
    "$2" "${3:-4}" > "$1"
}

# _row <gate> — prints "<status> <sha>" of a Review Gate row.
_row() {
  awk -F'|' -v g="$1" '{ n = $2; gsub(/^ +| +$/, "", n) } n == g {
    s = $3; h = $5; gsub(/^ +| +$/, "", s); gsub(/^ +| +$/, "", h); print s " " h }' "$STORY"
}

# _ta_pass <sha> — record a Test Automation PASSED with the real writer.
_ta_pass() {
  _evidence "$OUT/ta-$1.json" "$1"
  bash "$SCRIPT" update --story "$KEY" --gate "Test Automation" --verdict PASSED \
    --sha "$1" --repo "$PROJ" --report "$OUT/ta-report.md" \
    --execution-evidence "$OUT/ta-$1.json"
}

_tr() {
  bash "$SCRIPT" update --story "$KEY" --gate "Test Review" --sha "$1" --repo "$PROJ" \
    --report "$OUT/tr-report.md" "${@:2}"
}

_require() {
  local f
  for f in "$@"; do
    [ -f "$f" ] || { echo "missing file under test: $f" >&2; return 1; }
  done
}

# ---------- review-gate.sh: the evidence rule ----------

@test "review gate: Test Review PASSED is recorded with the Test Automation evidence of the same commit" {
  _require "$SCRIPT"
  run _ta_pass "$SHA_A"
  [ "$status" -eq 0 ]
  run _tr "$SHA_A" --verdict PASSED --execution-evidence "$OUT/ta-$SHA_A.json"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_row "Test Review")" = "PASSED $SHA_A" ]
}

@test "review gate: Test Review PASSED is refused while the Test Automation row is not PASSED" {
  _require "$SCRIPT"
  _evidence "$OUT/ev.json" "$SHA_A"
  run _tr "$SHA_A" --verdict PASSED --execution-evidence "$OUT/ev.json"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Test Automation row is UNVERIFIED"* ]]
  [ "$(_row "Test Review")" = "UNVERIFIED absent" ]
}

@test "review gate: Test Review PASSED is refused when the Test Automation row is bound to another commit" {
  _require "$SCRIPT"
  run _ta_pass "$SHA_A"
  [ "$status" -eq 0 ]
  _evidence "$OUT/ev-b.json" "$SHA_B"
  run _tr "$SHA_B" --verdict PASSED --execution-evidence "$OUT/ev-b.json"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Test Automation row is bound to commit $SHA_A"* ]]
  [[ "$output" == *"$SHA_B"* ]]
  [ "$(_row "Test Review")" = "UNVERIFIED absent" ]
}

@test "review gate: Test Review PASSED is refused when the evidence head commit differs from the row commit" {
  _require "$SCRIPT"
  run _ta_pass "$SHA_A"
  [ "$status" -eq 0 ]
  _evidence "$OUT/ev-b.json" "$SHA_B"
  run _tr "$SHA_A" --verdict PASSED --execution-evidence "$OUT/ev-b.json"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"execution evidence is for commit $SHA_B"* ]]
  [ "$(_row "Test Review")" = "UNVERIFIED absent" ]
}

@test "review gate: Test Review PASSED is refused when the evidence names no commit" {
  _require "$SCRIPT"
  run _ta_pass "$SHA_A"
  [ "$status" -eq 0 ]
  printf '{"skipped":false,"suites":[{"name":"bats","required":true,"exit_code":0,"pass_count":2,"fail_count":0}]}\n' > "$OUT/ev-none.json"
  run _tr "$SHA_A" --verdict PASSED --execution-evidence "$OUT/ev-none.json"
  [ "$status" -ne 0 ]
  [[ "$output" == *"head_sha"* ]]
  [ "$(_row "Test Review")" = "UNVERIFIED absent" ]
}

@test "review gate: Test Review PASSED is refused when the evidence ran no test" {
  _require "$SCRIPT"
  run _ta_pass "$SHA_A"
  [ "$status" -eq 0 ]
  _evidence "$OUT/ev-zero.json" "$SHA_A" 0
  run _tr "$SHA_A" --verdict PASSED --execution-evidence "$OUT/ev-zero.json"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no executed test"* ]]
  [ "$(_row "Test Review")" = "UNVERIFIED absent" ]
}

@test "review gate: Test Review PASSED without evidence is still refused" {
  _require "$SCRIPT"
  run _ta_pass "$SHA_A"
  [ "$status" -eq 0 ]
  run _tr "$SHA_A" --verdict PASSED
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires --execution-evidence"* ]]
}

@test "review gate: Test Review FAILED from a review-only pass needs only its report" {
  _require "$SCRIPT"
  run _tr "$SHA_A" --verdict FAILED
  [ "$status" -eq 0 ]
  [ "$(_row "Test Review")" = "FAILED $SHA_A" ]
}

@test "review gate: the Test Review commit check is named by its helper _assert_test_review_uses_test_automation_evidence" {
  _require "$SCRIPT"
  grep -q '^_assert_test_review_uses_test_automation_evidence()' "$SCRIPT"
  run bash "$SCRIPT" --help
  [[ "$output" == *"Test Automation evidence of the same commit"* ]]
}

# ---------- Text: one evidence rule everywhere ----------

@test "text: the Test Review skill names the Test Automation evidence of the same commit and the head-commit check" {
  _require "$TR_SKILL"
  grep -q 'Test Automation evidence of the same commit' "$TR_SKILL"
  grep -q 'head-commit' "$TR_SKILL"
  # The gate-write refusal tells the operator which evidence to pass.
  grep -q 'uses the Test Automation execution evidence of the same commit' "$TR_SKILL"
  run grep -q 'needs execution evidence — set EXECUTION_EVIDENCE_PATH"' "$TR_SKILL"
  [ "$status" -ne 0 ]
}

@test "text: the run-all-reviews dispatch table requires evidence for Test Review and names its source" {
  _require "$RAR_SKILL"
  run grep -E '^\| `test-review` +\| `gaia:gaia-test-review`' "$RAR_SKILL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"**Yes**"* ]]
  [[ "$output" == *"Test Automation evidence of the same commit"* ]]
  run grep -E '^\| `test-automate` +\| `gaia:gaia-test-automate`' "$RAR_SKILL"
  [[ "$output" == *"**Yes**"* ]]
}

@test "text: the run-all-reviews consolidation table gives Test Review and Test Automation an evidence path" {
  _require "$RAR_SKILL"
  run grep -E '^ *\| `test-review` +\|' "$RAR_SKILL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Test Automation evidence of the same commit"* ]]
  # The last (execution-evidence) cell is no longer an empty dash.
  _last="$(printf '%s\n' "$output" | awk -F'|' '{ c = $(NF-1); gsub(/^ +| +$/, "", c); print c }')"
  [ "$_last" != "—" ]
  run grep -E '^ *\| `test-automate` +\|' "$RAR_SKILL"
  [ "$status" -eq 0 ]
  [[ "$output" == *"check-merged-evidence.json"* ]]
}

@test "text: the Test Automation skill says its evidence also backs the Test Review row" {
  _require "$TA_SKILL"
  grep -q 'Test Automation evidence of the same commit' "$TA_SKILL"
}

# ---------- Text: the Test Automation slot names its entry point ----------

@test "text: run-all-reviews slot 4 names the merged-commit check and the read-only review" {
  _require "$RAR_SKILL"
  grep -q 'test-automate   → gaia:gaia-test-automate' "$RAR_SKILL"
  grep -q -- '--check-merged --commit' "$RAR_SKILL"
  grep -q 'read-only review (Review Phases 1–7)' "$RAR_SKILL"
}

@test "text: the action-skill exclusion no longer forbids the slot it dispatches" {
  _require "$RAR_SKILL" "$TA_SKILL"
  run grep -q 'MUST NOT invoke `/gaia-test-automate` itself' "$RAR_SKILL"
  [ "$status" -ne 0 ]
  run grep -q 'MUST NOT include `/gaia-test-automate` in its default canonical sequence' "$TA_SKILL"
  [ "$status" -ne 0 ]
  grep -q 'Slot 4 dispatches `gaia:gaia-test-automate` only in a review-only entry point' "$RAR_SKILL"
}

# ---------- Documentation pages follow the skills ----------

@test "docs: the Test Review, run-all-reviews and Test Automation pages state the same evidence rule" {
  _require "$TR_PAGE" "$RAR_PAGE" "$TA_PAGE"
  grep -q 'Test Automation evidence of the same commit' "$TR_PAGE"
  grep -q 'Test Automation evidence of the same commit' "$RAR_PAGE"
  grep -q 'Test Automation evidence of the same commit' "$TA_PAGE"
  grep -q -- '--check-merged' "$RAR_PAGE"
}
