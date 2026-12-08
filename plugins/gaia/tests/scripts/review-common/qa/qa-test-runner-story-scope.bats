#!/usr/bin/env bats
# qa-test-runner-story-scope.bats — File List extraction and bounded
# story-scoped execution for qa-test-runner.sh.
#
# Every fixture uses a full-suite tier command that leaves a marker file
# behind when it runs. A test that must not launch the full suite asserts
# the marker is absent, so the check holds even when the runner exits 0.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  export GAIA_STATE_DIR="$TEST_TMP/.gaia/state"
  mkdir -p "$GAIA_STATE_DIR"
  STORY_KEY="E1-S1"
  WORKDIR="${TEST_TMP}/.gaia/state/review/qa-tests/${STORY_KEY}"
  mkdir -p "$WORKDIR"
  FULL_MARKER="$TEST_TMP/full-suite-ran"
  OTHER_MARKER="$TEST_TMP/other-runner-ran"
  BRIDGE_MARKER="$TEST_TMP/bridge-ran"
  mkdir -p "$TEST_TMP/src" "$TEST_TMP/tests" "$TEST_TMP/all-tests"
}
teardown() { common_teardown; }

# --- helpers -----------------------------------------------------------

# make_unit <stem>: a source file plus its passing bats file.
make_unit() {
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/src/$1.sh"
  printf '%s\n' '#!/usr/bin/env bats' > "$TEST_TMP/tests/$1.bats"
  # Appended after the shebang so the outer bats pre-scan never counts it.
  printf '%s\n' "@test \"$1 works\" { true; }" >> "$TEST_TMP/tests/$1.bats"
}

# write_full_suite_config <path>: one local bats tier whose command marks
# that the full suite ran.
write_full_suite_config() {
  cat > "$1" <<EOF
project_root: ${TEST_TMP}
project_path: ${TEST_TMP}
memory_path: ${TEST_TMP}/_memory
installed_path: ${TEST_TMP}
test_execution:
  tier_1:
    placement: local
    command: "touch ${FULL_MARKER} && bats ${TEST_TMP}/all-tests/"
    timeout_seconds: 30
EOF
}

# write_story <path> <body>: front matter plus the given markdown body.
write_story() {
  {
    printf '%s\n' '---' "key: \"$STORY_KEY\"" 'status: review' '---' ''
    printf '%s\n' "$2"
  } > "$1"
}

run_runner() {
  run --separate-stderr env GAIA_EXECUTION_CONTEXT=local \
    "$QA_TEST_RUNNER" \
      --story-key "$STORY_KEY" \
      --workdir "$WORKDIR" \
      --config "$TEST_TMP/project-config.yaml" \
      "$@"
}

recorded_command() {
  jq -r '.suites[0].command' "$WORKDIR/execution-evidence.json"
}

# --- File List extraction: heading levels -------------------------------

@test "file list: a level-two File List heading selects exactly the listed unit's tests" {
  make_unit alpha
  make_unit unrelated
  write_story "$TEST_TMP/story.md" '## File List

- `src/alpha.sh`

## Findings

- `src/unrelated.sh`'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md"
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tests/alpha.bats" ]
  [ ! -e "$FULL_MARKER" ]
}

@test "file list: a level-three File List heading selects exactly the listed unit's tests" {
  make_unit alpha
  make_unit unrelated
  write_story "$TEST_TMP/story.md" '## Dev Agent Record

### File List

- `src/alpha.sh` (new)

## Findings

- `src/unrelated.sh`'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md"
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tests/alpha.bats" ]
  [ ! -e "$FULL_MARKER" ]
}

@test "file list: deeper sub-headings inside a level-two File List keep their entries" {
  make_unit alpha
  make_unit beta
  write_story "$TEST_TMP/story.md" '## File List

### New files

- `src/alpha.sh`

### Modified files

- `src/beta.sh`

## Findings'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md"
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tests/alpha.bats $TEST_TMP/tests/beta.bats" ]
  [ ! -e "$FULL_MARKER" ]
}

@test "file list: deeper sub-headings inside a level-three File List keep their entries" {
  make_unit alpha
  make_unit beta
  make_unit unrelated
  write_story "$TEST_TMP/story.md" '### File List

#### New

- `src/alpha.sh`

#### Modified

- `src/beta.sh`

### Change Log

- `src/unrelated.sh`'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md"
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tests/alpha.bats $TEST_TMP/tests/beta.bats" ]
  [ ! -e "$FULL_MARKER" ]
}

# --- File List extraction: entry shapes ---------------------------------

@test "file list: labelled entries yield the path, not the label" {
  make_unit alpha
  make_unit beta
  write_story "$TEST_TMP/story.md" '### File List

- New: `tests/alpha.bats`
- Modified: tests/beta.bats (wiring only)'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md"
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tests/alpha.bats $TEST_TMP/tests/beta.bats" ]
  [ ! -e "$FULL_MARKER" ]
}

@test "file list: an entry naming several quoted paths yields every path" {
  make_unit alpha
  make_unit beta
  write_story "$TEST_TMP/story.md" '### File List

- Unchanged but in scope: `src/alpha.sh` (kept), `src/beta.sh` (forwarder)'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md"
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tests/alpha.bats $TEST_TMP/tests/beta.bats" ]
  [ ! -e "$FULL_MARKER" ]
}

# --- File List entries rooted at the configured product folder -----------

# write_product_tree: a code tree holding one source with its test and one
# standalone test, and a config whose project_path names a product folder.
write_product_tree() {
  local tree="$TEST_TMP/tree"
  mkdir -p "$tree/src" "$tree/tests"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tree/src/alpha.sh"
  local t
  for t in alpha beta; do
    printf '%s\n' '#!/usr/bin/env bats' > "$tree/tests/$t.bats"
    printf '%s\n' "@test \"$t works\" { true; }" >> "$tree/tests/$t.bats"
  done
  cat > "$TEST_TMP/project-config.yaml" <<EOF
project_root: "."
project_path: "$1"
test_execution:
  tier_1:
    placement: local
    command: "touch ${FULL_MARKER} && bats ${TEST_TMP}/all-tests/"
    timeout_seconds: 30
EOF
}

@test "file list: entries prefixed with the product folder resolve inside the code tree" {
  write_product_tree "product"
  write_story "$TEST_TMP/story.md" '### File List

- `product/src/alpha.sh`
- `product/tests/beta.bats`'
  run_runner --story-file "$TEST_TMP/story.md" --code-tree "$TEST_TMP/tree" --require-story-scope
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tree/tests/alpha.bats $TEST_TMP/tree/tests/beta.bats" ]
  [ ! -e "$FULL_MARKER" ]
}

@test "file list: a nested product folder path is matched on its last segment" {
  write_product_tree "/srv/checkouts/product"
  write_story "$TEST_TMP/story.md" '### File List

- `product/tests/beta.bats`'
  run_runner --story-file "$TEST_TMP/story.md" --code-tree "$TEST_TMP/tree" --require-story-scope
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tree/tests/beta.bats" ]
}

@test "file list: a real directory named like the product folder is not stripped" {
  write_product_tree "product"
  mkdir -p "$TEST_TMP/tree/product/tests"
  printf '%s\n' '#!/usr/bin/env bats' > "$TEST_TMP/tree/product/tests/beta.bats"
  printf '%s\n' '@test "nested beta" { true; }' >> "$TEST_TMP/tree/product/tests/beta.bats"
  write_story "$TEST_TMP/story.md" '### File List

- `product/tests/beta.bats`'
  run_runner --story-file "$TEST_TMP/story.md" --code-tree "$TEST_TMP/tree" --require-story-scope
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tree/product/tests/beta.bats" ]
}

# --- Bounded execution: --require-story-scope ---------------------------

@test "required scope: a narrowed run behaves like the default scoped run" {
  make_unit alpha
  write_story "$TEST_TMP/story.md" '### File List

- `src/alpha.sh`'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 0 ]
  [ "$(recorded_command)" = "bats $TEST_TMP/tests/alpha.bats" ]
  jq -e '.skipped == false' "$WORKDIR/execution-evidence.json" >/dev/null
  [ ! -e "$FULL_MARKER" ]
}

@test "required scope: a story without a File List refuses and never runs the full suite" {
  make_unit alpha
  write_story "$TEST_TMP/story.md" '## Acceptance Criteria'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 3 ]
  [ ! -e "$FULL_MARKER" ]
  [[ "$stderr" == *"File List"* ]]
  jq -e '.skipped == true and (.suites | length == 0)' "$WORKDIR/execution-evidence.json" >/dev/null
}

@test "required scope: an empty File List refuses and never runs the full suite" {
  write_story "$TEST_TMP/story.md" '### File List

## Findings'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 3 ]
  [ ! -e "$FULL_MARKER" ]
}

@test "required scope: a File List with no discoverable tests refuses and never runs the full suite" {
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/src/orphan.sh"
  write_story "$TEST_TMP/story.md" '### File List

- `src/orphan.sh`'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 3 ]
  [ ! -e "$FULL_MARKER" ]
  [[ "$stderr" == *"no story-scoped tests"* ]]
}

@test "required scope: an unreadable story file refuses and never runs the full suite" {
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/no-such-story.md" --require-story-scope
  [ "$status" -eq 3 ]
  [ ! -e "$FULL_MARKER" ]
}

@test "required scope: a refusal replaces earlier evidence so it cannot be reused" {
  printf '{"tier":"tier_1","skipped":false,"suites":[{"name":"tier_1"}]}\n' \
    > "$WORKDIR/execution-evidence.json"
  write_story "$TEST_TMP/story.md" '## Acceptance Criteria'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 3 ]
  jq -e '.skipped == true' "$WORKDIR/execution-evidence.json" >/dev/null
}

@test "required scope: an enabled bridge is not called because it cannot be narrowed" {
  make_unit alpha
  write_story "$TEST_TMP/story.md" '### File List

- `src/alpha.sh`'
  printf '#!/usr/bin/env bash\ntouch %s\nexit 0\n' "$BRIDGE_MARKER" > "$TEST_TMP/bridge.sh"
  chmod +x "$TEST_TMP/bridge.sh"
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  printf 'test_execution_bridge:\n  bridge_enabled: true\n  run_tests_path: %s\n' \
    "$TEST_TMP/bridge.sh" >> "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 3 ]
  [ ! -e "$BRIDGE_MARKER" ]
  [ ! -e "$FULL_MARKER" ]
}

@test "required scope: a tier with a different runner is recorded as skipped, not run" {
  make_unit alpha
  write_story "$TEST_TMP/story.md" '### File List

- `src/alpha.sh`'
  cat > "$TEST_TMP/project-config.yaml" <<EOF
project_root: ${TEST_TMP}
project_path: ${TEST_TMP}
test_execution:
  tier_1:
    placement: local
    command: "touch ${FULL_MARKER} && bats ${TEST_TMP}/all-tests/"
    timeout_seconds: 30
  tier_2:
    placement: local
    command: "touch ${OTHER_MARKER} && pytest -q"
    timeout_seconds: 30
EOF
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 0 ]
  [ ! -e "$FULL_MARKER" ]
  [ ! -e "$OTHER_MARKER" ]
  jq -e '.suites[0].command == "bats '"$TEST_TMP"'/tests/alpha.bats"' "$WORKDIR/execution-evidence.json" >/dev/null
  jq -e '.suites[1].skip_reason | test("narrow")' "$WORKDIR/execution-evidence.json" >/dev/null
}

@test "required scope: refuses when no active tier can be narrowed" {
  make_unit alpha
  write_story "$TEST_TMP/story.md" '### File List

- `src/alpha.sh`'
  cat > "$TEST_TMP/project-config.yaml" <<EOF
project_root: ${TEST_TMP}
project_path: ${TEST_TMP}
test_execution:
  tier_1:
    placement: local
    command: "touch ${OTHER_MARKER} && pytest -q"
    timeout_seconds: 30
EOF
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope
  [ "$status" -eq 3 ]
  [ ! -e "$OTHER_MARKER" ]
}

@test "required scope: the flag without --story-file is a caller error" {
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --require-story-scope
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"requires --story-file"* ]]
  [ ! -e "$FULL_MARKER" ]
}

@test "required scope: the flag outside the local context is a caller error" {
  make_unit alpha
  write_story "$TEST_TMP/story.md" '### File List

- `src/alpha.sh`'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md" --require-story-scope --context ci_pre_merge
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"local context"* ]]
  [ ! -e "$FULL_MARKER" ]
}

@test "default mode keeps its documented full-suite fallback when no File List exists" {
  write_story "$TEST_TMP/story.md" '## Acceptance Criteria'
  write_full_suite_config "$TEST_TMP/project-config.yaml"
  run_runner --story-file "$TEST_TMP/story.md"
  [ "$status" -eq 0 ]
  [ -e "$FULL_MARKER" ]
}

@test "the QA review's local-tier run requires story scope" {
  local skill="$SCRIPTS_DIR/../skills/gaia-qa-tests/SKILL.md"
  awk '/qa-test-runner.sh/{f=1} f{print} f&&/```/{exit}' "$skill" | grep -q -- '--require-story-scope'
}
