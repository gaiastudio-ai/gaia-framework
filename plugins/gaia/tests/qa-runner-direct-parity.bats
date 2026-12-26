#!/usr/bin/env bats
# qa-runner-direct-parity.bats — the QA and Test Automation runner must give
# the same pass and fail counts as a direct bats run of the same test files.
#
# The runner loads the shared paths helper for its own lookups (through the
# heavy-reviewer slot helper, when no state directory is given). The helper
# exports its resolved directories and a "loaded" marker. When that marker
# reaches the spawned suite, every script under test that loads the helper
# skips its own resolution and works against the caller's project instead of
# the test's fixture project, so tests that pass in a direct run fail under the
# runner. Each test here runs one fixture test file directly and once through
# the runner, and compares the counts.

load 'test_helper'

bats_require_minimum_version 1.5.0

RUNNER="$BATS_TEST_DIRNAME/../scripts/review-common/qa-test-runner.sh"
PATHS_HELPER="$BATS_TEST_DIRNAME/../scripts/lib/gaia-paths.sh"

setup() {
  common_setup
  [ -f "$RUNNER" ] || { echo "runner not found: $RUNNER" >&2; return 1; }
  [ -f "$PATHS_HELPER" ] || { echo "paths helper not found: $PATHS_HELPER" >&2; return 1; }
  unset GAIA_STATE_DIR GAIA_CONFIG_DIR GAIA_ARTIFACTS_DIR GAIA_MEMORY_DIR \
    GAIA_CUSTOM_DIR GAIA_KNOWLEDGE_DIR GAIA_CHECKPOINT_DIR MEMORY_PATH \
    CHECKPOINT_PATH _GAIA_PATHS_LOADED 2>/dev/null || true

  # A made-up story key, built at run time.
  KEY="E$((RANDOM % 900 + 100))-S$((RANDOM % 900 + 100))"

  # Physical paths: the paths helper resolves symlinks (macOS /var -> /private/var).
  TEST_TMP="$(cd "$TEST_TMP" && pwd -P)"
  # The caller's project: where the runner's own lookups resolve. Its state
  # directory takes the reviewer slot, so no real slot is ever held.
  CALLER="$TEST_TMP/caller"
  mkdir -p "$CALLER/.gaia/state" "$CALLER/.gaia/config"
  # The code tree under test, with one fixture test file.
  TREE="$TEST_TMP/tree"
  mkdir -p "$TREE/tests" "$TREE/.gaia/state"
  write_fixture_tests
  write_story
  write_config
  commit_tree
  WORKDIR="$TEST_TMP/run"
  mkdir -p "$WORKDIR"
}
teardown() { common_teardown; }

# The fixture's first test does what a script under test does: it loads the
# paths helper for its own project and expects its own state directory.
# The test keyword is built from a variable so that this file's own parser does
# not take the fixture's tests for its own.
write_fixture_tests() {
  local at="@"
  cat > "$TREE/tests/parity-fixture.bats" <<EOF
#!/usr/bin/env bats
${at}test "fixture: the paths helper resolves the fixture's own state directory" {
  CLAUDE_PROJECT_ROOT="$TREE"
  export CLAUDE_PROJECT_ROOT
  . "$PATHS_HELPER"
  [ "\$GAIA_STATE_DIR" = "$TREE/.gaia/state" ]
}
${at}test "fixture: a test that depends on nothing" {
  true
}
EOF
}

write_story() {
  STORY="$TEST_TMP/story.md"
  cat > "$STORY" <<EOF
---
key: "$KEY"
---
# Story

### File List

- \`tests/parity-fixture.bats\`
EOF
}

write_config() {
  CONFIG="$TEST_TMP/project-config.yaml"
  cat > "$CONFIG" <<EOF
project_root: $TREE
project_path: $TREE
test_execution:
  tier_1:
    placement: local
    command: "bats tests/"
    timeout_seconds: 120
EOF
}

# The listed-tests call form runs only files of the code tree's current commit.
commit_tree() {
  git -C "$TREE" init -q
  git -C "$TREE" add -A
  git -C "$TREE" -c user.name=fixture -c user.email=fixture@example.invalid \
    -c commit.gpgsign=false commit -q -m fixture
}

# Print "<passed> <failed>" from the TAP output of a direct bats run.
direct_counts() {
  local out
  out="$(cd "$TREE" && env CLAUDE_PROJECT_ROOT="$CALLER" bats tests/parity-fixture.bats 2>&1)" || true
  printf '%s %s\n' "$(printf '%s\n' "$out" | grep -c '^ok ')" \
    "$(printf '%s\n' "$out" | grep -c '^not ok ')"
}

# Print "<passed> <failed>" from the runner's execution evidence.
runner_counts() {
  jq -r '[([.suites[].pass_count] | add // 0), ([.suites[].fail_count] | add // 0)] | join(" ")' \
    "$WORKDIR/execution-evidence.json"
}

@test "direct run: the fixture passes in full (premise)" {
  [ "$(direct_counts)" = "2 0" ]
}

@test "Test Automation call form gives the same counts as a direct run" {
  local direct
  direct="$(direct_counts)"
  [ "$direct" = "2 0" ]

  run --separate-stderr env CLAUDE_PROJECT_ROOT="$CALLER" "$RUNNER" \
    --story-key "$KEY" --workdir "$WORKDIR" --config "$CONFIG" --context local \
    --story-file "$STORY" --require-story-scope --listed-tests-only \
    --code-tree "$TREE"
  echo "runner status: $status; counts: $(runner_counts 2>&1); stderr: $stderr"
  [ -f "$WORKDIR/execution-evidence.json" ]
  [ "$(runner_counts)" = "$direct" ]
  [ "$status" -eq 0 ]
}

@test "QA call form gives the same counts as a direct run" {
  local direct
  direct="$(direct_counts)"
  [ "$direct" = "2 0" ]

  run --separate-stderr bash -c 'cd "$1" && shift && exec env "$@"' _ "$TREE" \
    CLAUDE_PROJECT_ROOT="$CALLER" "$RUNNER" \
    --story-key "$KEY" --workdir "$WORKDIR" --config "$CONFIG" \
    --story-file "$STORY" --require-story-scope
  echo "runner status: $status; counts: $(runner_counts 2>&1); stderr: $stderr"
  [ -f "$WORKDIR/execution-evidence.json" ]
  [ "$(runner_counts)" = "$direct" ]
  [ "$status" -eq 0 ]
}

@test "the spawned suite does not see the paths helper's loaded marker or directories" {
  local at="@"
  cat > "$TREE/tests/parity-fixture.bats" <<EOF
#!/usr/bin/env bats
${at}test "fixture: no paths helper state reaches the suite" {
  [ -z "\${_GAIA_PATHS_LOADED:-}" ]
  [ -z "\${GAIA_STATE_DIR:-}" ]
  [ -z "\${GAIA_CONFIG_DIR:-}" ]
  [ -z "\${GAIA_MEMORY_DIR:-}" ]
  [ -z "\${MEMORY_PATH:-}" ]
  [ -z "\${CHECKPOINT_PATH:-}" ]
}
EOF
  commit_tree
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$CALLER" "$RUNNER" \
    --story-key "$KEY" --workdir "$WORKDIR" --config "$CONFIG" --context local \
    --story-file "$STORY" --require-story-scope --listed-tests-only \
    --code-tree "$TREE"
  echo "runner status: $status; counts: $(runner_counts 2>&1); stderr: $stderr"
  [ "$(runner_counts)" = "1 0" ]
}
