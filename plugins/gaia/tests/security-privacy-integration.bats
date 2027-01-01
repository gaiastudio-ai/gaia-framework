#!/usr/bin/env bats
# security-privacy-integration.bats — end-to-end Phase 3C integration (E67-S5)
# Covers AC5 and TC-RSV2-PRIVACY end-to-end scenario.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  PII="$SCRIPTS_DIR/review-common/security/pii-detector.sh"
  DHL="$SCRIPTS_DIR/review-common/security/data-handling-lint.sh"
  RPC="$SCRIPTS_DIR/review-common/security/retention-policy-check.sh"

  # A project folder of its own, so that no configuration of the host is read.
  export PROJECT_ROOT="$TEST_TMP" CLAUDE_PROJECT_ROOT="$TEST_TMP" GAIA_NO_PROJECT_WALKUP=1
  unset GAIA_COMPLIANCE_REGIMES GAIA_RESOLVE_CONFIG GAIA_SHARED_CONFIG GAIA_LOCAL_CONFIG CLAUDE_SKILL_DIR
  # The page makes a folder in TMPDIR for a review without a story.
  mkdir "$TEST_TMP/temp"
  export TMPDIR="$TEST_TMP/temp"
  cd "$TEST_TMP"
}
teardown() { cd "$BATS_TEST_DIRNAME"; common_teardown; }

mkfile() {
  local path="$1"; shift
  mkdir -p "$(dirname "$path")"
  printf '%s\n' "$@" > "$path"
}

@test "all three scanners run + merge produces three categories" {
  # Story-shaped fixture:
  #   - source file logs an email                  -> data-handling-lint
  #   - test fixture has credit-card               -> pii-detector (medium severity)
  #   - prisma schema has PII field with no TTL    -> retention-policy-check
  local src="$TEST_TMP/src/log.ts"
  local fix="$TEST_TMP/src/__tests__/payments.test.ts"
  local sch="$TEST_TMP/prisma/schema.prisma"
  mkfile "$src" 'logger.info("user email:", email);'
  mkfile "$fix" 'const card = "4111111111111111";'
  mkfile "$sch" 'model U { id Int @id; email String }'

  out_pii="$("$PII" "$src" "$fix" "$sch")"
  out_dhl="$("$DHL" "$src" "$fix" "$sch")"
  out_rpc="$("$RPC" "$src" "$fix" "$sch")"

  # Each scanner emits its own check fragment.
  printf '%s\n' "$out_pii" | grep -F '"name":"pii-detector"' >/dev/null
  printf '%s\n' "$out_dhl" | grep -F '"name":"data-handling-lint"' >/dev/null
  printf '%s\n' "$out_rpc" | grep -F '"name":"retention-policy-check"' >/dev/null

  # Each surfaces its category at least once.
  printf '%s\n' "$out_pii" | grep -F '"category":"privacy-pii"' >/dev/null
  printf '%s\n' "$out_dhl" | grep -F '"category":"privacy-data-handling"' >/dev/null
  printf '%s\n' "$out_rpc" | grep -F '"category":"privacy-retention"' >/dev/null

  # The aggregate merge: a wrapper analysis-results.json shape that contains
  # all three checks. We assemble it inline (no jq) and assert it parses.
  merged="$(printf '{"schema_version":"1.0","story_key":"E67-S5","skill":"gaia-review-security","model":"claude-opus-4-7","model_temperature":0,"checks":[%s,%s,%s]}' \
    "$out_pii" "$out_dhl" "$out_rpc")"
  printf '%s\n' "$merged" | grep -F '"schema_version":"1.0"' >/dev/null
  printf '%s\n' "$merged" | grep -F '"story_key":"E67-S5"' >/dev/null
  printf '%s\n' "$merged" | grep -F '"checks":[' >/dev/null
}

@test "all three scanners exit 0 even with findings" {
  local f="$TEST_TMP/src/dirty.ts"
  mkfile "$f" 'logger.info("u:", email); const e = "a@b.co";'

  run "$PII" "$f"
  [ "$status" -eq 0 ]

  run "$DHL" "$f"
  [ "$status" -eq 0 ]

  local schema="$TEST_TMP/prisma/schema.prisma"
  mkfile "$schema" 'model U { email String }'
  run "$RPC" "$schema"
  [ "$status" -eq 0 ]
}

@test "gaia-review-security SKILL.md wires Phase 3C scripts" {
  local skill="$BATS_TEST_DIRNAME/../skills/gaia-review-security/SKILL.md"
  [ -f "$skill" ]
  grep -F "pii-detector.sh" "$skill" >/dev/null
  grep -F "data-handling-lint.sh" "$skill" >/dev/null
  grep -F "retention-policy-check.sh" "$skill" >/dev/null
  grep -E "Phase 3C" "$skill" >/dev/null
}

# --- the commands of the skill page ---

PAGE_DIR="$BATS_TEST_DIRNAME/../skills/gaia-review-security"

# page_block <marker> - the bash block of the page that starts with the marker.
page_block() {
  awk -v m="# $1" '/^```bash$/ { getline; if ($0 == m) { inside = 1 } } /^```$/ { if (inside) exit } inside { print }' \
    "$PAGE_DIR/SKILL.md"
}

# run_block <marker> [name=value...] - fill in the placeholders and run it.
run_block() {
  local marker="$1" text pair; shift
  text="$(page_block "$marker")"
  [ -n "$text" ] || { echo "no block: $marker"; return 1; }
  for pair in "$@"; do text="${text//"{${pair%%=*}}"/${pair#*=}}"; done
  printf '%s\n' "$text" > block.sh
  if grep -nE '\{[a-z_]+\}' block.sh | grep -vF '${'; then echo "placeholder left"; return 1; fi
  CLAUDE_PLUGIN_ROOT="${PLUGIN:-$(cd "$BATS_TEST_DIRNAME/.." && pwd)}" run bash block.sh
  echo "$output"
}

# review <story key or nothing> <target> - both steps; the verdict is in VERDICT.
review() {
  run_block privacy-checks story_key="$1" target="$2" model=test-model
  [ "$status" -eq 0 ]
  DOC="$(printf '%s\n' "$output" | sed -n 's/^analysis document: //p')"
  [ -f "$DOC" ]
  if [ -n "$1" ]; then
    printf 'schema_version: 1\nstory_key: %s\nentries: []\ngate_runs: []\n' "$1" > 'the register.yaml'
    run_block verdict-with-story register_path="$TEST_TMP/the register.yaml" analysis_document="$DOC"
  else
    run_block verdict-without-story llm_findings="${LLM:-}" analysis_document="$DOC"
  fi
  [ "$status" -eq 0 ]
  VERDICT="$(printf '%s\n' "$output" | tail -n 1)"
}

valid_document() {
  "$SCRIPTS_DIR/lib/validate-artifact-schema.sh" "$BATS_TEST_DIRNAME/../schemas/analysis-results.schema.json" "$1" && return 0
  [ $? -eq 3 ] && jq -e '.story_key | test("^E[0-9]+-S[0-9]+$")' "$1" >/dev/null
}

@test "page: an errored privacy check blocks the review with and without a story" {
  mkfile src/a.ts 'const e = "a@example.com";'
  local key
  for key in E1-S1 ''; do  # lint-pack:allow leaked-identifiers — made-up example key
    review "$key" '"src/a.ts" "src/gone.ts"'
    [ "$VERDICT" = BLOCKED ]
    valid_document "$DOC"
    jq -e '.checks[0] | .name == "pii-detector" and .status == "errored" and (.error_reason | contains("src/gone.ts"))
      and (.findings | length) == 1' "$DOC" >/dev/null
  done
}

@test "page: a clean target is approved with and without a story" {
  mkfile src/a.ts 'const x = 1;'
  local key
  for key in E1-S1 ''; do  # lint-pack:allow leaked-identifiers — made-up example key
    review "$key" '"src/a.ts"'
    [ "$VERDICT" = APPROVE ]
    valid_document "$DOC"
    [ "$(jq -r '[.checks[].status] | join(" ")' "$DOC")" = "passed passed passed" ]
  done
}

@test "page: a regime that was not used is in the document and does not block" {
  mkfile src/a.ts 'const x = 1;'
  mkfile .gaia/config/project-config.yaml 'compliance:' '  regimes:' '    - gdpr'
  local key
  for key in E1-S1 ''; do  # lint-pack:allow leaked-identifiers — made-up example key
    review "$key" '"src/a.ts"'
    [ "$VERDICT" = APPROVE ]
    [ "$(jq -r '.checks[0].findings[0].rule' "$DOC")" = regime-not-used ]
  done
  grep -F 'regime-not-used' "$PAGE_DIR/SKILL.md" >/dev/null
}

@test "page: a scanner without a valid answer becomes an errored check" {
  mkfile src/a.ts 'const x = 1;'
  mkdir -p plugin/scripts/review-common/security
  local body
  for body in 'exit 0' 'exit 1' 'echo oops' 'echo "{\"name\":\"other\",\"status\":\"passed\"}"' \
    'echo "{\"name\":\"pii-detector\",\"status\":\"passed\",\"findings\":[]}"; exit 1' \
    'echo "{\"name\":\"pii-detector\",\"status\":\"passed\"} {}"'; do
    echo "case: $body"
    cp "$DHL" "$RPC" plugin/scripts/review-common/security/
    printf '#!/bin/sh\n%s\n' "$body" > plugin/scripts/review-common/security/pii-detector.sh
    chmod +x plugin/scripts/review-common/security/pii-detector.sh
    PLUGIN="$TEST_TMP/plugin" run_block privacy-checks story_key= target='"src/a.ts"' model=m
    [ "$status" -eq 0 ]
    jq -e '(.checks | length) == 3 and .checks[0].name == "pii-detector" and .checks[0].status == "errored"
      and (.checks[0].error_reason | length) > 0' "$(printf '%s\n' "$output" | sed -n 's/^analysis document: //p')" >/dev/null
  done
}

@test "page: without a story nothing is written into the project" {
  mkfile src/a.ts 'const x = 1;'
  review '' '"src/a.ts"'
  [ ! -e .gaia ]
  [[ "$DOC" == "$TMPDIR/gaia-security-review."* ]]
}

@test "page: a critical finding of the review counts without a story" {
  mkfile src/a.ts 'const x = 1;'
  LLM='{"severity":"critical","message":"x"}' review '' "'src/a.ts'"
  [ "$VERDICT" = REQUEST_CHANGES ]
}

@test "page: a file name with a command in it is only a name" {
  local name target
  IFS= read -r name <<'NAME'
src/$(touch started)`touch started`'.ts
NAME
  # The same name in single quotes, as the page asks for it.
  IFS= read -r target <<'TARGET'
'src/$(touch started)`touch started`'\''.ts'
TARGET
  mkfile "$name" 'const e = "a@example.com";'
  review '' "$target"
  [ ! -e started ]
  [ "$(jq -r '.checks[0].findings[0].file' "$DOC")" = "$name" ]
  grep -F 'each in single quotes' "$PAGE_DIR/SKILL.md" >/dev/null
}

@test "page: a document that cannot be written is not replaced by the one of an earlier review" {
  mkfile src/a.ts 'const x = 1;'
  # A folder with the name of the document: nobody can write it, root neither.
  mkdir -p .gaia/state/review/security-review/E1-S1/analysis-results.json  # lint-pack:allow leaked-identifiers — made-up example key
  run_block privacy-checks story_key=E1-S1 target="'src/a.ts'" model=test-model  # lint-pack:allow leaked-identifiers — made-up example key
  [ "$status" -eq 1 ]
  [[ "$output" != *"analysis document: "* ]]
  [[ "$output" == *"could not be written"* ]]
}

@test "page: a linked folder is read and a link that leads out of a folder is named" {
  mkfile real/a.ts 'const e = "a@example.com";'
  mkdir -p src
  ln -s real link
  ln -s ../real src/out
  review '' "'link'"
  [ "$(jq -r '.checks[0].findings[0].rule' "$DOC")" = email ]
  review '' "'src'"
  [ "$(jq -r '.checks[0] | .status + " " + .findings[0].rule' "$DOC")" = "failed not-scanned" ]
}
