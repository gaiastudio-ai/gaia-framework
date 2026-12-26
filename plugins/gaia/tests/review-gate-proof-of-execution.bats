#!/usr/bin/env bats
# review-gate-proof-of-execution.bats — proof-of-execution gate contract.
#
# Asserts the proof-of-execution contract added to review-gate.sh update and
# review-summary-gen.sh:
#
#   (1) review-gate.sh update --verdict PASSED|FAILED refuses the write when:
#       - neither --report nor --report-missing-reason is supplied; OR
#       - --report points at a non-existent file; OR
#       - the gate is a test-execution gate (QA Tests / Test Automation /
#         Test Review) and --execution-evidence is absent / missing.
#
#   (2) UNVERIFIED verdicts do NOT require proof.
#
#   (3) --report-missing-reason is the documented escape hatch.
#
#   (4) review-summary-gen.sh marks MISSING in the rendered body when a
#       report file referenced by the gate is absent; under
#       REVIEW_SUMMARY_REQUIRE_REPORTS=on, it exits 3.
#
#   (5) The legacy bypass — `update --verdict PASSED` with no proof — is now
#       refused (regression-prevention against the sprint-49 defect class).

load 'test_helper.bash'

setup_file() {
  _litter_snapshot_before
  printf '%s\n' "$BASH_VERSION" >&3
}

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/review-gate.sh"
  SUMMARY="$SCRIPTS_DIR/review-summary-gen.sh"
  export PROJECT_PATH="$TEST_TMP"
  ART="$TEST_TMP/docs/implementation-artifacts"
  TST="$TEST_TMP/docs/test-artifacts"
  mkdir -p "$ART" "$TST"

  STORY_KEY="POE-S1"
  STORY_FILE="$ART/${STORY_KEY}-fake.md"
  cat > "$STORY_FILE" <<EOF
---
template: 'story'
key: "${STORY_KEY}"
status: review
---

# Story: ${STORY_KEY}

## Review Gate

| Review | Status | Report |
|---|---|---|
| Code Review | UNVERIFIED | — |
| QA Tests | UNVERIFIED | — |
| Security Review | UNVERIFIED | — |
| Test Automation | UNVERIFIED | — |
| Test Review | UNVERIFIED | — |
| Performance Review | UNVERIFIED | — |
EOF
  # IMPORTANT: do NOT disable proof-of-execution in this suite. The whole
  # point is to exercise the gate.
  unset REVIEW_GATE_PROOF_OF_EXECUTION
}
teardown() { common_teardown; }

# ---------- (1) Verdict write refused without proof ----------

@test "POE: update --verdict PASSED refuses without --report or --report-missing-reason" {
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Code Review" --verdict PASSED
  [ "$status" -ne 0 ]
  [[ "$output" == *"proof-of-execution"* ]]
  [[ "$output" == *"requires --report"* ]]
}

@test "POE: update --verdict FAILED refuses without --report or --report-missing-reason" {
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Code Review" --verdict FAILED
  [ "$status" -ne 0 ]
  [[ "$output" == *"proof-of-execution"* ]]
}

@test "POE: update --verdict PASSED refuses when --report points at non-existent file" {
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Code Review" \
    --verdict PASSED --report "$ART/${STORY_KEY}-code-review.md"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist on disk"* ]]
}

@test "POE: update --verdict PASSED accepts an existing report file" {
  REPORT="$ART/${STORY_KEY}-code-review.md"
  echo "report body" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Code Review" \
    --verdict PASSED --report "$REPORT"
  [ "$status" -eq 0 ]
}

# ---------- (2) UNVERIFIED does NOT require proof ----------

@test "POE: UNVERIFIED verdict needs no proof" {
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Code Review" --verdict UNVERIFIED
  [ "$status" -eq 0 ]
}

# ---------- (3) --report-missing-reason escape hatch ----------

@test "POE: --report-missing-reason accepts PASSED without --report" {
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Code Review" \
    --verdict PASSED --report-missing-reason "dispatch-failed: skill not installed"
  [ "$status" -eq 0 ]
}

# ---------- Test-execution gates require --execution-evidence ----------

@test "POE: QA Tests gate refuses PASSED without --execution-evidence even with --report" {
  REPORT="$TST/${STORY_KEY}-qa-tests.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "QA Tests" \
    --verdict PASSED --report "$REPORT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"test-execution gate"* ]]
  [[ "$output" == *"--execution-evidence"* ]]
}

@test "POE: Test Automation gate refuses PASSED without --execution-evidence" {
  REPORT="$TST/${STORY_KEY}-test-automation.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Automation" \
    --verdict PASSED --report "$REPORT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"test-execution gate"* ]]
}

@test "POE: Test Review gate refuses PASSED without --execution-evidence" {
  REPORT="$TST/${STORY_KEY}-test-review.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Review" \
    --verdict PASSED --report "$REPORT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"test-execution gate"* ]]
}

@test "POE: QA Tests gate accepts PASSED with both --report and --execution-evidence" {
  REPORT="$TST/${STORY_KEY}-qa-tests.md"
  EVIDENCE="$TST/${STORY_KEY}-execution-evidence.json"
  echo "report" > "$REPORT"
  echo '{"suites": [{"name":"unit","required":true,"fail_count":0,"exit_code":0}]}' > "$EVIDENCE"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "QA Tests" \
    --verdict PASSED --report "$REPORT" --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
}

@test "POE: QA Tests gate refuses --execution-evidence pointing at non-existent file" {
  REPORT="$TST/${STORY_KEY}-qa-tests.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "QA Tests" \
    --verdict PASSED --report "$REPORT" \
    --execution-evidence "$TST/missing-evidence.json"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist on disk"* ]]
}

# ---------- A FAILED verdict on a review-only test gate needs a report only ----------
# Test Automation and Test Review can run as review-only passes that execute
# no tests. A FAILED verdict from such a pass must still be recordable with its
# report alone; PASSED keeps every execution-evidence requirement.

_poe_row() { # _poe_row <gate> -> the Status cell of that gate's row
  awk -F'|' -v g="$1" '{ n=$2; gsub(/^ +| +$/, "", n); if (n == g) { s=$3; gsub(/^ +| +$/, "", s); print s } }' "$STORY_FILE"
}

@test "POE: Test Automation gate records FAILED with --report only" {
  REPORT="$TST/${STORY_KEY}-test-automation.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Automation" \
    --verdict FAILED --report "$REPORT" --sha none
  [ "$status" -eq 0 ]
  [ "$(_poe_row "Test Automation")" = "FAILED" ]
}

@test "POE: Test Review gate records FAILED with --report only" {
  REPORT="$TST/${STORY_KEY}-test-review.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Review" \
    --verdict FAILED --report "$REPORT" --sha none
  [ "$status" -eq 0 ]
  [ "$(_poe_row "Test Review")" = "FAILED" ]
}

@test "POE: review-only FAILED still refuses a missing report or a report that is not on disk" {
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Automation" --verdict FAILED --sha none
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires --report"* ]]
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Review" \
    --verdict FAILED --report "$TST/absent-report.md" --sha none
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist on disk"* ]]
  [ "$(_poe_row "Test Automation")" = "UNVERIFIED" ]
  [ "$(_poe_row "Test Review")" = "UNVERIFIED" ]
}

@test "POE: review-only FAILED still refuses --execution-evidence that is not on disk" {
  REPORT="$TST/${STORY_KEY}-test-review.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Review" \
    --verdict FAILED --report "$REPORT" --execution-evidence "$TST/absent.json" --sha none
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist on disk"* ]]
  [ "$(_poe_row "Test Review")" = "UNVERIFIED" ]
}

@test "POE: PASSED on Test Automation and Test Review still needs execution evidence" {
  for g in "Test Automation" "Test Review"; do
    REPORT="$TST/${STORY_KEY}-r.md"
    echo "report" > "$REPORT"
    run bash "$SCRIPT" update --story "$STORY_KEY" --gate "$g" --verdict PASSED --report "$REPORT" --sha none
    [ "$status" -ne 0 ]
    [[ "$output" == *"--execution-evidence"* ]]
    [ "$(_poe_row "$g")" = "UNVERIFIED" ]
  done
}

@test "POE: QA Tests gate still refuses FAILED without --execution-evidence" {
  REPORT="$TST/${STORY_KEY}-qa-tests.md"
  echo "report" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "QA Tests" \
    --verdict FAILED --report "$REPORT" --sha none
  [ "$status" -ne 0 ]
  [[ "$output" == *"--execution-evidence"* ]]
  [ "$(_poe_row "QA Tests")" = "UNVERIFIED" ]
}

# ---------- review-summary-gen.sh proof-of-execution surfacing ----------

# Helper: seed the gate to PASSED across all 6 rows WITHOUT writing the report
# files (reproduces the verdicts-without-evidence defect class). We bypass POE
# during the seed so the summary-gen scenario can run.
_seed_all_passed_no_reports() {
  REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update --story "$STORY_KEY" --gate "Code Review" --verdict PASSED
  REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update --story "$STORY_KEY" --gate "QA Tests" --verdict PASSED
  REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update --story "$STORY_KEY" --gate "Security Review" --verdict PASSED
  REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Automation" --verdict PASSED
  REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Review" --verdict PASSED
  REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update --story "$STORY_KEY" --gate "Performance Review" --verdict PASSED
}

@test "POE: review-summary-gen marks MISSING when report files don't exist" {
  _seed_all_passed_no_reports
  run bash "$SUMMARY" --story "$STORY_KEY"
  [ "$status" -eq 0 ]
  # Open the generated summary and check for MISSING markers
  SUMMARY_FILE="$ART/${STORY_KEY}-review-summary.md"
  [ -f "$SUMMARY_FILE" ]
  grep -q "MISSING" "$SUMMARY_FILE"
  grep -q "Proof-of-Execution Findings" "$SUMMARY_FILE"
}

@test "POE: review-summary-gen Findings section enumerates each missing gate (printf -- bug regression)" {
  # Regression for the printf-flag bug discovered during user manual test:
  # the Findings section enumeration uses `printf '- **%s** ...'` whose
  # format string starts with `-` and was being parsed as a flag by bash's
  # builtin printf. The fix is `printf --` to terminate flag parsing.
  _seed_all_passed_no_reports
  bash "$SUMMARY" --story "$STORY_KEY" >/dev/null
  SUMMARY_FILE="$ART/${STORY_KEY}-review-summary.md"
  # The Findings section must list ALL six gates as bullet items.
  grep -E '^- \*\*Code Review\*\* \(PASSED\) — MISSING:' "$SUMMARY_FILE"
  grep -E '^- \*\*QA Tests\*\* \(PASSED\) — MISSING:' "$SUMMARY_FILE"
  grep -E '^- \*\*Security Review\*\* \(PASSED\) — MISSING:' "$SUMMARY_FILE"
  grep -E '^- \*\*Test Automation\*\* \(PASSED\) — MISSING:' "$SUMMARY_FILE"
  grep -E '^- \*\*Test Review\*\* \(PASSED\) — MISSING:' "$SUMMARY_FILE"
  grep -E '^- \*\*Performance Review\*\* \(PASSED\) — MISSING:' "$SUMMARY_FILE"
  # Exactly six bullet items in the Findings section.
  bullet_count=$(awk '/^## Proof-of-Execution Findings/,/^## Aggregate/' "$SUMMARY_FILE" | grep -cE '^- \*\*')
  [ "$bullet_count" = "6" ]
}

@test "POE: review-summary-gen exits 3 under REVIEW_SUMMARY_REQUIRE_REPORTS=on when reports missing" {
  _seed_all_passed_no_reports
  run env REVIEW_SUMMARY_REQUIRE_REPORTS=on bash "$SUMMARY" --story "$STORY_KEY"
  [ "$status" -eq 3 ]
  [[ "$output" == *"proof-of-execution"* ]] || [[ "$stderr" == *"proof-of-execution"* ]] || true
}

@test "POE: review-summary-gen exits 0 under REVIEW_SUMMARY_REQUIRE_REPORTS=on when reports present" {
  # Create all six report files then seed verdicts via POE-respecting path.
  # Canonical report paths use the type-first naming convention, all under
  # implementation-artifacts/; the test-automate review report token is
  # `test-automate-review`. Seed those exact paths so summary-gen's
  # proof-of-execution check finds them.
  for r in code-review qa-tests security-review test-automate-review test-review performance-review; do
    echo "report body" > "$ART/${r}-${STORY_KEY}.md"
  done
  # Seed all PASSED bypassing POE — the goal here is to verify summary-gen
  # is happy when the reports exist.
  _seed_all_passed_no_reports
  run env REVIEW_SUMMARY_REQUIRE_REPORTS=on bash "$SUMMARY" --story "$STORY_KEY"
  [ "$status" -eq 0 ]
}

# ---------- Regression-prevention against sprint-49 defect class ----------

@test "POE: regression — orchestrator cannot self-seed all 6 PASSED without any report files" {
  # This is the exact failure mode from sprint-49: orchestrator loops over
  # the 6 gates calling `update --verdict PASSED` with no proof. Each call
  # must now refuse.
  for GATE in "Code Review" "QA Tests" "Security Review" "Test Automation" "Test Review" "Performance Review"; do
    run bash "$SCRIPT" update --story "$STORY_KEY" --gate "$GATE" --verdict PASSED
    [ "$status" -ne 0 ]
  done
}

# ---------- plan-id refused on test-execution canonical gates ----------

@test "POE: plan-id on QA Tests gate is refused" {
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "QA Tests" --verdict PASSED --plan-id "some-plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not accept --plan-id"* ]]
  [[ "$output" == *"QA Tests"* ]]
}

@test "POE: plan-id on Test Automation gate is refused" {
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "Test Automation" --verdict PASSED --plan-id "some-plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not accept --plan-id"* ]]
}

@test "POE: plan-id on Test Review gate is refused" {
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "Test Review" --verdict PASSED --plan-id "some-plan"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not accept --plan-id"* ]]
}

# Regression guard: plan-only gates still accept --plan-id PASSED.
@test "POE: story-validation gate accepts plan-id PASSED (regression guard)" {
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "story-validation" --verdict PASSED --plan-id "val-run-1"
  [ "$status" -eq 0 ]
}

# Regression guard: test-automate-plan gate still accepts --plan-id PASSED.
@test "POE: test-automate-plan gate accepts plan-id PASSED (regression guard)" {
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "test-automate-plan" --verdict PASSED --plan-id "ta-plan-1"
  [ "$status" -eq 0 ]
}

@test "POE: sprint-scoped auto plan-id on QA Tests is refused" {
  local ledger="$TEST_TMP/ledger"
  run bash "$SCRIPT" update \
    --sprint sprint-x --gate "QA Tests" --verdict PASSED --ledger "$ledger"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not accept --plan-id"* ]]
}

@test "POE: report-missing-reason with PASSED on test gate coerces to UNVERIFIED" {
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "Test Review" --verdict PASSED \
    --report-missing-reason "all good"
  [ "$status" -eq 0 ]
  # stderr must name the coercion.
  [[ "$output" == *"recorded as UNVERIFIED"* ]]
  # The Review Gate table must show UNVERIFIED (not PASSED) for Test Review.
  local tr_line
  tr_line="$(grep '| Test Review |' "$STORY_FILE")"
  [[ "$tr_line" == *"UNVERIFIED"* ]]
  [[ "$tr_line" != *"PASSED"* ]]
  # The reason text must appear in the Report column.
  [[ "$tr_line" == *"all good"* ]]
}

@test "POE: report-missing-reason with pipe character on test gate is refused" {
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "QA Tests" --verdict PASSED \
    --report-missing-reason "has|pipe"
  [ "$status" -ne 0 ]
  [[ "$output" == *"pipe character"* ]]
}

@test "POE: coercion fires even with proof-of-execution off" {
  run env REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update \
    --story "$STORY_KEY" \
    --gate "QA Tests" --verdict PASSED \
    --report-missing-reason "reason text"
  [ "$status" -eq 0 ]
  [[ "$output" == *"recorded as UNVERIFIED"* ]]
  local qa_line
  qa_line="$(grep '| QA Tests |' "$STORY_FILE")"
  [[ "$qa_line" == *"UNVERIFIED"* ]]
  [[ "$qa_line" == *"reason text"* ]]
}

@test "POE: plan-id on test gate is refused even with proof-of-execution off" {
  run env REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update \
    --story "$STORY_KEY" \
    --gate "QA Tests" --verdict PASSED --plan-id p1
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not accept --plan-id"* ]]
}

@test "POE: sprint-scoped plan-id on test gate refused even with valid evidence" {
  local _rpt="$TEST_TMP/rpt.md"
  local _ev="$TEST_TMP/ev.json"
  printf '# report\n' > "$_rpt"
  printf '{"suites":[{"name":"unit","required":true,"exit_code":0,"fail_count":0,"timeout":false}],"skipped":false}\n' > "$_ev"
  local ledger="$TEST_TMP/ledger"

  run bash "$SCRIPT" update \
    --sprint sprint-x --gate "QA Tests" --verdict PASSED \
    --ledger "$ledger" --report "$_rpt" --execution-evidence "$_ev"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not accept --plan-id"* ]]
  # Ledger must not contain an entry.
  if [ -f "$ledger" ]; then
    local count
    count="$(wc -l < "$ledger" | tr -d ' ')"
    [ "$count" -eq 0 ]
  fi
}

@test "POE: explicit plan-id on test gate refused even with valid evidence and row unchanged" {
  local _rpt="$TEST_TMP/rpt2.md"
  local _ev="$TEST_TMP/ev2.json"
  printf '# report\n' > "$_rpt"
  printf '{"suites":[{"name":"unit","required":true,"exit_code":0,"fail_count":0,"timeout":false}],"skipped":false}\n' > "$_ev"

  local before
  before="$(cat "$STORY_FILE")"

  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "Test Review" --verdict PASSED --plan-id p1 \
    --report "$_rpt" --execution-evidence "$_ev"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not accept --plan-id"* ]]

  local after
  after="$(cat "$STORY_FILE")"
  [ "$before" = "$after" ]
}

@test "POE: both report and report-missing-reason keeps report path in column" {
  REPORT="$TST/${STORY_KEY}-test-review.md"
  echo "report body" > "$REPORT"
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "Test Review" --verdict PASSED \
    --report "$REPORT" --report-missing-reason "r"
  [ "$status" -eq 0 ]
  [[ "$output" == *"recorded as UNVERIFIED"* ]]
  local tr_line
  tr_line="$(grep '| Test Review |' "$STORY_FILE")"
  [[ "$tr_line" == *"UNVERIFIED"* ]]
  # The report path must appear in the Report column, not the reason text.
  [[ "$tr_line" == *"$REPORT"* ]]
}

@test "POE: report-missing-reason with newline on test gate is refused" {
  local reason
  reason="$(printf 'line1\nline2')"
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "QA Tests" --verdict PASSED \
    --report-missing-reason "$reason"
  [ "$status" -ne 0 ]
  [[ "$output" == *"newline"* ]] || [[ "$output" == *"carriage-return"* ]]
}

@test "POE: report-missing-reason with carriage-return on test gate is refused" {
  local reason
  reason="$(printf 'line1\rline2')"
  run bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "QA Tests" --verdict PASSED \
    --report-missing-reason "$reason"
  [ "$status" -ne 0 ]
  [[ "$output" == *"newline"* ]] || [[ "$output" == *"carriage-return"* ]]
}

# ---------------------------------------------------------------------------
# AC6: gate-update code blocks pass --report and --execution-evidence
# ---------------------------------------------------------------------------

# AC6a: qa-tests gate-update code block passes --report and --execution-evidence
@test "POE: qa-tests gate-update code block passes --report and --execution-evidence" {
  local skill_md
  skill_md="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)/skills/gaia-qa-tests/SKILL.md"
  [ -f "$skill_md" ]
  # Extract the gate-update code block section
  local section
  section="$(sed -n '/[Gg]ate row update/,/review-gate-check\|^### \|^## /p' "$skill_md")"
  grep -q '\-\-report' <<< "$section"
  grep -q '\-\-execution-evidence' <<< "$section"
}

# AC6b: test-review gate-update code block passes --report and --execution-evidence
@test "POE: test-review gate-update code block passes --report and --execution-evidence" {
  local skill_md
  skill_md="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)/skills/gaia-test-review/SKILL.md"
  [ -f "$skill_md" ]
  local section
  section="$(sed -n '/[Gg]ate row update/,/review-gate-check\|^### \|^## /p' "$skill_md")"
  grep -q '\-\-report' <<< "$section"
  grep -q '\-\-execution-evidence' <<< "$section"
}

# ---------------------------------------------------------------------------
# Test Automation PASSED is bound to the commit the evidence names
# ---------------------------------------------------------------------------
# The evidence document names the commit whose tests ran (head_sha). A PASSED on
# the Test Automation row is recorded only when that commit is the row's own
# commit and at least one test was executed. FAILED, and every other gate, keep
# their rules. The story fixture has no findings register, so a refusal here
# never comes from the verdict resolver.

_ta_repo() { # sets REPO, OLD (first commit) and HEAD_X (current head)
  REPO="$TEST_TMP/code"
  mkdir -p "$REPO"
  git -C "$REPO" init -q
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name t
  git -C "$REPO" config commit.gpgsign false
  printf 'one\n' > "$REPO/f"
  git -C "$REPO" add f
  git -C "$REPO" commit -qm one
  OLD="$(git -C "$REPO" rev-parse HEAD)"
  printf 'two\n' > "$REPO/f"
  git -C "$REPO" commit -qam two
  HEAD_X="$(git -C "$REPO" rev-parse HEAD)"
  REPORT="$TST/${STORY_KEY}-test-automation.md"
  printf 'report\n' > "$REPORT"
  EVIDENCE="$TST/${STORY_KEY}-evidence.json"
}

_ta_evidence() { # _ta_evidence <head_sha> [pass_count] [fail_count] [exit_code]
  jq -n --arg h "$1" --argjson p "${2:-3}" --argjson f "${3:-0}" --argjson x "${4:-0}" \
    '{head_sha:$h, tier:"tier_1", context:"local", wall_clock_seconds:1, skipped:false,
      suites:[{name:"tier_1",command:"bats x",exit_code:$x,duration_seconds:1,
               pass_count:$p,fail_count:$f,required:true}]}' > "$EVIDENCE"
}

_ta_update() { # _ta_update <gate> <verdict> <args...>
  local g="$1" v="$2"; shift 2
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "$g" --verdict "$v" --report "$REPORT" "$@"
}

_ta_refused() { # the last update failed and the story file is byte-identical
  [ "$status" -eq 1 ] || { printf 'status %s: %s\n' "$status" "$output" >&2; return 1; }
  cmp "$STORY_FILE" "$TEST_TMP/story.before"
}

_ta_snapshot() { cp "$STORY_FILE" "$TEST_TMP/story.before"; }

_ta_row_sha() { # the Reviewed SHA cell of a gate's row
  awk -F'|' -v g="$1" '{ n=$2; gsub(/^ +| +$/, "", n); if (n == g) { s=$5; gsub(/^ +| +$/, "", s); print s } }' "$STORY_FILE"
}

# A PATH holding every tool of the current one except jq.
_ta_path_without_jq() {
  local d="$TEST_TMP/nojq" p _ifs="$IFS"
  mkdir -p "$d"
  IFS=:
  for p in $PATH; do
    IFS="$_ifs"
    [ -d "$p" ] || continue
    find "$p" -maxdepth 1 ! -type d ! -name jq -exec ln -s {} "$d/" \; 2>/dev/null || true
  done
  IFS="$_ifs"
  [ ! -e "$d/jq" ]
  printf '%s' "$d"
}

@test "TA head: PASSED is recorded when the evidence names the row commit" {
  _ta_repo
  _ta_evidence "$HEAD_X"
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  [ "$(_poe_row "Test Automation")" = "PASSED" ]
  [ "$(_ta_row_sha "Test Automation")" = "$HEAD_X" ]
}

@test "TA head: PASSED is refused when the evidence names another commit, and both are named" {
  _ta_repo
  _ta_evidence "$OLD"
  _ta_snapshot
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  _ta_refused
  [[ "$output" == *"$OLD"* ]]
  [[ "$output" == *"$HEAD_X"* ]]
}

@test "TA head: omitting --sha binds the repository head and still compares it" {
  _ta_repo
  _ta_evidence "$OLD"
  _ta_snapshot
  _ta_update "Test Automation" PASSED --repo "$REPO" --execution-evidence "$EVIDENCE"
  _ta_refused
  [[ "$output" == *"$OLD"* ]]
  [[ "$output" == *"$HEAD_X"* ]]
  _ta_evidence "$HEAD_X"
  _ta_update "Test Automation" PASSED --repo "$REPO" --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  [ "$(_ta_row_sha "Test Automation")" = "$HEAD_X" ]
}

@test "TA head: PASSED is refused when the evidence names no commit" {
  _ta_repo
  _ta_evidence "$HEAD_X"
  jq 'del(.head_sha)' "$EVIDENCE" > "$EVIDENCE.2"
  _ta_snapshot
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE.2"
  _ta_refused
  [[ "$output" == *"missing or malformed"* ]]
  [[ "$output" == *"$HEAD_X"* ]]
}

@test "TA head: a commit recorded only by the CI source block does not count as the evidence head" {
  _ta_repo
  _ta_evidence "$HEAD_X"
  jq --arg h "$HEAD_X" 'del(.head_sha) | .ci_source = {provider:"x", runs:[], head_sha:$h}' "$EVIDENCE" > "$EVIDENCE.2"
  _ta_snapshot
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE.2"
  _ta_refused
  [[ "$output" == *"missing or malformed"* ]]
}

@test "TA head: a short, empty, non-hex, padded or non-string evidence head counts as no commit" {
  _ta_repo
  _ta_snapshot
  local h
  for h in "${HEAD_X:0:12}" "" "${HEAD_X:0:39}" "${HEAD_X}0" "zz${HEAD_X:2}" " $HEAD_X" "$HEAD_X"$'\n'"$HEAD_X"; do
    _ta_evidence "$h"
    _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
    _ta_refused
    [[ "$output" == *"missing or malformed"* ]]
  done
  for h in null 12345 '["'"$HEAD_X"'"]' '{"a":1}' true; do
    _ta_evidence "$HEAD_X"
    jq --argjson h "$h" '.head_sha = $h' "$EVIDENCE" > "$EVIDENCE.2"
    _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE.2"
    _ta_refused
    [[ "$output" == *"missing or malformed"* ]]
  done
}

@test "TA head: a short --sha binds to the full commit" {
  _ta_repo
  _ta_evidence "$HEAD_X"
  _ta_update "Test Automation" PASSED --sha "${HEAD_X:0:10}" --repo "$REPO" --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  [ "$(_ta_row_sha "Test Automation")" = "$HEAD_X" ]
}

@test "TA head: a short --sha that does not resolve is refused" {
  _ta_repo
  _ta_evidence "$HEAD_X"
  _ta_snapshot
  _ta_update "Test Automation" PASSED --sha "deadbeef00" --repo "$REPO" --execution-evidence "$EVIDENCE"
  _ta_refused
}

@test "TA head: --sha none, and a short --sha outside a git work tree, cannot bind a PASSED" {
  _ta_repo
  _ta_evidence "$HEAD_X"
  _ta_snapshot
  _ta_update "Test Automation" PASSED --sha none --execution-evidence "$EVIDENCE"
  _ta_refused
  [[ "$output" == *"no full commit"* ]]
  # PROJECT_PATH is a plain directory here, so nothing expands the short sha.
  run git -C "$PROJECT_PATH" rev-parse --is-inside-work-tree
  [ "$status" -ne 0 ]
  _ta_update "Test Automation" PASSED --sha "${HEAD_X:0:10}" --execution-evidence "$EVIDENCE"
  _ta_refused
  [[ "$output" == *"no full commit"* ]]
  # No --sha at all outside a work tree binds 'none' and is refused as well.
  _ta_update "Test Automation" PASSED --execution-evidence "$EVIDENCE"
  _ta_refused
  [[ "$output" == *"no full commit"* ]]
}

@test "TA head: missing, empty, malformed and non-object evidence is refused" {
  _ta_repo
  _ta_snapshot
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$TST/absent.json"
  _ta_refused
  local body
  for body in '' 'not json' '[]' '"x"' '{"suites":'; do
    printf '%s' "$body" > "$EVIDENCE"
    _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
    _ta_refused
  done
}

@test "TA head: evidence whose required suites executed no test is refused" {
  _ta_repo
  _ta_snapshot
  _ta_evidence "$HEAD_X" 0 0 0
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  _ta_refused
  [[ "$output" == *"no executed test"* ]]
  # Counts that are absent, or not numbers, are not executed tests.
  local f
  for f in 'del(.suites[0].pass_count, .suites[0].fail_count)' '.suites[0].pass_count = "3"' '.suites[0].pass_count = -3'; do
    _ta_evidence "$HEAD_X"
    jq "$f" "$EVIDENCE" > "$EVIDENCE.2"
    _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE.2"
    _ta_refused
    [[ "$output" == *"no executed test"* ]]
  done
  # Tests of an optional or a skipped suite do not count for the required ones.
  _ta_evidence "$HEAD_X" 0 0 0
  jq '.suites += [{name:"opt",required:false,exit_code:0,pass_count:9,fail_count:0},
                  {name:"skp",required:true,exit_code:0,pass_count:9,fail_count:0,skip_reason:"x"}]' \
    "$EVIDENCE" > "$EVIDENCE.2"
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE.2"
  _ta_refused
  [[ "$output" == *"no executed test"* ]]
}

@test "TA head: evidence with a failing test is refused for PASSED and FAILED is recordable" {
  _ta_repo
  _ta_evidence "$HEAD_X" 2 1 1
  _ta_snapshot
  _ta_update "Test Automation" PASSED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  _ta_refused
  _ta_update "Test Automation" FAILED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  [ "$(_poe_row "Test Automation")" = "FAILED" ]
}

@test "TA head: without jq a Test Automation PASSED is refused, whatever the evidence says" {
  _ta_repo
  local nojq body; nojq="$(_ta_path_without_jq)"
  _ta_evidence "$HEAD_X"
  cp "$EVIDENCE" "$TEST_TMP/good.json"
  _ta_snapshot
  for body in "$(cat "$TEST_TMP/good.json")" 'not json' '{}' ''; do
    printf '%s' "$body" > "$EVIDENCE"
    run env PATH="$nojq" bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Automation" \
      --verdict PASSED --report "$REPORT" --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
    _ta_refused
    [[ "$output" == *"jq"* ]]
    [ "$(_poe_row "Test Automation")" = "UNVERIFIED" ]
  done
}

@test "TA head: without jq QA Tests and a Test Automation FAILED behave as before, a Test Review PASSED fails closed" {
  _ta_repo
  local nojq; nojq="$(_ta_path_without_jq)"
  _ta_evidence "$OLD"
  run env PATH="$nojq" bash "$SCRIPT" update --story "$STORY_KEY" --gate "QA Tests" \
    --verdict PASSED --report "$REPORT" --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  [ "$(_poe_row "QA Tests")" = "PASSED" ]
  # A Test Review PASSED is checked against its evidence too, so it needs jq.
  run env PATH="$nojq" bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Review" \
    --verdict PASSED --report "$REPORT" --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  [ "$status" -ne 0 ]
  [[ "$output" == *"jq"* ]]
  [ "$(_poe_row "Test Review")" = "UNVERIFIED" ]
  run env PATH="$nojq" bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Automation" \
    --verdict FAILED --report "$REPORT" --sha "$HEAD_X" --repo "$REPO"
  [ "$status" -eq 0 ]
  [ "$(_poe_row "Test Automation")" = "FAILED" ]
}

@test "TA head: FAILED and the other gates follow their own rules" {
  _ta_repo
  local g
  # Evidence naming no commit and no executed test, bound to 'none'.
  printf '{"suites":[{"name":"unit","required":true,"fail_count":0,"exit_code":0}]}' > "$EVIDENCE"
  _ta_update "QA Tests" PASSED --sha none --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  [ "$(_poe_row "QA Tests")" = "PASSED" ]
  # A Test Review PASSED uses the Test Automation evidence of the same commit,
  # so evidence naming no commit, bound to 'none', is refused.
  _ta_update "Test Review" PASSED --sha none --execution-evidence "$EVIDENCE"
  [ "$status" -ne 0 ]
  [ "$(_poe_row "Test Review")" = "UNVERIFIED" ]
  for g in "Code Review" "Security Review" "Performance Review"; do
    _ta_update "$g" PASSED --sha "$HEAD_X" --repo "$REPO"
    [ "$status" -eq 0 ]
    [ "$(_poe_row "$g")" = "PASSED" ]
  done
  _ta_evidence "$OLD"
  _ta_update "Test Automation" FAILED --sha "$HEAD_X" --repo "$REPO" --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  _ta_update "Test Automation" FAILED --sha none
  [ "$status" -eq 0 ]
  _ta_update "Test Automation" UNVERIFIED --sha none
  [ "$status" -eq 0 ]
}

@test "TA head: the proof off switch is the only bypass, and --report-missing-reason is not one" {
  _ta_repo
  _ta_evidence "$OLD"
  # The reason text never yields PASSED: the row becomes UNVERIFIED.
  run bash "$SCRIPT" update --story "$STORY_KEY" --gate "Test Automation" --verdict PASSED \
    --sha "$HEAD_X" --repo "$REPO" --report-missing-reason "no evidence"
  [ "$status" -eq 0 ]
  [ "$(_poe_row "Test Automation")" = "UNVERIFIED" ]
  _ta_snapshot
  # Any value other than the documented 'off' leaves the check on.
  local v
  for v in on OFF 0 false ""; do
    run env REVIEW_GATE_PROOF_OF_EXECUTION="$v" bash "$SCRIPT" update --story "$STORY_KEY" \
      --gate "Test Automation" --verdict PASSED --report "$REPORT" --sha "$HEAD_X" --repo "$REPO" \
      --execution-evidence "$EVIDENCE"
    _ta_refused
  done
  run env REVIEW_GATE_PROOF_OF_EXECUTION=off bash "$SCRIPT" update --story "$STORY_KEY" \
    --gate "Test Automation" --verdict PASSED --report "$REPORT" --sha "$HEAD_X" --repo "$REPO" \
    --execution-evidence "$EVIDENCE"
  [ "$status" -eq 0 ]
  [ "$(_poe_row "Test Automation")" = "PASSED" ]
}

@test "TA head: the usage text documents the commit rule and the off switch" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  grep -qF 'head_sha' <<<"$output"
  grep -qF 'REVIEW_GATE_PROOF_OF_EXECUTION=off' <<<"$output"
}
