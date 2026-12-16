#!/usr/bin/env bats
# verdict-resolver-per-gate.bats — per-gate scope of the register rule in
# verdict-resolver.sh, and the resolver-authority rule in the review skills.
#
# The findings register is shared by every review gate of a story. A gate
# with no findings of its own must not resolve to REQUEST_CHANGES because
# another gate's blocker is open. Fixtures are written through the real
# register writer (register-write.sh), not hand-built YAML.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  _FK="E$((900))-S$((7))"
  WRITER="$SCRIPTS_DIR/review-common/register-write.sh"
  RESOLVER="$SCRIPTS_DIR/verdict-resolver.sh"
  RC_RESOLVER="$SCRIPTS_DIR/review-common/verdict-resolver.sh"
  REPORT_PATH="$SCRIPTS_DIR/resolve-review-report-path.sh"
  SKILLS="$BATS_TEST_DIRNAME/../skills"
  TEMPLATE="$BATS_TEST_DIRNAME/../knowledge/review-skill-template.md"
  export IMPLEMENTATION_ARTIFACTS="$TEST_TMP"
}
teardown() { common_teardown; }

_add_blocker() {
  # _add_blocker <gate> <defect> [dedup-key]
  local gate="$1" defect="$2" key="${3:-}"
  local args=(add --story "$_FK" --defect "$defect" --type bug
    --severity critical --gate "$gate"
    --blocking --blocking-rationale "Critical severity")
  [ -n "$key" ] && args+=(--dedup-key "$key")
  run "$WRITER" "${args[@]}"
  [ "$status" -eq 0 ]
}

_register() { "$REPORT_PATH" --key "$_FK" --type findings-register; }

# ---------------------------------------------------------------------------
# Resolver: per-gate scope
# ---------------------------------------------------------------------------

@test "gate with no findings of its own approves while another gate has an open blocker" {
  _add_blocker code-review "npm start runs the wrong entry point"
  local reg; reg="$(_register)"

  run --separate-stderr "$RESOLVER" --register "$reg" --gate test-review
  [ "$status" -eq 0 ]
  [ "$output" = "APPROVE" ]

  run --separate-stderr "$RESOLVER" --register "$reg" --gate test-automate
  [ "$status" -eq 0 ]
  [ "$output" = "APPROVE" ]
}

@test "gate that raised the open blocker requests changes" {
  _add_blocker code-review "npm start runs the wrong entry point"
  local reg; reg="$(_register)"

  run --separate-stderr "$RESOLVER" --register "$reg" --gate code-review
  [ "$status" -eq 0 ]
  [ "$output" = "REQUEST_CHANGES" ]
}

@test "review-common wrapper forwards the gate scope" {
  _add_blocker qa-tests "AC coverage counts only key-named tests"
  local reg; reg="$(_register)"

  run --separate-stderr "$RC_RESOLVER" --register "$reg" --gate performance-review
  [ "$status" -eq 0 ]
  [ "$output" = "APPROVE" ]

  run --separate-stderr "$RC_RESOLVER" --register "$reg" --gate qa-tests
  [ "$status" -eq 0 ]
  [ "$output" = "REQUEST_CHANGES" ]
}

@test "finding rated by two gates through dedup counts for both gates" {
  _add_blocker code-review "lint rule misses relative imports" "src/a.ts:1-5:lint"
  _add_blocker qa-tests "lint rule misses relative imports" "src/a.ts:1-5:lint"
  local reg; reg="$(_register)"
  [ "$(yq '.entries | length' "$reg")" -eq 1 ]

  run --separate-stderr "$RESOLVER" --register "$reg" --gate code-review
  [ "$output" = "REQUEST_CHANGES" ]
  run --separate-stderr "$RESOLVER" --register "$reg" --gate qa-tests
  [ "$output" = "REQUEST_CHANGES" ]
  run --separate-stderr "$RESOLVER" --register "$reg" --gate security-review
  [ "$output" = "APPROVE" ]
}

@test "resolved blocker of the gate itself no longer requests changes" {
  _add_blocker security-review "secret in config"
  local reg; reg="$(_register)"
  run "$WRITER" set-disposition --story "$_FK" --id RF-1 --disposition resolved
  [ "$status" -eq 0 ]

  run --separate-stderr "$RESOLVER" --register "$reg" --gate security-review
  [ "$status" -eq 0 ]
  [ "$output" = "APPROVE" ]
}

@test "without a gate the resolver keeps the aggregate view of the register" {
  _add_blocker code-review "npm start runs the wrong entry point"
  local reg; reg="$(_register)"

  run --separate-stderr "$RESOLVER" --register "$reg"
  [ "$status" -eq 0 ]
  [ "$output" = "REQUEST_CHANGES" ]
}

@test "gate scope also applies to the action-mode register rule" {
  _add_blocker code-review "npm start runs the wrong entry point"
  local reg; reg="$(_register)"
  printf '%s\n' '{"plan":"present","execution":"success","placeholders":false,"mocks_sut":false,"breaks_suite":false}' \
    > "$TEST_TMP/action.json"

  run --separate-stderr "$RESOLVER" --action-mode --analysis-results "$TEST_TMP/action.json" \
    --register "$reg" --gate test-automate
  [ "$status" -eq 0 ]
  [ "$output" = "APPROVE" ]

  run --separate-stderr "$RESOLVER" --action-mode --analysis-results "$TEST_TMP/action.json" \
    --register "$reg"
  [ "$status" -eq 0 ]
  [ "$output" = "REQUEST_CHANGES" ]
}

@test "unknown gate name is a caller error" {
  _add_blocker code-review "x"
  local reg; reg="$(_register)"
  run --separate-stderr "$RESOLVER" --register "$reg" --gate code_review
  [ "$status" -eq 1 ]
  grep -q 'unknown gate' <<<"$stderr"
}

@test "gate without a register is a caller error" {
  printf '{}\n' > "$TEST_TMP/a.json"
  printf '{"findings":[]}\n' > "$TEST_TMP/l.json"
  run --separate-stderr "$RESOLVER" --analysis-results "$TEST_TMP/a.json" \
    --llm-findings "$TEST_TMP/l.json" --gate code-review
  [ "$status" -eq 1 ]
  grep -q -- '--gate requires --register' <<<"$stderr"
}

# ---------------------------------------------------------------------------
# Skill text: every register-path resolver call passes its own gate, and the
# skills forbid replacing the resolver verdict with the agent's own.
# ---------------------------------------------------------------------------

_assert_skill_gate() {
  # _assert_skill_gate <skill-dir> <gate>
  local f="$SKILLS/$1/SKILL.md"
  [ -f "$f" ]
  grep -q -- "--register {register_path} --gate $2" "$f" || {
    echo "$1: register resolver call lacks --gate $2" >&2; return 1; }
  # No register resolver call may be left unscoped.
  if grep -E -- 'verdict-resolver\.sh.*--register \{register_path\}( \\)?$' "$f" \
       | grep -v -- '--gate' >/dev/null; then
    echo "$1: unscoped register resolver call" >&2; return 1
  fi
}

_assert_skill_authority() {
  local f="$SKILLS/$1/SKILL.md"
  grep -q 'Resolver authority (register path)' "$f" || {
    echo "$1: missing resolver authority rule" >&2; return 1; }
  grep -q 'Never replace it with a verdict from your own reading of the findings, even when you believe the resolver is wrong' "$f" || {
    echo "$1: authority rule does not forbid an agent override" >&2; return 1; }
}

@test "each gate skill scopes its register resolver call to its own gate" {
  _assert_skill_gate gaia-code-review code-review
  _assert_skill_gate gaia-qa-tests qa-tests
  _assert_skill_gate gaia-review-security security-review
  _assert_skill_gate gaia-test-automate test-automate
  _assert_skill_gate gaia-test-review test-review
  _assert_skill_gate gaia-performance-review performance-review
  _assert_skill_gate gaia-review-perf performance-review
}

@test "each gate skill forbids overriding the resolver verdict" {
  local s
  for s in gaia-code-review gaia-qa-tests gaia-review-security gaia-test-automate \
           gaia-test-review gaia-performance-review gaia-review-perf; do
    _assert_skill_authority "$s"
  done
  grep -q 'Never replace the resolver.s verdict with one from your own reading of the findings' "$TEMPLATE"
}

@test "self-judged verdict wording is limited to the legacy path" {
  # The security and perf skills used to tell the agent to judge the verdict
  # from findings itself, which let it overrule the resolver.
  ! grep -q 'The verdict is FAILED if and only if an unresolved blocker exists' \
    "$SKILLS/gaia-review-security/SKILL.md"
  grep -q "On the register path this decision is the resolver's, not yours" \
    "$SKILLS/gaia-review-perf/SKILL.md"
}

@test "review consolidation re-resolves each gate with its own gate scope" {
  local f="$SKILLS/gaia-run-all-reviews/SKILL.md"
  grep -q -- 'verdict-resolver.sh --register {register_path} --gate {gate} \\' "$f"
  grep -q -- 'verdict-resolver.sh --register {register_path} --gate qa-tests \\' "$f"
  ! grep -qE -- '^   verdict-resolver\.sh --register \{register_path\}( \\)?$' "$f"
}
