#!/usr/bin/env bats
# review-gate-resolver-authority.bats — a Review Gate row cannot be recorded
# as PASSED against the verdict resolver.
#
# review-gate.sh refuses PASSED (on update and on carry-forward) while the
# story's findings register holds an open blocker for that gate. Registers are
# written through the real register writer.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  _FK="E$((900))-S$((8))"
  GATE="$SCRIPTS_DIR/review-gate.sh"
  WRITER="$SCRIPTS_DIR/review-common/register-write.sh"
  REPORT_PATH="$SCRIPTS_DIR/resolve-review-report-path.sh"
  NAMES="$SCRIPTS_DIR/lib/register-gate-name.sh"
  # A missing script must fail every test here, never skip it.
  local f
  for f in "$GATE" "$WRITER" "$REPORT_PATH" "$NAMES" "$SCRIPTS_DIR/verdict-resolver.sh"; do
    [ -f "$f" ] || { echo "script under test is missing: $f" >&2; return 1; }
  done
  export IMPLEMENTATION_ARTIFACTS="$TEST_TMP/impl"
  export REVIEW_GATE_LEDGER="$TEST_TMP/ledger"
  export REVIEW_TELEMETRY_DISABLE=1
  STORY="$IMPLEMENTATION_ARTIFACTS/epic-x/${_FK}-demo/story.md"
  _seed_story UNVERIFIED absent
  printf 'report\n' > "$TEST_TMP/report.md"
  printf '{"suites":[{"name":"unit","exit_code":0,"pass_count":1,"fail_count":0}],"skipped":false}\n' > "$TEST_TMP/evidence.json"
  cd "$TEST_TMP"
}
teardown() { cd /; common_teardown; }

_seed_story() {
  # _seed_story <status> <sha>
  mkdir -p "$(dirname "$STORY")"
  {
    printf -- "---\ntemplate: 'story'\nkey: \"%s\"\nstatus: review\n---\n\n## Review Gate\n\n" "$_FK"
    printf '| Review | Status | Report | Reviewed SHA |\n|--------|--------|--------|--------------|\n'
    local g
    for g in "Code Review" "QA Tests" "Security Review" "Test Automation" "Test Review" "Performance Review"; do
      printf '| %s | %s | r.md | %s |\n' "$g" "$1" "$2"
    done
  } > "$STORY"
}

_add_blocker() {
  run "$WRITER" add --story "$_FK" --defect "$2" --type bug --severity critical \
    --gate "$1" --blocking --blocking-rationale "Critical severity"
  [ "$status" -eq 0 ]
}

_update() {
  # _update <gate row name> <verdict>
  run "$GATE" update --story "$_FK" --gate "$1" --verdict "$2" \
    --report "$TEST_TMP/report.md" --execution-evidence "$TEST_TMP/evidence.json" --sha none
}

_row() { grep -F "| $1 |" "$STORY"; }

@test "PASSED is refused over the gate's own open blocker and the row is unchanged" {
  _add_blocker performance-review "query in a loop"
  _add_blocker code-review "unrelated"
  _add_blocker performance-review "unbounded cache"
  local before; before="$(cat "$STORY")"

  _update "Performance Review" PASSED
  [ "$status" -ne 0 ]
  grep -q "refusing PASSED verdict for gate 'Performance Review'" <<<"$output"
  grep -q 'open blockers of gate performance-review: RF-1, RF-3$' <<<"$output"
  [ "$(cat "$STORY")" = "$before" ]
}

@test "PASSED is refused even when proof of execution is switched off" {
  _add_blocker code-review "a"
  REVIEW_GATE_PROOF_OF_EXECUTION=off run "$GATE" update --story "$_FK" \
    --gate "Code Review" --verdict PASSED --sha none
  [ "$status" -ne 0 ]
  grep -q 'resolver authority' <<<"$output"
}

@test "PASSED is accepted when only another gate has an open blocker" {
  _add_blocker code-review "a"
  _update "QA Tests" PASSED
  [ "$status" -eq 0 ]
  grep -q '| PASSED |' <<<"$(_row "QA Tests")"
}

@test "PASSED is accepted once the gate's blocker is resolved" {
  _add_blocker code-review "a"
  run "$WRITER" set-disposition --story "$_FK" --id RF-1 --disposition resolved \
    --reason "fixed"
  [ "$status" -eq 0 ]
  _update "Code Review" PASSED
  [ "$status" -eq 0 ]
}

@test "FAILED and UNVERIFIED are accepted over an open blocker" {
  _add_blocker code-review "a"
  _update "Code Review" FAILED
  [ "$status" -eq 0 ]
  grep -q '| FAILED |' <<<"$(_row "Code Review")"
  _update "Code Review" UNVERIFIED
  [ "$status" -eq 0 ]
  grep -q '| UNVERIFIED |' <<<"$(_row "Code Review")"
}

@test "story without a register is not affected" {
  local reg; reg="$("$REPORT_PATH" --key "$_FK" --type findings-register)"
  [ ! -e "$reg" ]
  _update "Code Review" PASSED
  [ "$status" -eq 0 ]
  ! grep -qi 'resolver' <<<"$output"
  [ ! -e "$reg" ]
}

@test "malformed register refuses PASSED but not FAILED" {
  local reg; reg="$("$REPORT_PATH" --key "$_FK" --type findings-register)"
  printf 'entries: [unclosed\n' > "$reg"
  _update "Code Review" PASSED
  [ "$status" -ne 0 ]
  grep -q 'BLOCKED' <<<"$output"
  _update "Code Review" FAILED
  [ "$status" -eq 0 ]
}

@test "ledger write with a plan id is not checked against the register" {
  _add_blocker code-review "a"
  run "$GATE" update --story "$_FK" --gate story-validation --verdict PASSED --plan-id plan-1
  [ "$status" -eq 0 ]
  grep -q 'story-validation' "$REVIEW_GATE_LEDGER"
}

@test "register in a legacy docs tree is found from another directory" {
  unset IMPLEMENTATION_ARTIFACTS
  export PROJECT_PATH="$TEST_TMP/legacy"
  mkdir -p "$PROJECT_PATH/docs"
  mv "$TEST_TMP/impl" "$PROJECT_PATH/docs/implementation-artifacts"
  STORY="$PROJECT_PATH/docs/implementation-artifacts/epic-x/${_FK}-demo/story.md"
  cd "$PROJECT_PATH"
  _add_blocker code-review "a"
  mkdir -p "$TEST_TMP/elsewhere"
  cd "$TEST_TMP/elsewhere"
  _update "Code Review" PASSED
  [ "$status" -ne 0 ]
  grep -q 'open blockers of gate code-review: RF-1' <<<"$output"
}

@test "Test Automation and Performance Review rows use their register names" {
  _add_blocker test-automate "a"
  _update "Test Automation" PASSED
  [ "$status" -ne 0 ]
  grep -q 'gate=test-automate$' <<<"$output"
  _update "Performance Review" PASSED
  [ "$status" -eq 0 ]
}

@test "register_gate_name maps the six rows and errors on anything else" {
  # shellcheck source=/dev/null
  . "$NAMES"
  [ "$(register_gate_name "Code Review")" = code-review ]
  [ "$(register_gate_name "QA Tests")" = qa-tests ]
  [ "$(register_gate_name "Security Review")" = security-review ]
  [ "$(register_gate_name "Test Automation")" = test-automate ]
  [ "$(register_gate_name "Test Review")" = test-review ]
  [ "$(register_gate_name "Performance Review")" = performance-review ]
  local bad
  for bad in "" "test-automate" "Test automation" "Manual Test"; do
    run register_gate_name "$bad"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
  done
}

# --- carry-forward ----------------------------------------------------------

_carry_setup() {
  # Two commits whose diff is outside the scope configured for Test Automation.
  # The scope key is the row slug (test-automation), not the register name.
  export PROJECT_PATH="$TEST_TMP/repo"
  mkdir -p "$PROJECT_PATH"
  git -C "$PROJECT_PATH" init -q
  git -C "$PROJECT_PATH" config user.email test@test.local
  git -C "$PROJECT_PATH" config user.name Test
  printf 'v1\n' > "$PROJECT_PATH/notes.txt"
  git -C "$PROJECT_PATH" add . && git -C "$PROJECT_PATH" commit -q -m A
  SHA_A="$(git -C "$PROJECT_PATH" rev-parse HEAD)"
  printf 'v2\n' > "$PROJECT_PATH/notes.txt"
  git -C "$PROJECT_PATH" commit -q -am B
  SHA_B="$(git -C "$PROJECT_PATH" rev-parse HEAD)"
  export PROJECT_CONFIG="$TEST_TMP/project-config.yaml"
  printf 'project:\n  name: test\nreview_gate:\n  scope_globs:\n    test-automation:\n      - "src/**"\n' > "$PROJECT_CONFIG"
  _seed_story PASSED "$SHA_A"
}

_carry() {
  run "$GATE" carry-forward --story "$_FK" --row "Test Automation" --from "$SHA_A" --to "$SHA_B"
}

@test "carry-forward still reads the test-automation scope key" {
  _carry_setup
  _add_blocker code-review "another gate's blocker"
  _carry
  [ "$status" -eq 0 ]
  grep -q "$SHA_B" <<<"$(_row "Test Automation")"
}

@test "carry-forward onto a gate with its own open blocker is refused" {
  _carry_setup
  _add_blocker test-automate "a"
  local before; before="$(cat "$STORY")"
  _carry
  [ "$status" -ne 0 ]
  grep -q 'open blockers of gate test-automate: RF-1' <<<"$output"
  [ "$(cat "$STORY")" = "$before" ]
  [ ! -e "$(dirname "$STORY")/review-gate-carry.jsonl" ]
}
