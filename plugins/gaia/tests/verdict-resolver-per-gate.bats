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
  # A missing script must fail every test here, never skip it.
  local f
  for f in "$WRITER" "$RESOLVER" "$RC_RESOLVER" "$REPORT_PATH"; do
    [ -x "$f" ] || { echo "script under test is missing: $f" >&2; return 1; }
  done
}
teardown() { common_teardown; }

GATES="code-review qa-tests security-review test-automate test-review performance-review"

_rate() {
  # _rate <gate> <severity> [extra register-write.sh add options...]
  # Every call rates the same finding: the writer merges on the dedup key.
  local gate="$1" severity="$2"; shift 2
  run "$WRITER" add --story "$_FK" --defect "shared finding" --type tech-debt \
    --severity "$severity" --gate "$gate" --dedup-key "src/a.ts:1:shared" "$@"
  [ "$status" -eq 0 ]
}

_expect() {
  # _expect <register> <gate or ""> <verdict>
  local args=(--register "$1")
  [ -n "$2" ] && args+=(--gate "$2")
  run --separate-stderr "$RESOLVER" "${args[@]}"
  [ "$status" -eq 0 ]
  [ "$output" = "$3" ] || { echo "gate '$2': got '$output', want '$3': $stderr" >&2; return 1; }
}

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

@test "a blocker resolved without a reason still requests changes, with a reason no longer" {
  _add_blocker security-review "secret in config"
  local reg; reg="$(_register)"
  run "$WRITER" set-disposition --story "$_FK" --id RF-1 --disposition resolved
  [ "$status" -eq 1 ]
  _expect "$reg" security-review REQUEST_CHANGES

  run "$WRITER" set-disposition --story "$_FK" --id RF-1 --disposition resolved \
    --reason "secret removed and rotated"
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

@test "other gates' open blockers are reported on stderr without deciding" {
  _add_blocker code-review "npm start runs the wrong entry point"
  _add_blocker qa-tests "criterion has no test"
  local reg; reg="$(_register)"

  _expect "$reg" "" REQUEST_CHANGES
  _expect "$reg" test-review APPROVE
  grep -q 'gate=test-review' <<<"$stderr"
  grep -q 'open blockers of other gates .*RF-1, RF-2' <<<"$stderr"

  _expect "$reg" code-review REQUEST_CHANGES
  grep -q 'open blockers of gate code-review: RF-1$' <<<"$stderr"
  grep -q 'open blockers of other gates .*: RF-2$' <<<"$stderr"
}

@test "mixed ratings: each gate is judged by its own rating" {
  _rate code-review high
  _rate test-review low
  local reg; reg="$(_register)"
  [ "$(yq '.entries | length' "$reg")" -eq 1 ]

  _expect "$reg" code-review REQUEST_CHANGES
  _expect "$reg" test-review APPROVE
}

@test "severity resolution decides for the rating gates only" {
  _rate code-review high
  _rate test-review low
  run "$WRITER" resolve-severity --story "$_FK" --id RF-1 --severity high --blocking true \
    --rationale "confirmed as blocking"
  [ "$status" -eq 0 ]
  local reg; reg="$(_register)"
  [ "$(yq '.entries[0].severity_resolution.resolved_blocking' "$reg")" = "true" ]

  _expect "$reg" code-review REQUEST_CHANGES
  _expect "$reg" test-review REQUEST_CHANGES
  _expect "$reg" security-review APPROVE
}

@test "severity resolution to non-blocking clears both rating gates" {
  _rate code-review high
  _rate test-review low
  run "$WRITER" resolve-severity --story "$_FK" --id RF-1 --severity low --blocking false \
    --rationale "agreed as minor"
  [ "$status" -eq 0 ]
  local reg; reg="$(_register)"
  [ "$(yq '.entries[0].severity_resolution.resolved_blocking' "$reg")" = "false" ]

  _expect "$reg" code-review APPROVE
  _expect "$reg" test-review APPROVE
}

@test "material rating of another gate does not decide this gate" {
  _rate code-review medium --material --blocking-rationale "material risk"
  _rate test-review low
  local reg; reg="$(_register)"
  [ "$(yq '.entries[0].material' "$reg")" = "true" ]

  _expect "$reg" test-review APPROVE
  _expect "$reg" code-review REQUEST_CHANGES
  _expect "$reg" "" REQUEST_CHANGES
}

@test "own material rating blocks even when the resolution says non-blocking" {
  _rate code-review medium --material --blocking-rationale "material risk"
  local reg; reg="$(_register)"
  yq -i '.entries[0].severity_resolution = {"resolved_severity": "low", "resolved_blocking": false}' "$reg"
  _expect "$reg" code-review REQUEST_CHANGES
}

@test "rating without a gate name is BLOCKED with a reason, never dropped" {
  _add_blocker code-review "a"
  local reg edit; reg="$(_register)"
  cp "$reg" "$TEST_TMP/good.yaml"
  for edit in 'del(.entries[0].gate_ratings[0].gate)' \
              '.entries[0].gate_ratings[0].gate = ""' \
              '.entries[0].gate_ratings[0].gate = null' \
              '.entries[0].gate_ratings[0] = "code-review"'; do
    cp "$TEST_TMP/good.yaml" "$reg"
    yq -i "$edit" "$reg"
    _expect "$reg" test-review BLOCKED
    grep -q 'names no gate: RF-1' <<<"$stderr"
  done
}

@test "open blocker that belongs to no known gate is BLOCKED, never dropped" {
  _add_blocker code-review "a"
  local reg; reg="$(_register)"
  cp "$reg" "$TEST_TMP/good.yaml"
  yq -i '.entries[0].gate_ratings[0].gate = "test-automation" | .entries[0].originating_gates = ["test-automation"]' "$reg"
  _expect "$reg" test-automate BLOCKED
  grep -q 'no known gate: RF-1' <<<"$stderr"

  cp "$TEST_TMP/good.yaml" "$reg"
  yq -i '.entries[0].gate_ratings = [] | .entries[0].originating_gates = []' "$reg"
  _expect "$reg" code-review BLOCKED

  # Once resolved, the stray entry no longer matters.
  yq -i '.entries[0].disposition = "resolved"' "$reg"
  _expect "$reg" code-review APPROVE
}

@test "entry raised by a gate that has no rating of its own still blocks it" {
  _add_blocker code-review "a"
  local reg; reg="$(_register)"
  yq -i '.entries[0].gate_ratings = []' "$reg"
  _expect "$reg" code-review REQUEST_CHANGES
  _expect "$reg" test-review APPROVE
}

@test "malformed, unreadable and missing registers are BLOCKED with a gate" {
  printf 'entries: [unclosed\n' > "$TEST_TMP/bad.yaml"
  _expect "$TEST_TMP/bad.yaml" test-review BLOCKED
  printf 'schema_version: 1\n' > "$TEST_TMP/shape.yaml"
  _expect "$TEST_TMP/shape.yaml" test-review BLOCKED
  _expect "$TEST_TMP/absent.yaml" test-review BLOCKED
}

@test "empty register approves every gate" {
  printf 'schema_version: 1\nstory: x\ngate_runs: []\nentries: []\n' > "$TEST_TMP/empty.yaml"
  local g
  for g in $GATES; do _expect "$TEST_TMP/empty.yaml" "$g" APPROVE; done
}

@test "register of one gate gives the same verdict with and without the gate" {
  local reg
  _rate test-review low
  reg="$(_register)"
  _expect "$reg" "" APPROVE;          _expect "$reg" test-review APPROVE
  _rate test-review high
  _expect "$reg" "" REQUEST_CHANGES;  _expect "$reg" test-review REQUEST_CHANGES
  # Rating it lower again is not a resolution: the blocker stays open.
  _rate test-review low
  _expect "$reg" "" REQUEST_CHANGES;  _expect "$reg" test-review REQUEST_CHANGES
  run "$WRITER" resolve-severity --story "$_FK" --id RF-1 --severity low --blocking false --rationale "minor"
  [ "$status" -eq 0 ]
  _expect "$reg" "" APPROVE;          _expect "$reg" test-review APPROVE
  _rate test-review medium --material --blocking-rationale "material risk"
  _expect "$reg" "" REQUEST_CHANGES;  _expect "$reg" test-review REQUEST_CHANGES
  run "$WRITER" set-disposition --story "$_FK" --id RF-1 --disposition resolved --reason "risk removed"
  [ "$status" -eq 0 ]
  _expect "$reg" "" APPROVE;          _expect "$reg" test-review APPROVE
}

@test "whatever blocks the whole register blocks at least one gate" {
  # Every combination of entry flags, two ratings and severity resolution.
  local reg="$TEST_TMP/combo.yaml" top r1 r2 sr n=0 whole hit g
  for top in "false false" "true false" "true true"; do
    for r1 in "false false" "true false" "true true"; do
      for r2 in "false false" "true true"; do
        for sr in none true false; do
          {
            printf 'schema_version: 1\nstory: x\ngate_runs: []\nentries:\n'
            printf -- '- {id: RF-1, disposition: open, blocking: %s, material: %s' ${top% *} ${top#* }
            printf ', originating_gates: [code-review, test-review], gate_ratings: ['
            printf '{gate: code-review, blocking: %s, material: %s}, ' ${r1% *} ${r1#* }
            printf '{gate: test-review, blocking: %s, material: %s}]' ${r2% *} ${r2#* }
            [ "$sr" = none ] || printf ', severity_resolution: {resolved_blocking: %s}' "$sr"
            printf '}\n'
          } > "$reg"
          whole="$("$RESOLVER" --register "$reg" 2>/dev/null)"
          hit=APPROVE
          for g in code-review test-review; do
            [ "$("$RESOLVER" --register "$reg" --gate "$g" 2>/dev/null)" = APPROVE ] || hit=REQUEST_CHANGES
          done
          if [ "$whole" = REQUEST_CHANGES ] && [ "$hit" = APPROVE ]; then
            echo "blocker lost by the per-gate view:" >&2; cat "$reg" >&2; return 1
          fi
          n=$((n + 1))
        done
      done
    done
  done
  [ "$n" -eq 54 ]
}

@test "perf and dast verdict scripts pass their register gate to the resolver" {
  local s
  for s in gaia-test-perf gaia-test-dast; do
    grep -qF -- '--register "$REGISTER_PATH" --gate "$REGISTER_GATE"' "$SKILLS/$s/scripts/verdict.sh"
  done
}

@test "perf verdict is not decided by another gate's blocker" {
  _add_blocker code-review "npm start runs the wrong entry point"
  printf '%s\n' "{\"schema_version\":\"1.0\",\"story_key\":\"$_FK\",\"skill\":\"gaia-test-perf\",\"model\":\"m\",\"checks\":[]}" \
    > "$TEST_TMP/analysis.json"
  printf '{"findings":[]}\n' > "$TEST_TMP/llm.json"
  local s
  for s in gaia-test-perf gaia-test-dast; do
    run --separate-stderr "$SKILLS/$s/scripts/verdict.sh" --analysis-results "$TEST_TMP/analysis.json" \
      --llm-findings "$TEST_TMP/llm.json" --story-key "$_FK"
    [ "$status" -eq 0 ]
    grep -q 'APPROVE' <<<"$output"
  done
}

@test "perf and security review steps state that the resolver decides" {
  local rule="The LLM MUST NOT compute or override it."
  grep -qF "$rule" <<<"$(sed -n '/^## Critical Rules/,/^## Steps/p' "$SKILLS/gaia-review-perf/SKILL.md")"
  grep -qF "$rule" <<<"$(sed -n '/^#### Step 6c/,/^### /p' "$SKILLS/gaia-review-security/SKILL.md")"
  grep -qF 'APPROVE → PASSED; REQUEST_CHANGES → FAILED; BLOCKED → FAILED' \
    <<<"$(sed -n '/^### Step 5/,/^### Step 6/p' "$SKILLS/gaia-review-perf/SKILL.md")"
}

# ---------------------------------------------------------------------------
# Skill text: every register-path resolver call passes its own gate, and the
# skills forbid replacing the resolver verdict with the agent's own.
# ---------------------------------------------------------------------------

_assert_skill_gate() {
  # _assert_skill_gate <skill-dir> <gate>
  local f="$SKILLS/$1/SKILL.md"
  [ -f "$f" ]
  # The path may stand in double quotes.
  grep -q -- "--register \"*{register_path}\"* --gate $2" "$f" || {
    echo "$1: register resolver call lacks --gate $2" >&2; return 1; }
  # No register resolver call may be left unscoped.
  if grep -E -- 'verdict-resolver\.sh.*--register "?\{register_path\}"?( \\)?$' "$f" \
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
  ! grep -qE -- '^   verdict-resolver\.sh --register "?\{register_path\}"?( \\)?$' "$f"
}
