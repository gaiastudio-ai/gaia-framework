#!/usr/bin/env bats
# test-automate-check-merged.bats
#
# /gaia-test-automate --check-merged runs the tests a merged story lists against
# a pinned checkout, without changing it, and writes execution evidence and a
# report that name the checkout's full head commit. The merged checkout is a
# temporary git repository; outputs go to a directory next to it.
#
# The scripts are called by path, so a missing script fails these tests with
# exit 127. No test here is skipped.

load 'test_helper.bash'

setup() {
  common_setup
  unset REVIEW_GATE_PROOF_OF_EXECUTION
  CHECK="$SCRIPTS_DIR/../skills/gaia-test-automate/scripts/subcmd-check-merged.sh"
  RUNNER="$SCRIPTS_DIR/review-common/qa-test-runner.sh"
  GATE="$SCRIPTS_DIR/review-gate.sh"
  export GAIA_STATE_DIR="$TEST_TMP/state"
  export IMPLEMENTATION_ARTIFACTS="$TEST_TMP/impl"
  KEY="E1-S1"
  TREE="$TEST_TMP/tree"
  OUT="$TEST_TMP/out"
  STORY="$IMPLEMENTATION_ARTIFACTS/${KEY}-demo.md"
  CONFIG="$TEST_TMP/project-config.yaml"
  RAN="$TEST_TMP/ran"
  mkdir -p "$GAIA_STATE_DIR" "$IMPLEMENTATION_ARTIFACTS" "$TREE/src" "$TREE/tests" "$RAN"

  printf 'exit 0\n' > "$TREE/src/alpha.sh"
  printf '*.ignored\n' > "$TREE/.gitignore"
  _bats_file listed "touch '$RAN/listed'"
  # Matches the stem of the listed source file, but is not listed itself.
  _bats_file alpha-extra "touch '$RAN/alpha-extra'"
  git -C "$TREE" init -q
  git -C "$TREE" config user.email t@example.com
  git -C "$TREE" config user.name t
  git -C "$TREE" config commit.gpgsign false
  _commit base
  _story '- `src/alpha.sh`' '- `tests/listed.bats`'
  _config
}
teardown() { common_teardown; }

# _bats_file <stem> <body>: one test in the tree. The @test line is written by
# printf so that the outer run does not count it.
_bats_file() {
  { printf '#!/usr/bin/env bats\n'
    printf '%s\n' "@test \"$1\" {" "$2" '}'; } > "$TREE/tests/$1.bats"
}

_commit() {
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm "$1"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
}

_story() { # _story <File List line>...
  {
    printf '%s\n' '---' "template: 'story'" "key: \"$KEY\"" 'status: review' '---' '' "# Story: $KEY" '' '### File List' ''
    [ $# -eq 0 ] || printf '%s\n' "$@"
    printf '%s\n' '' '## Review Gate' '' '| Review | Status | Report |' '|---|---|---|' \
      '| Code Review | UNVERIFIED | — |' '| QA Tests | UNVERIFIED | — |' \
      '| Security Review | UNVERIFIED | — |' '| Test Automation | UNVERIFIED | — |' \
      '| Test Review | UNVERIFIED | — |' '| Performance Review | UNVERIFIED | — |'
  } > "$STORY"
}

_config() {
  cat > "$CONFIG" <<YAML
project_path: tree
test_execution:
  tier_1:
    placement: local
    command: "touch $RAN/full-suite && bats tests/"
    timeout_seconds: 60
YAML
}

_check() { # _check [extra args]
  run bash "$CHECK" "$KEY" --commit "$HEAD_X" --code-tree "$TREE" --story-file "$STORY" \
    --config "$CONFIG" --out-dir "$OUT" "$@"
}

_evidence() { printf '%s' "$OUT/${KEY}-${1:-$HEAD_X}-check-merged-evidence.json"; }
_report() { printf '%s' "$OUT/${KEY}-${1:-$HEAD_X}-check-merged-report.md"; }

_gate() { # _gate <verdict>
  run bash "$GATE" update --story "$KEY" --gate "Test Automation" --verdict "$1" \
    --sha "$HEAD_X" --repo "$TREE" --report "$(_report)" --execution-evidence "$(_evidence)"
}

# Every file of the tree with its content, ignored ones included, plus git's view.
_tree_state() {
  ( cd "$TREE" && find . -path ./.git -prune -o -type f -exec cksum {} + | LC_ALL=C sort )
  git -C "$TREE" status --porcelain --ignored --untracked-files=all
  git -C "$TREE" rev-parse HEAD
}

_exit_is() {
  [ "$status" -eq "$1" ] || { printf 'exit %s, expected %s: %s\n' "$status" "$1" "$output" >&2; return 1; }
}

# No PASSED can be recorded from what the mode left behind.
_not_eligible() {
  [ -f "$(_report)" ]
  cp "$STORY" "$TEST_TMP/story.before"
  _gate PASSED
  _exit_is 1
  cmp "$STORY" "$TEST_TMP/story.before"
}

# ---------- what runs, and what is written ----------

@test "check-merged: runs only the listed test file and names the full head" {
  _check
  _exit_is 0
  [ -e "$RAN/listed" ]
  [ ! -e "$RAN/alpha-extra" ]
  [ ! -e "$RAN/full-suite" ]
  [ "$(jq -r .head_sha "$(_evidence)")" = "$HEAD_X" ]
  [ "$(jq -r '.suites[0].pass_count' "$(_evidence)")" = 1 ]
  [ "$(jq -r '.skipped' "$(_evidence)")" = false ]
  grep -qF "$HEAD_X" "$(_report)"
  grep -qF 'tests/listed.bats' "$(_report)"
  grep -qF "$KEY" "$(_report)"
}

@test "check-merged: its evidence and report record a Test Automation PASSED at that head" {
  _check
  _exit_is 0
  # The mode itself never writes the row.
  grep -qF '| Test Automation | UNVERIFIED |' "$STORY"
  _gate PASSED
  _exit_is 0
  local row
  row="$(grep -F '| Test Automation | PASSED |' "$STORY")"
  [[ "$row" == *"| $HEAD_X |"* ]]
}

@test "check-merged: earlier evidence is refused once the row commit moved on" {
  _check
  _exit_is 0
  local old="$HEAD_X"
  printf 'exit 1\n' > "$TREE/src/alpha.sh"
  _commit next
  run bash "$GATE" update --story "$KEY" --gate "Test Automation" --verdict PASSED --sha "$HEAD_X" \
    --repo "$TREE" --report "$(_report "$old")" --execution-evidence "$(_evidence "$old")"
  _exit_is 1
  [[ "$output" == *"$old"* ]]
  [[ "$output" == *"$HEAD_X"* ]]
  # A new check writes its own files and keeps the earlier ones.
  _check
  _exit_is 0
  [ -f "$(_evidence "$old")" ]
  [ -f "$(_evidence)" ]
}

@test "check-merged: the code tree is unchanged afterwards" {
  printf 'cache\n' > "$TREE/kept.ignored"
  _tree_state > "$TEST_TMP/before"
  _check
  _exit_is 0
  _tree_state > "$TEST_TMP/after"
  cmp "$TEST_TMP/before" "$TEST_TMP/after"
}

@test "check-merged: a short --commit is accepted and the outputs carry the full one" {
  _check --commit "${HEAD_X:0:10}"
  _exit_is 0
  [ "$(jq -r .head_sha "$(_evidence)")" = "$HEAD_X" ]
}

@test "check-merged: the evidence uses only fields the schema declares" {
  _check
  _exit_is 0
  local schema="$SCRIPTS_DIR/../schemas/execution-evidence.schema.json"
  jq -e --slurpfile s "$schema" '(keys - ($s[0].properties | keys)) == []' "$(_evidence)"
  jq -e --slurpfile s "$schema" '. as $e | $s[0].required | all(. as $k | $e | has($k))' "$(_evidence)"
  jq -e '.properties.head_sha.pattern == "^[0-9a-f]{40}$"' "$schema"
  jq -e '.required | index("head_sha") == null' "$schema"
}

@test "check-merged: an enabled Test Execution Bridge is not used and does not block the check" {
  printf '#!/bin/sh\ntouch "%s/bridge"\n' "$RAN" > "$TEST_TMP/bridge.sh"
  chmod +x "$TEST_TMP/bridge.sh"
  printf 'test_execution_bridge:\n  bridge_enabled: true\n  run_tests_path: %s\n' "$TEST_TMP/bridge.sh" >> "$CONFIG"
  _check
  _exit_is 0
  [ ! -e "$RAN/bridge" ]
  [ -e "$RAN/listed" ]
  [ "$(jq -r .bridge_used "$(_evidence)")" = false ]
}

# ---------- nothing to run ----------

@test "check-merged: a File List with only source files gives no eligible evidence and says why" {
  _story '- `src/alpha.sh`'
  _check
  _exit_is 3
  [ ! -e "$RAN/alpha-extra" ]
  [ ! -e "$RAN/listed" ]
  grep -qF 'names no test file' "$(_report)"
  _not_eligible
}

@test "check-merged: an empty File List gives no eligible evidence and says why" {
  _story
  _check
  _exit_is 3
  grep -qiF 'no File List entries' "$(_report)"
  _not_eligible
}

@test "check-merged: a refused rerun replaces earlier eligible evidence" {
  _check
  _exit_is 0
  _story '- `src/alpha.sh`'
  _check
  _exit_is 3
  _not_eligible
}

@test "check-merged: a listed test file with no tests is not a pass" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/listed.bats"
  _commit empty
  _check
  _exit_is 3
  grep -qF 'no test was executed' "$(_report)"
  _not_eligible
}

@test "check-merged: a listed test file whose tests are all skipped is not a pass" {
  _bats_file listed 'skip "not here"'
  _commit skipped
  _check
  _exit_is 3
  grep -qF 'no test was executed' "$(_report)"
  _not_eligible
}

# Put $TEST_TMP/bin first on PATH for the test command. The runner restores the
# path bats was started with, so that is the one to change.
_use_fake_bats() {
  chmod +x "$TEST_TMP/bin/bats"
  export BATS_SAVED_PATH="$TEST_TMP/bin:${BATS_SAVED_PATH:-$PATH}"
}

# _failing_bats [quiet]: use a bats that runs the real one and then exits 1, as bats does on some hosts when a file holds no test. With
# "quiet" the TAP plan is dropped as well, so no line tells what ran.
_failing_bats() {
  local real
  real="$(PATH="${BATS_SAVED_PATH:-$PATH}" command -v bats)"
  mkdir -p "$TEST_TMP/bin"
  { printf '#!/bin/sh\n'
    if [ "${1:-}" = quiet ]; then
      printf '"%s" "$@" | grep -v "^1\\.\\."\n' "$real"
    else
      printf '"%s" "$@"\n' "$real"
    fi
    printf 'exit 1\n'; } > "$TEST_TMP/bin/bats"
  _use_fake_bats
}

# The check ends without evidence although the test command itself failed.
_nothing_executed() {
  _check
  _exit_is 3
  [[ "$output" == *"exit code 1"* ]]
  grep -qF 'no test was executed' "$(_report)"
  grep -qF '0 passed, 0 failed' "$(_report)"
  [ "$(jq 'has("head_sha")' "$(_evidence)")" = false ]
  _not_eligible
}

@test "check-merged: an empty test file is not a failed test when bats exits non-zero for it" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/listed.bats"
  _commit empty
  _failing_bats
  _nothing_executed
}

@test "check-merged: an empty test file is not a failed test when bats exits non-zero without a plan" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/listed.bats"
  _commit empty
  _failing_bats quiet
  _nothing_executed
}

@test "check-merged: all tests skipped is not a failed test when bats exits non-zero" {
  _bats_file listed 'skip "not here"'
  _commit skipped
  _failing_bats
  _nothing_executed
}

@test "check-merged: a non-zero exit after an executed test still fails the check" {
  _failing_bats
  _check
  _exit_is 2
  _not_eligible
}

@test "check-merged: a test run that times out before any result still fails the check" {
  mkdir -p "$TEST_TMP/bin"
  printf '#!/bin/sh\nexec sleep 5\n' > "$TEST_TMP/bin/bats"
  _use_fake_bats
  sed 's/timeout_seconds: 60/timeout_seconds: 1/' "$CONFIG" > "$TEST_TMP/short.yaml"
  _check --config "$TEST_TMP/short.yaml"
  _exit_is 2
  _not_eligible
}

@test "check-merged: skipped tests are not counted as executed" {
  { printf '#!/usr/bin/env bats\n'
    printf '%s\n' '@test "runs" { true; }' '@test "skips" { skip "x"; }'; } > "$TREE/tests/listed.bats"
  _commit mixed
  _check
  _exit_is 0
  [ "$(jq -r '.suites[0].pass_count' "$(_evidence)")" = 1 ]
}

@test "check-merged: a listed test that is absent, untracked, outside the tree or not a bats file refuses the whole check" {
  printf 'outside\n' > "$TEST_TMP/outside.bats"
  printf 'x\n' > "$TREE/tests/web.test.ts"
  printf 'x\n' > "$TREE/tests/web.spec.ts"
  _commit web
  # Present on disk but not part of the commit.
  printf 'tests/loose.bats\n' >> "$TREE/.git/info/exclude"
  _bats_file loose "touch '$RAN/loose'"
  local entry
  for entry in tests/gone.bats tests/loose.bats ../outside.bats "$TEST_TMP/outside.bats" tests/web.test.ts tests/web.spec.ts; do
    _story '- `tests/listed.bats`' "- \`$entry\`"
    _check
    _exit_is 3
    grep -qF "$entry" "$(_report)"
    [ ! -e "$RAN/listed" ]
    [ ! -e "$RAN/loose" ]
    _not_eligible
  done
}

# ---------- wrong or dirty tree ----------

@test "check-merged: a tree at another commit is refused, naming both, and nothing is written" {
  local asked="$HEAD_X"
  printf 'exit 1\n' > "$TREE/src/alpha.sh"
  _commit next
  _check --commit "$asked"
  _exit_is 1
  [[ "$output" == *"$asked"* ]]
  [[ "$output" == *"$HEAD_X"* ]]
  [ ! -e "$OUT" ]
  [ ! -e "$RAN/listed" ]
}

@test "check-merged: a commit the tree does not know is refused, naming it and the tree head" {
  local unknown=1111111111111111111111111111111111111111
  _check --commit "$unknown"
  _exit_is 1
  [[ "$output" == *"$unknown"* ]]
  [[ "$output" == *"$HEAD_X"* ]]
  [ ! -e "$OUT" ]
}

@test "check-merged: a tree with a changed tracked file is refused before anything runs" {
  printf 'exit 2\n' > "$TREE/src/alpha.sh"
  _check
  _exit_is 1
  [[ "$output" == *"src/alpha.sh"* ]]
  [ ! -e "$OUT" ]
  [ ! -e "$RAN/listed" ]
}

@test "check-merged: a tree with an untracked file is refused and the file is kept" {
  printf 'new\n' > "$TREE/new.txt"
  _check
  _exit_is 1
  [[ "$output" == *"new.txt"* ]]
  [ ! -e "$OUT" ]
  [ -e "$TREE/new.txt" ]
}

@test "check-merged: outputs inside the code tree are refused and create nothing there" {
  _check --out-dir "$TREE/build/out"
  _exit_is 1
  [ ! -e "$TREE/build" ]
  ln -s "$TREE" "$TEST_TMP/link"
  _check --out-dir "$TEST_TMP/link/build/out"
  _exit_is 1
  [ ! -e "$TREE/build" ]
}

@test "check-merged: a story file of another story, a subdirectory or a plain directory is refused" {
  sed 's/key: "E1-S1"/key: "E1-S2"/' "$STORY" > "$TEST_TMP/other.md"
  _check --story-file "$TEST_TMP/other.md"
  _exit_is 1
  [[ "$output" == *"E1-S2"* ]]
  _check --code-tree "$TREE/src"
  _exit_is 1
  _check --code-tree "$TEST_TMP/impl"
  _exit_is 1
  [ ! -e "$OUT" ]
}

# ---------- failing tests, and tests that touch the tree ----------

@test "check-merged: a failing listed test is recorded, blocks PASSED and lets FAILED be recorded" {
  _bats_file listed 'false'
  _commit red
  _check
  _exit_is 2
  [ "$(jq -r '.suites[0].fail_count' "$(_evidence)")" = 1 ]
  [ "$(jq -r '.suites[0].exit_code' "$(_evidence)")" != 0 ]
  [ "$(jq -r .head_sha "$(_evidence)")" = "$HEAD_X" ]
  _not_eligible
  _gate FAILED
  _exit_is 0
  grep -qF '| Test Automation | FAILED |' "$STORY"
}

# _reports_change <test body> <path>: the check reports the change to <path>.
_reports_change() {
  _bats_file listed "$1"
  _commit "case"
  _check
  _exit_is 3
  [ "$(jq 'has("head_sha")' "$(_evidence)")" = false ]
  grep -qF 'changed the code tree' "$(_report)"
  grep -qF "$2" "$(_report)"
  _not_eligible
}

@test "check-merged: a test that leaves a new file gives no eligible evidence and the file stays" {
  _reports_change "touch '$TREE/left.txt'" left.txt
  [ -e "$TREE/left.txt" ]
}

@test "check-merged: a test that leaves an ignored file gives no eligible evidence and the file stays" {
  _reports_change "touch '$TREE/left.ignored'" left.ignored
  [ -e "$TREE/left.ignored" ]
}

@test "check-merged: a test that changes an ignored file gives no eligible evidence" {
  printf 'v1\n' > "$TREE/old.ignored"
  _reports_change "echo v2 > '$TREE/old.ignored'" old.ignored
  [ "$(cat "$TREE/old.ignored")" = v2 ]
}

@test "check-merged: a test that takes a tracked file away gives no eligible evidence and it is not restored" {
  _reports_change "mv '$TREE/src/alpha.sh' '$TEST_TMP/taken.sh'" src/alpha.sh
  [ ! -e "$TREE/src/alpha.sh" ]
}

@test "check-merged: a test that moves the tree's head gives no eligible evidence" {
  local before
  _bats_file listed "git -C '$TREE' commit -q --allow-empty -m moved"
  _commit mover
  before="$HEAD_X"
  _check
  _exit_is 3
  [ "$(git -C "$TREE" rev-parse HEAD)" != "$before" ]
  grep -qF 'changed the code tree' "$(_report)"
  _not_eligible
}

# ---------- the runner behind it ----------

_runner() { # _runner <code tree> [extra args]
  local tree="$1"; shift
  run bash "$RUNNER" --story-key "$KEY" --workdir "$TEST_TMP/w" --config "$CONFIG" --context local \
    --story-file "$STORY" --code-tree "$tree" "$@"
}

@test "runner: --listed-tests-only needs --require-story-scope and --code-tree" {
  _runner "$TREE" --listed-tests-only
  _exit_is 1
  [[ "$output" == *"--listed-tests-only requires"* ]]
  run bash "$RUNNER" --story-key "$KEY" --workdir "$TEST_TMP/w" --config "$CONFIG" --context local \
    --story-file "$STORY" --require-story-scope --listed-tests-only
  _exit_is 1
  [[ "$output" == *"--listed-tests-only requires"* ]]
}

@test "runner: names the head of the code tree, and the default scope still discovers tests" {
  _runner "$TREE" --require-story-scope
  _exit_is 0
  [ "$(jq -r .head_sha "$TEST_TMP/w/execution-evidence.json")" = "$HEAD_X" ]
  [ -e "$RAN/alpha-extra" ]
}

@test "runner: a skipped run and a code tree outside git name no commit" {
  _story
  _runner "$TREE" --require-story-scope
  _exit_is 3
  [ "$(jq 'has("head_sha")' "$TEST_TMP/w/execution-evidence.json")" = false ]
  mkdir -p "$TEST_TMP/plain/tests"
  cp "$TREE/tests/listed.bats" "$TEST_TMP/plain/tests/"
  _story '- `tests/listed.bats`'
  _runner "$TEST_TMP/plain" --require-story-scope
  _exit_is 0
  [ "$(jq 'has("head_sha")' "$TEST_TMP/w/execution-evidence.json")" = false ]
}

@test "runner: a bats run with an empty plan reports zero tests in every mode" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/listed.bats"
  _story '- `tests/listed.bats`'
  _runner "$TREE" --require-story-scope
  _exit_is 0
  [ "$(jq -r '.suites[0].pass_count' "$TEST_TMP/w/execution-evidence.json")" = 0 ]
}

# ---------- documentation ----------

@test "docs: the skill and the command page describe the mode and the commit rule" {
  local skill="$SCRIPTS_DIR/../skills/gaia-test-automate/SKILL.md"
  local page="$SCRIPTS_DIR/../../../documentation/commands/gaia-test-automate.html"
  local section
  section="$(awk '/^### `--check-merged` sub-command$/{on=1; print; next} on && /^##+ /{on=0} on' "$skill")"
  grep -qF 'subcmd-check-merged.sh' <<<"$section"
  grep -qF 'head_sha' <<<"$section"
  grep -qF 'Approving a plan is not a PASSED' <<<"$section"
  grep -qF 'REVIEW_GATE_PROOF_OF_EXECUTION=off' <<<"$section"
  grep -qF -- '--check-merged' "$page"
}
