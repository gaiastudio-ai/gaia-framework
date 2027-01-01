#!/usr/bin/env bats
# phase3a-test-review-integration.bats — end-to-end integration test for the
# four Phase 3A scanners merged by phase3a-test-review.sh (E67-S1, AC5).
# Covers TC-RSV2-TESTREVIEW-5.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  DRIVER="$SCRIPTS_DIR/review-common/phase3a-test-review.sh"
  SCHEMA="$BATS_TEST_DIRNAME/../schemas/analysis-results.schema.json"

  # A project folder of its own, so that no configuration of the host is read.
  export PROJECT_ROOT="$TEST_TMP" CLAUDE_PROJECT_ROOT="$TEST_TMP" GAIA_NO_PROJECT_WALKUP=1
  unset GAIA_COMPLIANCE_REGIMES GAIA_RESOLVE_CONFIG GAIA_SHARED_CONFIG GAIA_LOCAL_CONFIG CLAUDE_SKILL_DIR
  cd "$TEST_TMP"
}
teardown() { cd "$BATS_TEST_DIRNAME"; common_teardown; }

# Build a workspace with one bad test file containing a smell, a flaky pattern,
# and missing tags, plus an oversized fixture.
make_workspace() {
  mkdir -p "$TEST_TMP/tests" "$TEST_TMP/fixtures"
  cat > "$TEST_TMP/tests/bad.test.ts" <<'EOF'
it("should call API and return 200 and parse JSON and set state", { retries: 3 }, () => {
  const data = "../../fixtures/users.json";
  expect(data).toBe(data);
});
EOF
  awk 'BEGIN{ for (i=0; i<600; i++) print "{}" }' > "$TEST_TMP/fixtures/big.json"
}

@test ".1: Phase 3A driver produces schema-valid analysis-results.json" {
  make_workspace
  run "$DRIVER" --story-key E67-S1 --stack ts-dev "$TEST_TMP"
  [ "$status" -eq 0 ]
  # Top-level required fields present.
  printf '%s\n' "$output" | grep -F '"schema_version":"1.0"' >/dev/null
  printf '%s\n' "$output" | grep -F '"story_key":"E67-S1"' >/dev/null
  printf '%s\n' "$output" | grep -F '"skill":"gaia-review-test"' >/dev/null
  printf '%s\n' "$output" | grep -F '"model_temperature":0' >/dev/null
  printf '%s\n' "$output" | grep -F '"checks":[' >/dev/null
}

@test ".2: all four scanners contribute checks entries" {
  make_workspace
  run "$DRIVER" --story-key E67-S1 --stack ts-dev "$TEST_TMP"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -F '"name":"smell-detector"' >/dev/null
  printf '%s\n' "$output" | grep -F '"name":"flakiness-analyzer"' >/dev/null
  printf '%s\n' "$output" | grep -F '"name":"fixture-analyzer"' >/dev/null
  printf '%s\n' "$output" | grep -F '"name":"tag-conformance-detector"' >/dev/null
}

@test ".3: smell + flakiness + tag findings each surface for the bad fixture" {
  make_workspace
  run "$DRIVER" --story-key E67-S1 --stack ts-dev "$TEST_TMP"
  [ "$status" -eq 0 ]
  # test-name-says-too-much (smell)
  printf '%s\n' "$output" | grep -F '"rule":"test-name-says-too-much"' >/dev/null
  # retry-heuristic (flakiness)
  printf '%s\n' "$output" | grep -F '"rule":"retry-heuristic"' >/dev/null
  # oversized-fixture (fixture)
  printf '%s\n' "$output" | grep -F '"rule":"oversized-fixture"' >/dev/null
  # missing-tag (tag-conformance)
  printf '%s\n' "$output" | grep -F '"rule":"missing-tag"' >/dev/null
}

@test ".4: schema validation passes when ajv is available" {
  make_workspace
  run "$DRIVER" --story-key E67-S1 --stack ts-dev "$TEST_TMP"
  [ "$status" -eq 0 ]
  if ! command -v ajv >/dev/null 2>&1; then
    skip "ajv not installed — schema validation skipped (AC7 covered by structural greps in 5.1)"
  fi
  local out_file="$TEST_TMP/analysis-results.json"
  printf '%s\n' "$output" > "$out_file"
  run ajv validate -s "$SCHEMA" -d "$out_file"
  [ "$status" -eq 0 ]
}

@test ".5: schema validation passes when python jsonschema is available" {
  make_workspace
  run "$DRIVER" --story-key E67-S1 --stack ts-dev "$TEST_TMP"
  [ "$status" -eq 0 ]
  if ! command -v python3 >/dev/null 2>&1; then
    skip "python3 not available"
  fi
  if ! python3 -c "import jsonschema" 2>/dev/null; then
    skip "python jsonschema not installed — schema validation skipped (AC7 covered by 5.1)"
  fi
  local out_file="$TEST_TMP/analysis-results.json"
  printf '%s\n' "$output" > "$out_file"
  run python3 -c "
import json, sys, jsonschema
schema = json.load(open('$SCHEMA'))
data = json.load(open('$out_file'))
jsonschema.validate(data, schema)
"
  [ "$status" -eq 0 ]
}

@test ".6: clean workspace produces all-passed checks" {
  mkdir -p "$TEST_TMP/tests"
  cat > "$TEST_TMP/tests/clean.test.ts" <<'EOF'
import { fixtures } from "./fixtures";
describe.each([[1],[2]])("clean %i", (x) => {
  it("works", () => { expect(x).toBe(x); });
});
EOF
  run "$DRIVER" --story-key E67-S1 --stack ts-dev "$TEST_TMP"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r '[.checks[].status] | join(" ")')" = "passed passed passed passed" ]
}

@test ".7: --story-key validation rejects non-canonical keys" {
  run "$DRIVER" --story-key bogus --stack ts-dev "$TEST_TMP"
  [ "$status" -eq 1 ]
}

@test ".8: --stack required" {
  run "$DRIVER" --story-key E67-S1 "$TEST_TMP"
  [ "$status" -eq 1 ]
}

@test ".9: phase3a driver does not invoke jq as a runtime command" {
  [ -s "$DRIVER" ]
  ! grep -vE '^[[:space:]]*#' "$DRIVER" | grep -E '(^|[[:space:]\|;])jq([[:space:]]|$)' >/dev/null
}

@test ".10: phase3a driver uses set -euo pipefail and LC_ALL=C" {
  grep -Fq "set -euo pipefail" "$DRIVER"
  grep -Fq "LC_ALL=C" "$DRIVER"
}

# --- a scanner that did not do its work ---

# A copy of the scripts in which <scanner> is replaced: with_scanner <name> <body>
with_scanner() {
  if [ ! -d plugin ]; then
    mkdir -p plugin
    cp -r "$SCRIPTS_DIR" plugin/scripts
    cp -r "$BATS_TEST_DIRNAME/../schemas" plugin/schemas
  fi
  cp "$SCRIPTS_DIR"/review-common/*.sh plugin/scripts/review-common/
  printf '#!/bin/sh\n%s\n' "$2" > "plugin/scripts/review-common/$1.sh"
  DRIVER="$TEST_TMP/plugin/scripts/review-common/phase3a-test-review.sh"
}

drive() {
  printf 'it("works", body);\n' > a.test.ts
  run bash -c '"$@" 2>/dev/null' _ "$DRIVER" --story-key E1-S1 --stack ts-dev a.test.ts  # lint-pack:allow leaked-identifiers — made-up example key
  echo "exit=$status $output"
  printf '%s\n' "$output" > doc.json
}

# The document fits the schema. Without a validator the key is looked at.
valid_document() {
  local rc=0
  "$SCRIPTS_DIR/lib/validate-artifact-schema.sh" "$SCHEMA" doc.json || rc=$?
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 3 ] && jq -e '.story_key | test("^E[0-9]+-S[0-9]+$")' doc.json >/dev/null; }
}

# The document is whole, has the four checks, and the verdict is BLOCKED.
expect_blocked_by() {
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.checks[].name]' doc.json)" \
    = '["smell-detector","flakiness-analyzer","fixture-analyzer","tag-conformance-detector"]' ]
  [ "$(jq -r '[.checks[] | select(.status == "errored") | .name] | join(" ")' doc.json)" = "$1" ]
  [ "$(jq -r '[.checks[] | select(.status == "errored") | .error_reason | select(length > 0)] | length' doc.json)" -eq 1 ]
  valid_document
  printf '{"findings":[]}\n' > llm.json
  [ "$("$SCRIPTS_DIR/verdict-resolver.sh" --analysis-results doc.json --llm-findings llm.json)" = BLOCKED ]
}

@test "driver: an errored check is kept whatever the exit code is" {
  local rc
  for rc in 0 1 2; do
    with_scanner flakiness-analyzer \
      "echo '{\"name\":\"flakiness-analyzer\",\"scope\":\"file\",\"status\":\"errored\",\"error_reason\":\"rule x could not run\",\"findings\":[]}'; exit $rc"
    drive
    expect_blocked_by flakiness-analyzer
    [ "$(jq -r '.checks[1].error_reason' doc.json)" = "rule x could not run" ]
  done
}

@test "driver: the real analyzer without a working awk blocks the review" {
  mkdir -p bin
  local real; real="$(command -v awk)"
  printf '#!/bin/sh\nfor a in "$@"; do case "$a" in *shared-state-mutation*) exit 3;; esac; done\nexec %s "$@"\n' "$real" > bin/awk
  chmod +x bin/awk
  PATH="$TEST_TMP/bin:$PATH"
  drive
  expect_blocked_by flakiness-analyzer
  [[ "$(jq -r '.checks[1].error_reason' doc.json)" == *"rule shared-state-mutation"* ]]
}

@test "driver: no output, broken output or a wrong exit code of any scanner becomes an errored check" {
  local name body
  for name in smell-detector flakiness-analyzer fixture-analyzer tag-conformance-detector; do
    for body in 'exit 2' 'exit 0' 'echo oops' \
      "echo '{\"name\":\"$name\",\"status\":\"passed\",\"findings\":['" \
      "echo '{\"name\":\"other\",\"status\":\"passed\",\"findings\":[]}'" \
      "echo '{\"name\":\"$name\",\"status\":\"passed\",\"findings\":[]}'; exit 1"; do
      echo "case: $name: $body"
      with_scanner "$name" "$body"
      drive
      expect_blocked_by "$name"
    done
  done
}

@test "driver: a check that breaks the schema becomes an errored check" {
  python3 -c 'import jsonschema' 2>/dev/null || command -v ajv >/dev/null || skip "no JSON schema validator is installed"  # lint-pack:allow skip-in-red-test — needs a validator; runs in the Linux CI
  with_scanner fixture-analyzer "echo '{\"name\":\"fixture-analyzer\",\"status\":\"passed\",\"findings\":[{\"line\":\"x\"}]}'"
  drive
  expect_blocked_by fixture-analyzer
  with_scanner fixture-analyzer "echo '{\"name\":\"fixture-analyzer\",\"status\":\"passed\",\"findings\":[}]}'"
  drive
  expect_blocked_by fixture-analyzer
}

@test "driver: an errored mutation check is kept" {
  mkdir -p .gaia/config
  printf 'test_execution:\n  mutation_thresholds: 5\n' > .gaia/config/project-config.yaml
  local body
  for body in 'exit 1' 'exit 0'; do
    with_scanner mutation-evidence-check "$body"
    drive
    [ "$status" -eq 0 ]
    [ "$(jq -r '.checks[4] | .name + " " + .status' doc.json)" = "mutation-score errored" ]
  done
  printf '%s\n' 'test_execution:' '  mutation_thresholds: [' > .gaia/config/project-config.yaml
  drive
  [ "$status" -eq 0 ]
  [ "$(jq -r '.checks[4] | .name + " " + .status' doc.json)" = "mutation-score errored" ]
}

@test "page: the command of the skill page runs as it is written" {
  local page="$BATS_TEST_DIRNAME/../skills/gaia-test-review/SKILL.md"
  printf 'it("works", { retries: 3 }, body);\n' > a.test.ts
  awk '/^```bash$/ { block = ""; inside = 1; next } /^```$/ { if (inside && block ~ /phase3a-test-review\.sh/) { printf "%s", block; exit } inside = 0 } inside { block = block $0 "\n" }' "$page" \
    | sed -e 's/{story_key}/E1-S1/g' -e 's/<canonical-stack>/ts-dev/g' > block.sh
  grep -q 'phase3a-test-review.sh' block.sh
  printf 'file_list=(a.test.ts gone.test.ts)\n%s\n' "$(cat block.sh)" > run.sh
  CLAUDE_PLUGIN_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)" run bash run.sh
  echo "$output"
  [ "$status" -eq 0 ]
  local doc=".gaia/state/review/test-review/E1-S1/analysis-results.json"  # lint-pack:allow leaked-identifiers — made-up example key
  [ "$(jq -r '[.checks[] | select(.status == "errored")] | length' "$doc")" -eq 0 ]
  [ "$(jq -r '.checks | length' "$doc")" -eq 4 ]
  # Both files of the list reach the scanner. The deleted one is named, so the
  # check does not look complete.
  [ "$(jq -r '.checks[] | select(.name == "flakiness-analyzer") | [.status] + [.findings[] | .file + " " + .rule] | sort | join(",")' "$doc")" \
    = "a.test.ts retry-heuristic,failed,gone.test.ts not-scanned" ]
}

@test "driver: a story key or a model that breaks the document is refused, the checks are not blamed" {
  printf 'it("works", body);\n' > a.test.ts
  local key
  for key in E1-S1-slug E1x-S1 E1-S; do  # lint-pack:allow leaked-identifiers — made-up example key
    run "$DRIVER" --story-key "$key" --stack ts-dev a.test.ts
    [ "$status" -eq 1 ]
    [[ "$output" == *"--story-key"* ]]
  done
  for key in 'a"b' 'a\b' ''; do
    run "$DRIVER" --story-key E1-S1 --stack ts-dev --model "$key" a.test.ts  # lint-pack:allow leaked-identifiers — made-up example key
    [ "$status" -eq 1 ]
    [[ "$output" == *"--model"* ]]
  done
}
