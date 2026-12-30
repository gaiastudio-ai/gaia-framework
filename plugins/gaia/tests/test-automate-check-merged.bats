#!/usr/bin/env bats
# test-automate-check-merged.bats
#
# /gaia-test-automate --check-merged runs the tests a merged story lists against
# a pinned checkout, without changing it, and writes execution evidence and a
# report that name the checkout's full head commit. The merged checkout is a
# temporary git repository; outputs go to a directory next to it.
#
# Tests that need the go command are in test-automate-check-merged-go.bats, what both
# files share is in test-automate-check-merged.bash.
#
# The scripts are called by path, so a missing script fails these tests with
# exit 127. No test here is skipped.
#
# Tested scripts: skills/gaia-test-automate/scripts/subcmd-check-merged.sh,
# scripts/review-common/qa-test-runner.sh and scripts/review-gate.sh.

load 'test_helper.bash'
load 'test-automate-check-merged.bash'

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
  [[ "$row" == *"| $HEAD_X |"* ]] || return 1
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
  [[ "$output" == *"$old"* ]] || return 1
  [[ "$output" == *"$HEAD_X"* ]] || return 1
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
  [[ "$output" == *"exit code 1"* ]] || return 1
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
  done
  _not_eligible
}

# ---------- wrong or dirty tree ----------

@test "check-merged: a tree at another commit is refused, naming both, and nothing is written" {
  local asked="$HEAD_X"
  printf 'exit 1\n' > "$TREE/src/alpha.sh"
  _commit next
  _check --commit "$asked"
  _exit_is 1
  [[ "$output" == *"$asked"* ]] || return 1
  [[ "$output" == *"$HEAD_X"* ]] || return 1
  [ ! -e "$OUT" ]
  [ ! -e "$RAN/listed" ]
}

@test "check-merged: a commit the tree does not know is refused, naming it and the tree head" {
  local unknown=1111111111111111111111111111111111111111
  _check --commit "$unknown"
  _exit_is 1
  [[ "$output" == *"$unknown"* ]] || return 1
  [[ "$output" == *"$HEAD_X"* ]] || return 1
  [ ! -e "$OUT" ]
}

@test "check-merged: a tree with a changed tracked file is refused before anything runs" {
  printf 'exit 2\n' > "$TREE/src/alpha.sh"
  _check
  _exit_is 1
  [[ "$output" == *"src/alpha.sh"* ]] || return 1
  [ ! -e "$OUT" ]
  [ ! -e "$RAN/listed" ]
}

@test "check-merged: a tree with an untracked file is refused and the file is kept" {
  printf 'new\n' > "$TREE/new.txt"
  _check
  _exit_is 1
  [[ "$output" == *"new.txt"* ]] || return 1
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
  [[ "$output" == *"E1-S2"* ]] || return 1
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
  [[ "$output" == *"--listed-tests-only requires"* ]] || return 1
  run bash "$RUNNER" --story-key "$KEY" --workdir "$TEST_TMP/w" --config "$CONFIG" --context local \
    --story-file "$STORY" --require-story-scope --listed-tests-only
  _exit_is 1
  [[ "$output" == *"--listed-tests-only requires"* ]] || return 1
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

# ---------- tests of other runners ----------

@test "check-merged: a listed vitest test runs with vitest from its package folder and backs a PASSED" {
  _js_project
  _check
  _exit_is 0
  [ "$(wc -l < "$RAN/js.log" | tr -d ' ')" = 1 ]
  grep -qF "vitest|$(cd "$TREE" && pwd -P)/web|" "$RAN/js.log"
  grep -qF -- '--cache=false' "$RAN/js.log"
  jq -e '.suites | length == 1' "$(_evidence)"
  jq -e '.suites[0] | .name == "vitest" and .exit_code == 0 and .pass_count == 2 and .fail_count == 0 and .skip_count == 1' "$(_evidence)"
  jq -e '.suites[0].command | startswith("vitest run ") and contains("web/src/add.test.ts")' "$(_evidence)"
  jq -e '.suites[0].files | length == 1 and .[0].pass_count == 2 and .[0].skipped_tests[0].name == "later"' "$(_evidence)"
  [ "$(jq -r .head_sha "$(_evidence)")" = "$HEAD_X" ]
  _gate PASSED
  _exit_is 0
}

@test "check-merged: a project that always measures coverage gets a pass and a clean checkout" {
  _js_project
  _js_runner jest web
  _js_file web/src/add.test.ts 'pass adds' coverage
  printf 'coverage/\n' >> "$TREE/.gitignore"
  _commit coverage
  local runner
  for runner in vitest jest; do
    _config_js "cd web && npx $runner"
    _check
    _exit_is 0
    [ ! -e "$TREE/web/coverage" ]
    [ "$(jq -r '.suites[0] | "\(.name) \(.exit_code)"' "$(_evidence)")" = "$runner 0" ]
  done
}

@test "check-merged: the test command of the owning stack wins over a tier" {
  _js_project
  _js_runner jest
  _config_js 'npx vitest run' '  - name: web' '    language: typescript' '    paths:' '      - "web/**"' '    test_cmd: "npx jest"'
  _check
  _exit_is 0
  grep -q '^jest|' "$RAN/js.log"
  ! grep -q '^vitest|' "$RAN/js.log" || return 1
  grep -qF -- '--runTestsByPath' "$RAN/js.log"
  grep -qF -- '--ci' "$RAN/js.log"
  [ "$(jq -r '.suites[0].name' "$(_evidence)")" = jest ]
}

@test "runner: when the command of the owning stack cannot run the file, no tier takes its place" {
  _js_project
  local command stack=('  - name: web' '    language: typescript' '    paths:' '      - "web/**"')
  for command in 'make t' 'STRICT=1 sh all.sh' 'if [ -d x ]; then make t; fi' 'eslint src' 'bats tests'; do
    _config_js 'cd web && npx vitest run' "${stack[@]}" "    test_cmd: \"$command\""
    _pick web/src/add.test.ts
    { [ "$status" -eq 3 ] && [[ "$output" == *'cannot follow the test command of stack web: '*'UNVERIFIED'* ]]; } \
      || { printf 'passed over: %s\n%s\n' "$command" "$output"; return 1; }
    [[ "$output" != *"$command"* ]] || { echo "shown: $command"; return 1; }
    # The reason is the one of the command, not only that no runner was found.
    case "$command" in
      STRICT*) [[ "$output" == *'it sets a variable (STRICT)'* ]] || return 1 ;;
      make*) [[ "$output" == *'could itself run the test'* ]] || return 1 ;;
    esac
  done
  [[ "$output" == *'it does not run vitest or jest'* ]] || return 1
  # A stack without any command leaves the choice to the tiers.
  stack[1]='    language: cobol'
  _config_js 'cd web && npx vitest run' "${stack[@]}"
  _pick web/src/add.test.ts
  _exit_is 0
  [[ "$output" == *'test_execution.tier_1.command' ]] || return 1
}

@test "runner: a .npmrc that changes how npm runs a program is refused, without its value" {
  _js_project
  printf '{"scripts":{"test":"cd web && npx vitest run"}}\n' > "$TREE/package.json"
  local line file command
  # Every form of the line that npm takes, once for a script and once for npx.
  for line in 'node-options=--s3cret' ' "node-options" = s3cret' "'script-shell'=/s3cret" 'a=1\rscript-shell=s3cret' '\357\273\277workspaces=true' \
    'workspaces' 'workspace=s3cret' 'workspace[]=s3cret' 'x=1\nnode-options=s3cret\r' \
    '"node\\u002doptions"="s3cret"' 'script\\-shell=s3cret' 'node-${PART}=s3cret'; do
    printf "$line\n" > "$TREE/web/.npmrc"
    for command in 'cd web && npm test' 'cd web && npx vitest run'; do
      _config_js "$command"
      _pick web/src/add.test.ts
      { [ "$status" -eq 3 ] && [[ "$output" == *'test_execution.tier_1.command: a .npmrc '*'node-options, script-shell or workspaces'* && "$output" != *s3cret* ]]; } \
        || { printf 'not refused: %s, %s\n%s\n' "$line" "$command" "$output"; return 1; }
    done
  done
  # Above the folder of the call; and one that cannot be read.
  mv "$TREE/web/.npmrc" "$TREE/.npmrc"
  _pick web/src/add.test.ts
  _exit_is 3
  rm "$TREE/.npmrc"
  mkdir "$TREE/web/.npmrc"
  _pick web/src/add.test.ts
  _exit_is 3
  rmdir "$TREE/web/.npmrc"
  # What does not reach the call: other settings, a remark, another folder, and
  # one above the code tree.
  printf '%s\n' 'registry=https://example.invalid/' '; node-options=x' '# script-shell=x' 'link-workspace-packages=true' 'workspace-concurrency=1' '//example.invalid/${PART}/:_authToken=${TOKEN}' '@${PART}:registry=https://example.invalid' 'cafile=C:\certs' > "$TREE/web/.npmrc"
  printf 'node-options=x\n' > "$TREE/tests/.npmrc"
  printf 'node-options=x\n' > "$TEST_TMP/.npmrc"
  for command in 'cd web && npm test' 'cd web && npx vitest run'; do
    _config_js "$command"
    _pick web/src/add.test.ts
    _exit_is 0
  done
}

@test "check-merged: a listed test without a configured runner is refused with file, runner and way out" {
  _js_project 'bats tests/'
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`'
  _refuses 'no test runner is configured' 'web/src/add.test.ts' 'vitest or jest' 'test_cmd'
}

@test "check-merged: without a tier for this place the message names the first test and the lines the config needs" {
  _js_project
  _js_file web/src/more.test.ts 'pass more'
  _commit more
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`' '- `web/src/more.test.ts`'
  local stacks='stacks: [{name: web, language: typescript, paths: ["web/**", "tests/**"], test_cmd: "bats tests && cd web && npx vitest run"}]' form tier
  while IFS='|' read -r tier form; do
    printf 'project_path: tree\n%b\n%s\n' "$form" "$stacks" > "$CONFIG"
    _refuses 'listed test web/src/add.test.ts: the project config' 'has no test_execution tier with placement local' \
      'also when a stack names the test command' "'test_execution: / $tier: / placement: local'" || { echo "form: $form"; return 1; }
    # These lines are enough.
    yq -i ".test_execution.$tier.placement = \"local\"" "$CONFIG"
    _check
    _exit_is 0 || { echo "form: $form"; return 1; }
    rm -r "$RAN"; mkdir "$RAN"
  done <<'FORMS'
tier_1|
tier_1|test_execution: {tier_1: {timeout_seconds: 60}}
tier_2|test_execution: {tier_1: {placement: ci-pre-merge, command: "npx vitest run"}}
FORMS
}

@test "check-merged: a command that starts the runner in another folder is told how to cover several folders" {
  _js_project
  local runner call config
  _js_file packages/ds/src/ds.test.ts 'pass ds'
  _commit package
  _story '- `web/src/add.test.ts`' '- `packages/ds/src/ds.test.ts`'
  for runner in vitest jest; do
    call="npx $runner"
    [ "$runner" = jest ] || call="$call run"
    _js_runner "$runner" web
    _js_runner "$runner" packages/ds
    _stack_config <<<"stacks: [{name: web, language: typescript, paths: ['web/**', 'packages/**'], test_cmd: 'cd web && $call'}]"
    _refuses 'listed test packages/ds/src/ds.test.ts' "it starts $runner in a folder that does not hold the file" \
      "One test_cmd may join several folders with &&, for example 'cd apps/a && $call && cd ../b && $call'" \
      'a stack for each package works too' 'set test_cmd of the stack that owns the file' || return 1
    # Both ways out work.
    for config in "{name: web, language: typescript, paths: ['web/**', 'packages/**'], test_cmd: 'cd web && $call && cd ../packages/ds && $call'}" \
      "{name: web, language: typescript, paths: ['web/**'], test_cmd: 'cd web && $call'}, {name: ds, language: typescript, paths: ['packages/**'], test_cmd: 'cd packages/ds && $call'}"; do
      _stack_config <<<"stacks: [$config]"
      _check
      _exit_is 0 || { echo "$config"; return 1; }
      rm -r "$RAN"; mkdir "$RAN"
    done
  done
}

@test "check-merged: the way out for a file that no stack owns is to add its folder to a stack" {
  _js_project
  local other='{name: other, language: typescript, paths: ["other/**"], test_cmd: "npx vitest run"}'
  local way="no stack owns the file: add 'web/src/**' to the paths of a stack and set its test_cmd" command why
  while IFS='|' read -r command why; do
    _config_js "$command" "  - $other"
    _refuses "$why" "$way" || { echo "$command"; return 1; }
    ! grep -qF 'the stack that owns the file' "$(_report)" || { echo "$command"; cat "$(_report)"; return 1; }
    # With an owner the message speaks of that stack.
    _config_js 'bats tests' "  - {name: web, language: typescript, paths: ['web/**'], test_cmd: '$command'}"
    _refuses 'test_cmd of the stack that owns the file' || { echo "owned: $command"; return 1; }
    ! grep -qF 'no stack owns the file' "$(_report)" || return 1
  done <<'COMMANDS'
bats tests|no test runner is configured
cd web && npx vitest run --shard=1/2|cannot follow the test command
cd web && npx vitest run && npx jest|names both vitest and jest
cd tests && npx vitest run|in a folder that does not hold the file
COMMANDS
  # A file at the top is named itself.
  _js_file top.test.ts
  _commit top
  _story '- `top.test.ts`'
  _config_js 'bats tests' "  - $other"
  _refuses "add 'top.test.ts' to the paths of a stack"
}

@test "check-merged: a command that names vitest and jest is refused, not guessed" {
  _js_project 'npx vitest run && npx jest'
  _refuses 'names both vitest and jest' 'web/src/add.test.ts' 'test_cmd'
}

@test "check-merged: a runner that is not installed in the checkout is refused before anything runs" {
  _js_project
  mv "$TREE/web/node_modules" "$TEST_TMP/taken"
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`'
  _refuses 'vitest is not installed' 'web/src/add.test.ts' 'install the packages'
  # It is installed below the folder the command starts in.
  mv "$TEST_TMP/taken" "$TREE/web/node_modules"
  _config_js 'npx vitest run'
  _story '- `web/src/add.test.ts`'
  _refuses 'vitest is not installed' 'in the folder the test command starts in' 'start in the folder that has them'
}

@test "check-merged: an unreadable package.json is refused, naming it" {
  _js_project
  printf '{ broken\n' > "$TREE/web/package.json"
  _commit broken
  _config_js 'cd web && npm test'
  _refuses 'web/package.json' 'not valid JSON' 'web/src/add.test.ts'
}

@test "check-merged: three runners give one suite each and every file runs once" {
  _js_project
  _js_file app/one.spec.tsx 'pass one'
  _js_file app/two.test.js 'pass two' 'pass three'
  printf '{"scripts":{"test":"jest"}}\n' > "$TREE/app/package.json"
  _js_runner jest app
  _commit app
  _config_js 'bats tests && cd web && npx vitest run' '  - name: app' '    language: javascript' '    paths:' '      - "app/**"' '    test_cmd: "cd app && npm test"'
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`' '- `app/one.spec.tsx`' '- `app/two.test.js`' '- `app/one.spec.tsx` again'
  _check
  _exit_is 0
  [ -e "$RAN/listed" ]
  [ "$(wc -l < "$RAN/js.log" | tr -d ' ')" = 3 ]
  [ "$(jq -r '[.suites[] | "\(.name):\(.pass_count):\(.exit_code):\(.files | length)"] | sort | join(" ")' "$(_evidence)")" \
    = 'bats:1:0:1 jest:3:0:2 vitest:2:0:1' ]
  jq -e '[.suites[].command] | unique | length == 3' "$(_evidence)"
  _gate PASSED
  _exit_is 0
}

@test "check-merged: one failing suite among several fails the check and names the test" {
  _js_project
  _js_file web/src/add.test.ts 'pass adds' 'fail subtracts'
  _commit red
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`'
  _check
  _exit_is 2
  [ "$(jq -r '.suites[] | select(.name == "vitest") | .fail_count' "$(_evidence)")" = 1 ]
  grep -qE '^not ok .*subtracts' "$(_report)"
  _not_eligible
}

@test "check-merged: a listed file of which every test was skipped is not hidden by another suite" {
  _js_project
  _js_file web/src/add.test.ts 'skip later'
  _commit skipped
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`'
  _check
  _exit_is 3
  grep -qF 'no test was executed of web/src/add.test.ts' "$(_report)"
  _not_eligible
}

@test "check-merged: an empty .bats file next to a passing suite of another runner is not a pass" {
  _js_project
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/listed.bats"
  _commit empty
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`'
  _check
  _exit_is 3
  grep -qF 'no test was executed in suite bats' "$(_report)"
  _not_eligible
}

@test "check-merged: a listed Python test that no test command runs is refused in every form of line" {
  _js_project
  _py_file tests/test_a.py 'pass test_a'
  _py_file tests/helper.py '=x = 1'
  _py_file tests/conftest.py '=x = 1'
  _commit python
  local line
  for line in '- `tests/test_a.py`' '| tests/test_a.py | new |' '- `tests/test_a.py tests/helper.py`' '- `pytest tests/test_a.py -q tests/conftest.py`'; do
    _story '- `tests/listed.bats`' "$line"
    _refused 'tests/test_a.py' 'pytest'
  done
  _not_eligible
}

@test "check-merged: the gate refuses an empty .bats file next to a passing one and a vitest suite" {
  _js_project
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/empty.bats"
  _commit empty
  _story '- `tests/listed.bats`' '- `tests/empty.bats`' '- `web/src/add.test.ts`'
  _check
  _not_eligible
  [[ "$output" == *"tests/empty.bats"* ]] || return 1
}

@test "check-merged: a report without the listed file, or no report at all, is not a pass" {
  _js_project
  local line
  for line in no-entry no-report; do
    _js_file web/src/add.test.ts 'pass adds' "$line"
    _commit "$line"
    _story '- `tests/listed.bats`' '- `web/src/add.test.ts`'
    _check
    _exit_is 3
    grep -qF 'no test was executed of web/src/add.test.ts' "$(_report)"
    _not_eligible
  done
}

@test "check-merged: a test file that cannot be loaded fails the check with the reason" {
  _js_project
  _js_file web/src/add.test.ts load-error
  _commit broken
  _check
  _exit_is 2
  grep -qF 'Failed to load url ./nope' "$(_report)"
  _not_eligible
}

@test "check-merged: a listed test is found in every form of line, and an unknown one is refused" {
  _js_project
  local n
  for n in 1 2 3 4 5; do _js_file "web/src/l$n.test.ts" "pass l$n"; done
  _commit lines
  _story '- `tests/listed.bats`' '| web/src/l1.test.ts | new |' '- [x] web/src/l2.test.ts' '1. **web/src/l3.test.ts**: new' \
    '- [add](./web//src/l4.test.ts)' 'web/src/../src/l5.test.ts'
  _check
  _exit_is 0
  [ "$(jq -r '[.suites[].name] | join(" ")' "$(_evidence)")" = 'bats vitest' ]
  [ "$(jq -c '[.suites[1].files[] | [(.file | split("/") | last), .pass_count]] | sort' "$(_evidence)")" \
    = '[["l1.test.ts",1],["l2.test.ts",1],["l3.test.ts",1],["l4.test.ts",1],["l5.test.ts",1]]' ]
  mv "$RAN/listed" "$TEST_TMP/seen"
  mv "$RAN/js.log" "$TEST_TMP/seen.log"
  _story '- `tests/listed.bats`' '| web/src/gone.test.ts | new |'
  _refuses 'web/src/gone.test.ts' 'not found in the reviewed commit' 'correct the path'
}

@test "check-merged: a listed test that the story deleted is passed over" {
  _js_project
  _js_file web/src/old.test.ts 'pass old'
  _commit old
  mv "$TREE/web/src/old.test.ts" "$TEST_TMP/old.test.ts"
  _commit deleted
  _story '- `web/src/add.test.ts`' '- `web/src/old.test.ts` (deleted)'
  _check
  _exit_is 0
  [ "$(wc -l < "$RAN/js.log" | tr -d ' ')" = 1 ]
}

@test "check-merged: a test path with a blank and a quote reaches the runner as one argument" {
  _js_project
  _js_file "web/src/it's one.test.ts" 'pass odd'
  _commit odd
  _story "- \`web/src/it's one.test.ts\`"
  _check
  _exit_is 0
  grep -qF "/web/src/it's one.test.ts" "$RAN/js.log"
}

# _settings <path of a config file> <line>...: a config file for the stand-in.
_settings() {
  local path="$TREE/$1"; shift
  mkdir -p "$(dirname "$path")"
  printf '// %s\n' "$@" > "$path"
}

# _ran_in <folder or .>: the last run of a stand-in started in this folder.
_ran_in() {
  local folder; folder="$(cd "$TREE/$1" && pwd -P)"
  [[ "$(tail -n 1 "$RAN/js.log")" == *"|$folder|"* ]] || { cat "$RAN/js.log" >&2; return 1; }
}

@test "check-merged: an empty .vite-temp folder is no change of the checkout, a file in it is" {
  _js_project
  _settings web/vitest.config.ts 'word unit'
  _commit config
  _check
  _exit_is 0
  [ -d "$TREE/web/node_modules/.vite-temp" ]
  _js_file web/src/add.test.ts 'pass adds' temp-file
  _commit leaves
  _check
  _exit_is 3
  [[ "$(_result)" == *'the run changed the code tree'* ]] || return 1
  grep -qF '.vite-temp/left.mjs' "$(_report)"
  _not_eligible
}

@test "check-merged: a file runs from the folder the command starts in, with the config found from there" {
  _js_project
  mv "$TREE/web/node_modules" "$TREE/node_modules"
  _settings vitest.config.ts 'include web/' 'word top'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config top'
  _commit top
  _config_js 'npx vitest run'
  _check
  _exit_is 0
  _ran_in .
  # The same for jest; a vite.config next to the test is not one of jest.
  _js_runner jest
  _settings jest.config.js 'include web/' 'word top'
  _settings web/vite.config.ts 'word web'
  _commit jest
  _config_js 'npx jest'
  _check
  _exit_is 0
  _ran_in .
  _config_js 'cd web && npx vitest run'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config web'
  _commit web
  _check
  _exit_is 0
  _ran_in web
}

# _package_a <command> <line of the test>...: a config at the top only, and a package
# whose script runs vitest without one.
_package_a() {
  local command="$1"; shift
  _js_project "$command"
  _js_runner vitest
  _js_file packages/a/src/a.test.ts 'pass a' "$@"
  printf '{"scripts":{"test":"vitest run"}}\n' > "$TREE/packages/a/package.json"
  _story '- `packages/a/src/a.test.ts`'
}

@test "check-merged: started in a package, a shared config at the top selects the files as seen from the package" {
  _package_a 'cd packages/a && npm test' 'needs-config top'
  _settings vitest.config.ts 'include src/' 'word top'
  _commit shared
  _check
  _exit_is 0
  _ran_in packages/a
}

@test "check-merged: started in a package, a shared config at the top finds its setup file in the package" {
  _package_a 'cd packages/a && npm test' 'needs-config top' 'needs-here test/setup.ts'
  _settings vitest.config.ts 'word top'
  _settings packages/a/test/setup.ts setup
  _commit setup
  _check
  _exit_is 0
  _ran_in packages/a
}

@test "check-merged: started in a package, a test reads the files of its package" {
  _package_a 'cd packages/a && npx vitest run' 'needs-here data.txt'
  _settings packages/a/data.txt data
  _settings vitest.config.ts 'word top'
  _commit data
  _check
  _exit_is 0
  _ran_in packages/a
  # Started at the top, the same test fails, as it does in the project.
  _config_js 'npx vitest run'
  _check
  _exit_is 2
  _ran_in .
}

# _inline_projects <word>: the config at the top holds its projects itself, and the
# package has a vite.config for its build only.
_inline_projects() {
  _package_a 'npm test' 'needs-config top'
  printf '{"scripts":{"test":"vitest run"}}\n' > "$TREE/package.json"
  printf '{"scripts":{"build":"vite build"}}\n' > "$TREE/packages/a/package.json"
  _settings vitest.config.ts "word $1"
  printf 'export default { test: { projects: [{ test: { name: "a" } }] } }\n' >> "$TREE/vitest.config.ts"
  _settings packages/a/vite.config.ts "word $2"
  _commit inline
}

@test "check-merged: a top config with projects of its own applies, not the build config of a package" {
  _inline_projects top build
  _check
  _exit_is 0
  _ran_in .
}

@test "check-merged: a test that is red with the projects of the top config is not green with the build config" {
  _inline_projects other top
  _check
  _exit_is 2
  _ran_in .
}

@test "check-merged: an alias or a comment with the word projects does not hand over to a package" {
  _js_project 'npm test'
  _js_runner vitest
  printf '{"scripts":{"test":"vitest run"}}\n' > "$TREE/package.json"
  _settings web/vite.config.ts 'word build'
  local line
  for line in "resolve: { alias: { '@/projects': '/x' } }," "alias: { projects: './src/projects' }," \
    "alias: { workspace: './src/workspace' }," '  // projects: ["web"]' 'projects,'; do
    printf 'export default {\n%s\n}\n' "$line" > "$TREE/vitest.config.ts"
    _commit alias
    _refuses 'web/src/add.test.ts' 'web/vite.config.ts' 'where vitest.config.ts applies' 'cd web && npx vitest run' 'UNVERIFIED' \
      || { echo "$line"; return 1; }
  done
  # Named in the command, the config is certain.
  _config_js 'npx vitest run --config vitest.config.ts'
  _check
  _exit_is 0
  _ran_in .
}

@test "runner: a file runs from the start of the command, and a config of its own below that is a doubt" {
  _js_project
  _js_runner jest
  _js_runner vitest
  local runner
  for runner in vitest jest; do
    _config_js "npx $runner"
    printf '{"name":"top"}\n' > "$TREE/package.json"
    printf '{"name":"web"}\n' > "$TREE/web/package.json"
    _pick web/src/add.test.ts
    [[ "$output" == "$runner"$'\t.\t'* ]] || { echo "$output"; return 1; }
    _config_js "cd web && npx $runner"
    _pick web/src/add.test.ts
    [[ "$output" == "$runner"$'\tweb\t'* ]] || { echo "$output"; return 1; }
  done
  # A key in package.json counts for jest, vitest does not read it.
  printf '{"name":"web","jest":{},"vitest":{}}\n' > "$TREE/web/package.json"
  _config_js 'npx jest'
  _pick web/src/add.test.ts
  _exit_is 3
  [[ "$output" == *'where no config applies'*'web/package.json is meant'* ]] || { echo "$output"; return 1; }
  _config_js 'npx vitest run'
  _pick web/src/add.test.ts
  [[ "$output" == $'vitest\t.\t'* ]] || { echo "$output"; return 1; }
  printf '{"name":"top","jest":{"projects":["web"]}}\n' > "$TREE/package.json"
  _config_js 'npx jest'
  _pick web/src/add.test.ts
  [[ "$output" == $'jest\t.\t'* ]] || { echo "$output"; return 1; }
  # A package.json that cannot be read decides nothing.
  printf '{ broken\n' > "$TREE/web/package.json"
  _pick web/src/add.test.ts
  _exit_is 3
  [[ "$output" == *'web/package.json is not valid JSON'* ]] || { echo "$output"; return 1; }
}

@test "check-merged: with a config at the top and one in the package the command decides, and a doubt is refused" {
  _js_project 'npx vitest run'
  _js_runner vitest
  _settings vitest.config.ts 'word top'
  _settings web/vitest.config.ts 'word web'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config web'
  # No config applies at the start, but the package has one.
  mv "$TREE/vitest.config.ts" "$TEST_TMP/top.ts"
  _commit one
  _refuses 'where no config applies' 'web/vitest.config.ts is meant'
  mv "$TEST_TMP/top.ts" "$TREE/vitest.config.ts"
  _commit both
  _refuses 'web/src/add.test.ts' 'web/vitest.config.ts is meant' 'where vitest.config.ts applies' 'cd web && npx vitest run' 'UNVERIFIED'
  # The command starts in the package, or its script stands there.
  _config_js 'cd web && npx vitest run'
  _check
  _exit_is 0
  _ran_in web
  _config_js 'cd web && pnpm test'
  _check
  _exit_is 0
  _ran_in web
  # A config at the top that hands over to the packages: vitest does it itself.
  _config_js 'npx vitest run'
  _settings vitest.config.ts 'word top' 'projects web'
  printf 'export default { test: { projects: ["web"] } }\n' >> "$TREE/vitest.config.ts"
  _commit projects
  _check
  _exit_is 0
  _ran_in .
}

@test "check-merged: the config option of the project's command is passed on, seen from the folder of the command" {
  _js_project
  _js_runner vitest
  _settings web/it.config.ts 'word it'
  _settings web/vitest.config.ts 'word unit'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config it'
  printf '{"scripts":{"it":"vitest run --config it.config.ts","unit":"vitest run"}}\n' > "$TREE/web/package.json"
  printf '{"scripts":{"it":"vitest run --config web/it.config.ts"}}\n' > "$TREE/package.json"
  _commit config
  local case
  for case in 'cd web && npx vitest run --config it.config.ts|web' 'cd web && npm run it|web' \
    'cd web && npm run unit -- --config=./it.config.ts|web' 'npm run it|.'; do
    _config_js "${case%|*}"
    _check
    _exit_is 0 || { echo "$case"; return 1; }
    _ran_in "${case##*|}"
  done
  jq -e '.suites[0].command | contains("vitest run --config web/it.config.ts")' "$(_evidence)"
  _gate PASSED
  _exit_is 0
  _config_js 'cd web && npm run unit'
  _check
  _exit_is 2
  _js_runner jest
  _config_js 'npx jest -c web/it.config.ts'
  _check
  _exit_is 0
  grep '^jest|' "$RAN/js.log" | _has '--config web/it.config.ts'
}

# ---------- which test commands are followed ----------

# _forms_project: vitest and jest at the top and in web, with scripts and a config.
_forms_project() {
  _js_project
  _js_runner vitest; _js_runner jest; _js_runner jest web
  _settings web/it.config.ts 'word it'
  _settings top.config.ts 'word top'
  printf '{"scripts":{"test":"npm run unit","unit":"CI=1 vitest run","it":"vitest run --config it.config.ts","deep":"cd .. && npx jest","lint":"eslint src","all":"npm run lint && npm run unit"}}\n' > "$TREE/web/package.json"
  printf '{"scripts":{"web":"cd web && npm test","jest":"jest --ci","vitest":"jest"}}\n' > "$TREE/package.json"
  _commit forms
}

@test "runner: every form of test command that is followed gives runner, folder and config" {
  _forms_project
  local case want
  while IFS='|' read -r case want; do
    _config_js "$case"
    _pick web/src/add.test.ts
    [ "$(cut -f1,2,5 <<<"$output" | tr '\t' ' ')" = "$want" ] || { printf '%s\nwanted: %s\ngot: %s\n' "$case" "$want" "$output"; return 1; }
  done <<'TABLE'
vitest run|vitest .
jest|jest .
npx vitest run|vitest .
npx -y vitest|vitest .
npx --yes --no-install jest --ci|jest .
pnpm exec vitest run|vitest .
bunx jest|jest .
yarn jest|jest .
cd web && npx vitest run|vitest web
cd web&&npx vitest run|vitest web
cd ./web/ && npx vitest run|vitest web
cd tests && cd ../web && npx vitest run|vitest web
cd tree/web && npx vitest run|vitest web
cd 'web' && npx 'vitest' run --config='it.config.ts'|vitest web it.config.ts
cd web && npx vitest run --config it.config.ts|vitest web it.config.ts
cd web && npx vitest run -c ./it.config.ts --coverage|vitest web ./it.config.ts
npx vitest run --config web/it.config.ts|vitest . web/it.config.ts
cd web && npx jest -c=../top.config.ts|jest web ../top.config.ts
cd web && npx vitest run --reporter=verbose --reporter json --outputFile.json=x --coverage.provider v8 --watch=false --no-color --silent --passWithNoTests --maxWorkers 2 --bail 1 src/|vitest web
cd web && npx jest --ci --runInBand -i --verbose --coverageDirectory=x --watchAll=false --forceExit|jest web
cd web && CI=true NODE_ENV=test npx vitest run|vitest web
cd web && CI=1 npm test|vitest web
cd web && npm test|vitest web
cd web && npm t|vitest web
cd web && npm run it|vitest web it.config.ts
cd web && npm run unit -- --config it.config.ts|vitest web it.config.ts
cd web && pnpm test|vitest web
cd web && pnpm run unit -- --coverage|vitest web
cd web && yarn unit|vitest web
cd web && bun run test|vitest web
cd web && npm run deep|jest .
npm run web|vitest web
yarn vitest|jest .
npx vitest|vitest .
cd web && npm run all|vitest web
cd web && npm ci && npx tsc --noEmit && npm run lint && npm test|vitest web
cd web && pnpm install --frozen-lockfile && pnpm lint && pnpm test|vitest web
bats tests && cd web && npx vitest run|vitest web
cd web && npx vitest run && npx vitest run --coverage|vitest web
cd tests && npx vitest run --config ../top.config.ts && cd ../web && npx vitest run|vitest web
cd tests && go test -race ./... && cd ../web && npx vitest run|vitest web
TABLE
}

# _refused_commands: test commands that must not be followed. "@" starts in web.
_refused_commands() {
  local character
  # Every printable character that is not allowed, in three places.
  for character in '$' '`' ';' '|' '&' '(' ')' '[' ']' '{' '}' '<' '>' '*' '?' '~' '\' '#' '!' '%' '^' '"' "'" $'\t' 'é'; do
    printf '%s\n' "cd web && npx vitest run $character x" "cd web && npx vitest run a${character}b" "cd web $character&& npx vitest run"
  done
  sed 's/^@/cd web \&\& /' <<'LIST'
@STRICT=1 npx vitest run
@TZ=UTC npx vitest run
@CI=false npx vitest run
@NODE_ENV=production npx vitest run
@NO_COLOR=1 npx vitest run
@FORCE_COLOR=3 npm test
@STRICT=1 npm test
@CI=true STRICT=1 npx vitest run
STRICT=1 bats tests && cd web && npx vitest run
@A+=1 npx vitest run
@STRICT='a(b)' npx vitest run
@TITLE='x (y)' STRICT=1 npx vitest run
@URL='http://h/?a=1&STRICT=1;' STRICT='1;' npx vitest run
@API_KEY='ab&&x' npx vitest run
@STRICT=$(echo 1) npx vitest run
@export STRICT=1 && npx vitest run
export STRICT=1; cd web && npx vitest run
@STRICT=1 && export STRICT && npx vitest run
@unset CI && npx vitest run
@readonly A && npx vitest run
@set -a && npx vitest run
@source x && npx vitest run
@. ./x && npx vitest run
@eval x && npx vitest run
@exec npx vitest run
@command npx vitest run
@env STRICT=1 npx vitest run
@env npx vitest run
@cross-env STRICT=1 vitest run
@npx cross-env STRICT=1 vitest run
@npx dotenv -e x -- vitest run
@npx dotenv x y && npx vitest run
@dotenvx run -- npx vitest run
@env-cmd -f x vitest run
@direnv exec . npx vitest run
@sh all.sh && npx vitest run
bash -c 'cd web' && npx vitest run
@zsh x && npx vitest run
pushd web && npx vitest run
@popd && npx vitest run
chdir web && vitest run
@cp a b && npx vitest run
@mv a b && npx vitest run
@ln a b && npx vitest run
@rm a b && npx vitest run
@tee a b && npx vitest run
@touch a b && npx vitest run
@patch a b && npx vitest run
@git a b && npx vitest run
@npx vitest run && git checkout x
@alias x && npx vitest run
@trap x && npx vitest run
@exit 0 && npx vitest run
if [ -d web ]; then cd web; fi && npx vitest run
{ cd web; } && npx vitest run
(cd web && npx vitest run)
test -d web && cd web; npx vitest run
cd web || exit 1; npx vitest run
true || cd web && npx vitest run
@npx vitest run 2>&1 | cat
@npx vitest run & npx jest
@npx vitest run $OPTS
@npx vitest run &&
&& cd web && npx vitest run
@ && npx vitest run
@npx vitest run --config "a b"
@npx vitest run "" src
@npx vitest run a"b"
cd && npx vitest run
cd - && npx vitest run
cd gone && npx vitest run
@npx vitest run && cd gone && npx vitest run
cd we && npx vitest run
cd .. && npx vitest run
cd /tmp && npx vitest run
cd web src && npx vitest run
cd src && npx vitest run
@doppler run -- npx vitest run
@timeout 60 npx vitest run
@node --import=x node_modules/.bin/vitest run
@node_modules/.bin/vitest run
@npx vitest@2 run
@npx -p vitest vitest run
@npx -p x y && npx vitest run
@npx -- vitest run
@npm exec vitest run
@pnpm vitest run
pnpm --filter web exec vitest run
pnpm --filter web test
pnpm -r test
npm --prefix web test
yarn workspace web vitest run
npm test --workspaces
@npm unit
@npm run gone
@npm run
@bun test && npx vitest run
@npm test --config it.config.ts
@npm test src
@pnpm test -c it.config.ts
@pnpm run unit -- --config it.config.ts
@yarn unit -- -c it.config.ts
@make gen && npx vitest run
@npx turbo run test && npx vitest run
@nx test && npx vitest run
@./all.sh && npx vitest run
@all.sh && npx vitest run
@node build.js && npx vitest run
@doppler run -- npm test && npx vitest run
@npx vitest run --root x
@npx vitest run --dir=src
@npx vitest run --project x
@npx vitest run --mode=ci
@npx vitest run --environment x
@npx vitest run -t x
@npx vitest run --exclude x
@npx vitest run --globals
@npx vitest run --reporter --globals
@npx vitest run --workspace x
@npx vitest run -- --config it.config.ts
@npx jest --selectProjects x
@npx jest --testPathPattern=x
@npx jest --env=jsdom
@npx jest --rootDir x
@npx jest --setupFiles x
@npx vitest run --config
@npx vitest run --config=
@npx vitest run --config gone.config.ts
@npx vitest run --config ../../outside.ts
@npx vitest run --config ../../top.config.ts
@npx vitest run --config /it.config.ts
@npx vitest run --config it.config.ts -c ../top.config.ts
@npx vitest run && npx vitest run --config it.config.ts
npx vitest run && cd web && npx vitest run
LIST
}

@test "runner: a test command of any other form is refused by the name of its setting" {
  _forms_project
  mkdir -p "$TREE/src" "$TREE/we"
  local command count=0 n=0 dir="$TEST_TMP/refused"
  mkdir -p "$dir"
  # Four commands at a time: each has its own config and only reads the project.
  while IFS= read -r command; do
    count=$((count + 1))
    printf '%s\n' "$command" > "$dir/$count.command"
    # Written by awk, because printf in _config_js would read a backslash. In single
    # quotes every character counts, also a "#".
    C="$command" awk -v q="'" 'BEGIN { c = ENVIRON["C"]; gsub(q, q q, c); print "project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n    command: " q c q "\n    timeout_seconds: 60" }' > "$dir/$count.yaml"
    { local code=0
      bash "$RUNNER" --pick-runner web/src/add.test.ts --code-tree "$TREE" --config "$dir/$count.yaml" > "$dir/$count.out" 2>&1 || code=$?
      printf '%s\n' "$code" > "$dir/$count.exit"; } &
    [ $((count % 4)) -ne 0 ] || wait
  done < <(_refused_commands)
  wait
  [ "$count" -ge 180 ]
  while [ "$n" -lt "$count" ]; do
    n=$((n + 1))
    { [ "$(cat "$dir/$n.exit")" = 3 ] && [[ "$(cat "$dir/$n.out")" == *'listed test web/src/add.test.ts: this check cannot follow the test command of test_execution.tier_1.command: '*'It follows only parts joined by &&'*'test_cmd'*'UNVERIFIED'* ]]; } \
      || { printf 'followed: %s\n%s\n' "$(cat "$dir/$n.command")" "$(cat "$dir/$n.out")"; return 1; }
  done
}

@test "runner: a script of package.json is read by the same rule as the command" {
  _forms_project
  local script
  while IFS= read -r script; do
    jq -n --arg s "$script" '{scripts: {test: $s, loop: "npm run loop"}}' > "$TREE/web/package.json"
    _config_js 'cd web && npm test'
    _pick web/src/add.test.ts
    { [ "$status" -eq 3 ] && [[ "$output" == *'cannot follow the test command of test_execution.tier_1.command: '* ]]; } \
      || { printf 'followed: %s\n%s\n' "$script" "$output"; return 1; }
  done <<'LIST'
STRICT=1 vitest run
STRICT=1 sh all.sh
STRICT=1 npm run loop
dotenv -- turbo run test
turbo run test
npm run loop
npm run gone
vitest run; true
vitest run --root x
cd ../src && vitest run
chdir ../web && vitest run
cp a b && vitest run
LIST
  jq -n '{scripts: {test: "vitest run\nvitest run"}}' > "$TREE/web/package.json"
  _pick web/src/add.test.ts
  _exit_is 3
  # A chain of 8 scripts is read, one more is not.
  jq -n '{scripts: ([range(1; 9)] | map({key: "s\(.)", value: (if . == 8 then "vitest run" else "npm run s\(. + 1)" end)}) | from_entries + {s0: "npm run s1"})}' > "$TREE/web/package.json"
  _config_js 'cd web && npm run s1'
  _pick web/src/add.test.ts
  _exit_is 0
  _config_js 'cd web && npm run s0'
  _pick web/src/add.test.ts
  _exit_is 3
  [[ "$output" == *'more than 8 times'* ]] || return 1
  # A folder without a package.json is not searched further up.
  _config_js 'cd web/src && npm test'
  _pick web/src/add.test.ts
  _exit_is 3
}

@test "check-merged: a refusal shows neither a value nor a part of the command" {
  _js_project
  local case
  for case in "API_KEY='ab&s3cret' npx vitest run" 'STRICT=s3cret npx vitest run' 'STRICT=a s3cret=b npx vitest run' \
    'cd s3cret && npx vitest run' 's3cret run -- npx vitest run' 'npx vitest run --s3cret' 'npx vitest run --config s3cret.ts' \
    'npx dotenv -e s3cret -- vitest run' 'npm run s3cret' 'npx vitest run $s3cret' "A='x&&s3cret=1 y' npx vitest run"; do
    _config_js "cd web && $case"
    _refused 'web/src/add.test.ts' 'test_execution.tier_1.command' 'UNVERIFIED' || { echo "$case"; return 1; }
    case "$case" in 'STRICT=a '*) continue ;; esac
    ! cat "$(_report)" "$(_evidence)" - <<<"$output" | grep -q s3cret || { echo "shown: $case"; return 1; }
  done
  _config_js 'cd web && STRICT=s3cret npx vitest run'
  _refuses 'it sets a variable (STRICT) in front of a call'
  # The same for a variable in a script of package.json, and for go.
  printf '{"scripts":{"test":"STRICT=s3cret vitest run"}}\n' > "$TREE/web/package.json"
  _commit script
  _config_js 'cd web && npm test'
  _refuses 'it sets a variable (STRICT)'
  ! cat "$(_report)" "$(_evidence)" - <<<"$output" | grep -q s3cret || return 1
  _gate PASSED
  [ "$status" -ne 0 ]
}

@test "check-merged: steps of the test command that are not run are named in the report" {
  _js_project 'cd web && npm ci && npx tsc --noEmit s3cret && eslint s3cret && npm test'
  printf '{"scripts":{"pretest":"echo x > s3cret.txt","test":"vitest run","posttest":"true"}}\n' > "$TREE/web/package.json"
  _commit steps
  _check
  _exit_is 0
  grep -F '**Note:** not run by this check: npm, npx, eslint, pretest, posttest,' "$(_report)" | _has 'run them first'
  jq -e '[.diagnostics[] | select(startswith("not run by this check"))] | length == 1' "$(_evidence)"
  ! cat "$(_report)" "$(_evidence)" - <<<"$output" | grep -q s3cret || return 1
  _gate PASSED
  _exit_is 0
  # A failed test names them too, because a step can be what is missing.
  _js_file web/src/add.test.ts 'fail reads what pretest writes'
  _commit red
  _check
  _exit_is 2
  [[ "$(_result)" == *'preparing steps of the project'*'are not run by this check'*'run them first'*'npm_package_'*'not set'* ]] || return 1
}

@test "runner: a command that names no runner of the file leaves the choice to the next setting" {
  _js_project
  { printf 'project_path: tree\ntest_execution:\n'
    printf '  tier_1:\n    placement: local\n    command: "if [ -d x ]; then make test; fi"\n    timeout_seconds: 60\n'
    printf '  tier_2:\n    placement: ci-pre-merge\n    command: "cd web && npx vitest run"\n    timeout_seconds: 90\n'; } > "$CONFIG"
  _pick web/src/add.test.ts
  _exit_is 0
  [ "$output" = "$(printf 'vitest\tweb\t90\ttest_execution.tier_2.command')" ]
  # One that could start it is refused, not passed over.
  sed 's/make test/npm test/' "$CONFIG" > "$TEST_TMP/npm.yaml"; cp "$TEST_TMP/npm.yaml" "$CONFIG"
  _pick web/src/add.test.ts
  _exit_is 3
  [[ "$output" == *'test command of test_execution.tier_1.command'* ]] || return 1
}

@test "check-merged: vitest and jest run with CI=true" {
  _js_project
  _js_runner jest web
  _js_file web/src/add.test.ts 'pass adds' needs-ci
  _commit ci
  local runner
  for runner in vitest jest; do
    _config_js "cd web && npx $runner"
    CI=false _check
    _exit_is 0
  done
}

@test "check-merged: a listed link is refused, also when it leads to a test" {
  _js_project
  ln -s add.test.ts "$TREE/web/src/link.test.ts"
  _commit link
  _story '- `web/src/add.test.ts`' '- `web/src/link.test.ts`'
  _refuses 'web/src/link.test.ts' 'is not a file of the code tree'
}

@test "check-merged: what the File List names without a single test file is a note in the report" {
  _js_project
  mkdir -p "$TREE/more" "$TREE/app/tests" "$TREE/t" "$TREE/plain"
  _js_file more/b.test.ts 'pass b'
  printf 'def test_a(): pass\n' > "$TREE/app/tests/check_a.py"
  printf 'x\n' > "$TREE/t/x.t"
  printf 'x\n' > "$TREE/plain/a.txt"
  _commit more
  _story '- `web/src/add.test.ts`, all of `more/*.test.ts` too' '- `more/` (new tests)' '- `plain/`' '- `web/src/`' '- `app/tests/check_a.py`' '- `t/x.t`'
  _check
  _exit_is 0
  local text notes
  notes="$(grep -F '**Note:**' "$(_report)")"
  for text in 'more/*.test.ts' 'more/ ' 'app/tests/check_a.py' 't/x.t'; do
    [[ "$notes" == *"$text"* ]] || { echo "missing: $text in: $notes"; return 1; }
  done
  # A folder without tests, and one whose tests are all listed, need no note.
  [[ "$notes" != *plain/* && "$notes" != *web/src/* ]] || return 1
  _gate PASSED
  _exit_is 0
}

@test "check-merged: the advice for an unknown path names the top of the repository" {
  _js_project
  _config_js 'npx vitest run'
  sed 's|^project_path: tree|project_path: tree/web|' "$CONFIG" > "$CONFIG.new"
  mv "$CONFIG.new" "$CONFIG"
  local path
  for path in src/add.test.ts src/gone.bats; do
    _story "- \`$path\`"
    _refuses "$path" 'written from the top of the repository'
  done
}

# ---------- how the project config is written ----------

# _stack_config: the config of a web folder with vitest in tier 1; the lines of the
# stacks come from the input.
_stack_config() {
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n    command: "cd web && npx vitest run"\n    timeout_seconds: 60\n'
    cat; } > "$CONFIG"
}

# _yaml_forms <function>: call it for every text between the lines "---- <name>" of the
# input, with the name as argument and the text as project config of _stack_config.
_yaml_forms() {
  local line name="" text="" count=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '---- '*)
        if [ -n "$name" ]; then _stack_config <<<"$text"; "$1" "$name" || return 1; count=$((count + 1)); fi
        name="${line#---- }" text="" ;;
      *) text="$text$line"$'\n' ;;
    esac
  done
  _stack_config <<<"$text"
  "$1" "$name" || return 1
  [ "$count" -ge 3 ]
}

_stack_wins() {
  _pick web/src/add.test.ts
  [ "$output" = "$(printf 'jest\tweb\t60\tstack web')" ] || { printf 'form %s: %s\n' "$1" "$output"; return 1; }
}

@test "runner: the stack that owns the file is found in every ordinary form of YAML, and no tier takes its place" {
  _js_project
  _js_runner jest web
  _yaml_forms _stack_wins <<'FORMS'
---- block list
stacks:
  - name: web
    language: typescript
    paths:
      - "web/**"
    test_cmd: "cd web && npx jest"
---- paths on one line
stacks:
  - name: web
    language: typescript
    paths: ["web/**"]
    test_cmd: "cd web && npx jest"
---- language first
stacks:
  - language: typescript
    name: web
    paths:
      - "web/**"
    test_cmd: "cd web && npx jest"
---- paths first
stacks:
  - paths: [ web/** ]
    test_cmd: cd web && npx jest
    language: typescript
    name: web
---- four blanks
stacks:
    - name: web
      language: typescript
      paths:
        - "web/**"
      test_cmd: "cd web && npx jest"
---- no blanks
stacks:
- name: web
  language: typescript
  paths:
  - web/**
  test_cmd: cd web && npx jest
---- single quotes, quoted keys and remarks
"stacks":   # all of them
  - 'name': 'web'   # the page
    "language": 'typescript'
    'paths':   # one
      # and only one
      - 'web/**'   # all below web
    "test_cmd": 'cd web && npx jest'   # not vitest
---- all on one line
stacks: [{name: web, language: typescript, paths: ["web/**"], test_cmd: "cd web && npx jest"}]
---- a list over several lines
stacks:
  - name: web
    language: typescript
    paths: [
      "other/**",
      "web/**"
    ]
    test_cmd: >-
      cd web &&
      npx jest
---- a path besides the paths
stacks:
  - name: web
    path: web/
    language: typescript
    paths: ["docs/**"]
    test_cmd: "cd web && npx jest"
---- an alias
all: &all ["web/**"]
stacks:
  - name: web
    language: typescript
    paths: *all
    test_cmd: "cd web && npx jest"
---- two stacks with one name
stacks:
  - {name: web, language: go, paths: ["api/**"], test_cmd: "go test ./..."}
  - {name: web, language: typescript, paths: ["web/**"], test_cmd: "cd web && npx jest"}
FORMS
  # The lines of the file end as on Windows.
  _stack_config <<<$'stacks:\n  - name: web\n    language: typescript\n    paths: ["web/**"]\n    test_cmd: "cd web && npx jest"'
  sed $'s/$/\r/' "$CONFIG" > "$CONFIG.crlf"; cp "$CONFIG.crlf" "$CONFIG"
  _stack_wins crlf
}

@test "check-merged: a stack command that is red stays red when its paths stand on one line" {
  _js_project
  _settings web/vitest.config.ts 'word loose'
  _settings web/strict.config.ts 'word strict'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config loose'
  _commit strict
  _stack_config <<<'stacks: [{name: web, language: typescript, paths: ["web/**"], test_cmd: "cd web && npx vitest run --config strict.config.ts"}]'
  _check
  _exit_is 2
  _gate PASSED
  [ "$status" -ne 0 ]
}

# Refused with the reason, the config and the listed file; no value is shown.
_stack_refused() {
  _pick web/src/add.test.ts
  { [ "$status" -eq 3 ] && [[ "$output" == *"listed test web/src/add.test.ts: the project config $CONFIG "*"${1%% / *}"* && "$output" != *s3cret* ]]; } \
    || { printf 'form %s: %s\n' "$1" "$output"; return 1; }
}

@test "runner: a stack or a config that cannot be read refuses the file and names both, and no tier is used" {
  _js_project
  _yaml_forms _stack_refused <<'FORMS'
---- stack number 2 (web) has no language that can be read
stacks:
  - {name: docs, language: bash, paths: ["docs/**"]}
  - {name: web, paths: ["web/**"], test_cmd: s3cret}
---- stack number 1 (docs) has no list of paths that can be read
stacks:
  - {name: docs, language: bash, test_cmd: s3cret}
  - {name: web, language: typescript, paths: ["web/**"]}
---- stack number 1 (web) has no list of paths / one text
stacks:
  - {name: web, language: typescript, paths: "web/**"}
---- stack number 1 (web) has no list of paths / empty
stacks:
  - {name: web, language: typescript, paths: []}
---- stack number 1 (web) has no list of paths / a list in it
stacks:
  - {name: web, language: typescript, paths: [["web/**"]]}
---- stack number 1 has no name that can be read
stacks:
  - {language: typescript, paths: ["web/**"], test_cmd: s3cret}
---- stack number 1 (web) has a path that cannot be read
stacks:
  - {name: web, language: typescript, paths: ["web/**"], path: [web]}
---- stack number 1 (web) has a test_cmd that is not a text
stacks:
  - {name: web, language: typescript, paths: ["web/**"], test_cmd: [npx, s3cret]}
---- stack number 1 is not a list of settings
stacks: [web]
---- its stacks are not a list
stacks:
  web: {language: typescript, paths: ["web/**"]}
---- cannot be read: it is not valid YAML / a bracket
stacks:
  - name: web
    paths: ["web/**"
---- cannot be read: it is not valid YAML / two lists of stacks
stacks: [{name: web, language: typescript, paths: ["web/**"], test_cmd: s3cret}]
stacks: [{name: docs, language: bash, paths: ["docs/**"]}]
---- cannot be read: it is not valid YAML / a key twice
stacks:
  - name: web
    language: typescript
    paths: ["web/**"]
    test_cmd: npx jest
    test_cmd: npx vitest run
---- holds a key twice / the second list is empty
stacks: [{name: web, language: typescript, paths: ["web/**"], test_cmd: s3cret}]
stacks: []
---- holds a key twice / the second list is missing
stacks: [{name: web, language: typescript, paths: ["web/**"], test_cmd: s3cret}]
stacks:
---- holds a key twice / with other keys in it
extra: {one: {a: s3cret}, one: {b: 2}}
stacks: [{name: web, language: typescript, paths: ["web/**"]}]
---- merges settings with << / behind a number sign in a text
base: &base {test_cmd: npx vitest run}
stacks: [{name: "web#1", language: typescript, paths: ["web/**"], test_cmd: s3cret, <<: *base}]
---- merges settings with << / as a key of its own
base: &base {test_cmd: npx vitest run}
stacks:
  - name: web
    language: typescript
    paths: ["web/**"]
    ? <<
    : *base
---- holds a second document / an empty one
stacks: []
---
---- merges settings with << / own value
base: &base {language: typescript, test_cmd: npx vitest run}
stacks:
  - name: web
    paths: ["web/**"]
    test_cmd: npx jest
    <<: *base
---- cannot be read: it is not valid YAML / two documents
stacks: [{name: web, language: typescript, paths: ["web/**"], test_cmd: "cd web && npx vitest run"}]
---
other: s3cret
FORMS
  # In the check: nothing runs and no PASSED can be recorded.
  _stack_config <<<'stacks: [{name: web, paths: ["web/**"]}]'
  _refuses 'web/src/add.test.ts' 'stack number 1 (web) has no language' 'no command is chosen'
  _config_js 'cd web && npx vitest run'
  _path_without yq
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _refuses 'web/src/add.test.ts' 'install yq'
}

_tier_wins() {
  # Without the first lines of _stack_config, which hold a tier of their own.
  awk 'NR > 6' "$CONFIG" > "$CONFIG.own"; cp "$CONFIG.own" "$CONFIG"
  _pick web/src/add.test.ts
  [ "$output" = "$(printf 'vitest\tweb\t70\ttest_execution.tier_2.command')" ] || { printf 'form %s: %s\n' "$1" "$output"; return 1; }
}

_tier_refused() {
  awk 'NR > 6' "$CONFIG" > "$CONFIG.own"; cp "$CONFIG.own" "$CONFIG"
  _pick web/src/add.test.ts
  { [ "$status" -eq 3 ] && [[ "$output" == *'cannot follow the test command of test_execution.tier_1.command: it is written as a block of text (| or >)'* && "$output" != *s3cret* ]]; } \
    || { printf 'form %s: %s\n' "$1" "$output"; return 1; }
}

@test "runner: a tier is read in every ordinary form of YAML, and one with a block of text is refused" {
  _js_project
  _yaml_forms _tier_wins <<'FORMS'
---- on one line
test_execution: {tier_1: {command: bats tests}, tier_2: {command: "cd web && npx vitest run", timeout_seconds: 70}}
---- four blanks
test_execution:
    tier_1:
        command: bats tests
    tier_2:
        command: 'cd web && npx vitest run'
        timeout_seconds: "70"
---- remarks
test_execution:
  tier_1:
    command: bats tests   # all
  tier_2:
    command: cd web && npx vitest run   # the page
    timeout_seconds: 70   # enough
---- quoted keys
"test_execution":
  'tier_2':
    "command": "cd web && npx vitest run"
    "timeout_seconds": 70
FORMS
  _yaml_forms _tier_refused <<'FORMS'
---- lines kept
test_execution:
  tier_1:
    command: |
      STRICT=s3cret npx vitest run --root web
  tier_2: {command: "cd web && npx vitest run"}
---- lines joined
test_execution:
  tier_1:
    command: >
      cd web && npx vitest run
  tier_2: {command: "cd web && npx vitest run"}
---- lines joined, without the last line end
test_execution:
  tier_1:
    command: >-
      make s3cret
  tier_2: {command: "cd web && npx vitest run"}
---- lines kept, four blanks
test_execution:
    tier_1:
        command: |
            make s3cret
    tier_2: {command: "cd web && npx vitest run"}
FORMS
}

@test "check-merged: a test runs with a tier in every ordinary form of YAML, and a story with only .bats files is refused as before" {
  _js_project
  local form
  while IFS= read -r form; do
    printf '%b\n' "project_path: tree\n$form" > "$CONFIG"
    _story '- `web/src/add.test.ts`'
    _check
    _exit_is 0 || { echo "form: $form"; return 1; }
    [ "$(jq -r .tier "$(_evidence)")" = tier_1 ] || return 1
    rm -r "$RAN"; mkdir "$RAN"
    _story '- `tests/listed.bats`'
    _refuses 'test_execution has no configured tier' || { echo "form: $form"; return 1; }
    [ "$(jq '.suites | length' "$(_evidence)")" = 0 ]
  done <<'FORMS'
test_execution: {tier_1: {placement: local, command: "cd web && npx vitest run", timeout_seconds: 60}}
test_execution:\n  tier_1: {placement: local, command: "cd web && npx vitest run", timeout_seconds: 60}
test_execution:\n  "tier_1":\n    "placement": local\n    "command": cd web && npx vitest run
test_execution:\n    tier_1:\n        placement: local\n        command: cd web && npx vitest run
t: &t {placement: local, command: "cd web && npx vitest run"}\ntest_execution:\n  tier_1: *t
FORMS
  # Behind a remark the place of the tier is read too; a tier of another place is none.
  _story '- `web/src/add.test.ts`'
  printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local   # here\n    command: "cd web && npx vitest run"\n' > "$CONFIG"
  _check
  _exit_is 0
  printf 'project_path: tree\ntest_execution: {tier_1: {placement: ci-pre-merge, command: "cd web && npx vitest run"}}\n' > "$CONFIG"
  rm -r "$RAN"; mkdir "$RAN"
  _refuses 'has no test_execution tier with placement local' "'test_execution: / tier_2: / placement: local'"
}

# _project_line <line>: the config of a web folder whose stack names its paths with the
# project folder in front, below this project_path line. The stack runs jest, the tier vitest.
_project_line() {
  { printf '%s\n' "$1"
    printf 'test_execution:\n  tier_1:\n    placement: local\n    command: "bats tests && cd web && npx vitest run"\n    timeout_seconds: 60\n'
    printf 'stacks: [{name: web, language: typescript, paths: ["tree/web/**"], test_cmd: "%s"}]\n' "${2:-cd web && npx jest}"
  } > "$CONFIG"
}

@test "runner: project_path is read in every ordinary form of YAML, for the stack, the command and the File List" {
  _js_project
  _js_runner jest web
  local line
  while IFS= read -r line; do
    _project_line "$line"
    _stack_wins "$line"
    # A command may be written from the folder above the project.
    _project_line "$line" 'cd tree/web && npx jest'
    _stack_wins "$line, command"
  done <<'LINES'
project_path: tree
project_path: tree  # the code
project_path: "tree"   # the code
"project_path": tree
'project_path' : 'tree/'
project_path: &code tree
project_path: ../tree
LINES
  # The File List may be written like that too, for the .bats file beside the test as well.
  _project_line 'project_path: tree  # the code'
  _story '- `tree/web/src/add.test.ts`' '- `tree/tests/listed.bats`'
  _check
  _exit_is 0
  [ -e "$RAN/listed" ]
  [ "$(jq -r '[.suites[].name] | sort | join(" ")' "$(_evidence)")" = 'bats jest' ]
}

@test "check-merged: a stack command that is red stays red with a remark behind project_path" {
  _js_project
  _settings web/vitest.config.ts 'word loose'
  _settings web/strict.config.ts 'word strict'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config loose'
  _commit strict
  _project_line 'project_path: tree  # the code' 'cd web && npx vitest run --config strict.config.ts'
  _check
  _exit_is 2
  _gate PASSED
  [ "$status" -ne 0 ]
}

@test "runner: a project_path that is no text refuses the file by its name, and no tier is used" {
  _js_project
  local line
  for line in 'project_path: [tree]' 'project_path: 5' 'project_path: true' 'project_path: {a: s3cret}' 'project_path: "tr\nee"'; do
    _project_line "$line"
    _stack_refused 'its project_path is not a text' || { echo "$line"; return 1; }
  done
  _project_line 'project_path: [tree]'
  _story '- `tree/web/src/add.test.ts`'
  _refuses 'web/src/add.test.ts' 'its project_path is not a text'
  # Without a value it is not set.
  for line in 'project_path:' 'project_path: ""' 'other: 1'; do
    _project_line "$line"
    _pick web/src/add.test.ts
    [[ "$output" == $'vitest\tweb\t60\ttest_execution.tier_1.command' ]] || { echo "$line: $output"; return 1; }
  done
}

@test "check-merged: a file that belongs to another stack when its path is written in another way is refused, a .bats file is not" {
  _js_project
  local wide='{name: all, language: typescript, paths: ["**"], test_cmd: "bats tests && cd web && npx vitest run"}'
  local web='{name: web, language: typescript, paths: ["tree/web/**", "tree/tests/**"], test_cmd: "cd web && npx jest"}'
  local stacks
  for stacks in "$web, $wide" "$wide, $web"; do
    _stack_config <<<"stacks: [$stacks]"
    rm -f "$RAN/js.log"
    _refuses 'listed test web/src/add.test.ts belongs to more than one stack' 'as web/src/add.test.ts to stack all' \
      'as tree/web/src/add.test.ts to stack web' 'in the paths of the stack that owns it' || return 1
    # The first way counts for a .bats file, as before.
    _pick tests/listed.bats
    [ "$output" = "$(printf 'bats\t.\t60\tstack all')" ] || { echo "$output"; return 1; }
  done
  # The way out of the message works, and one stack for every way is no doubt.
  _js_runner jest web
  _stack_config <<<"stacks: [$wide, {name: web, language: typescript, paths: [\"tree/web/**\", \"web/**\"], test_cmd: \"cd web && npx jest\"}]"
  _stack_wins 'both ways'
  _stack_config <<<"stacks: [$wide]"
  _pick web/src/add.test.ts
  [ "$output" = "$(printf 'vitest\tweb\t60\tstack all')" ]
}

@test "runner: an entry of paths that can never match a file is refused with the right form, ./** is not" {
  _js_project
  local entry want wide='{name: all, language: typescript, paths: ["**"], test_cmd: "cd web && npx vitest run"}'
  while IFS='|' read -r entry want; do
    _stack_config <<<"stacks: [$wide, {name: web, language: typescript, paths: [\"docs/**\", \"$entry\"], test_cmd: s3cret}]"
    _stack_refused "its stack number 2 (web) has the paths entry '$entry', which can never match a file; write '$want'" || return 1
  done <<'ENTRIES'
web/|web/**
./web/**|web/**
./web/|web/**
./web|web/**
./web/src/add.test.ts|web/src/add.test.ts
./web/*.ts|web/*.ts
web/**/|web/**
./|**
ENTRIES
  _stack_config <<<'stacks: [{name: all, language: typescript, paths: ["./**"], test_cmd: "cd web && npx vitest run"}]'
  _pick web/src/add.test.ts
  [ "$output" = "$(printf 'vitest\tweb\t60\tstack all')" ]
}

@test "check-merged: a folder name without /** in the paths of a stack is a note in the report" {
  _js_project
  local entry wide='{name: all, language: typescript, paths: ["**"], test_cmd: "cd web && npx vitest run"}'
  _stack_config <<<"stacks: [$wide, {name: page, language: typescript, paths: [web, web/src, tree/web], test_cmd: s3cret}]"
  _check
  _exit_is 0
  for entry in web web/src tree/web; do
    grep -F '**Note:** folder names without /** in the paths of a stack hold no file below them' "$(_report)" | _has "'$entry' of stack page (write '$entry/**')" \
      || { echo "$entry"; cat "$(_report)"; return 1; }
  done
  # Another folder, another file, a pattern, or a stack that owns the file anyway: nothing to say.
  _stack_config <<<"stacks: [$wide, {name: page, language: typescript, paths: [we, web/src/other.test.ts, 'web/*', docs], test_cmd: s3cret}]"
  _check
  _exit_is 0
  ! grep -qF 'folder names without' "$(_report)" || return 1
  _stack_config <<<'stacks: [{name: page, language: typescript, paths: ["web", "web/**"], test_cmd: "cd web && npx vitest run"}]'
  _check
  ! grep -qF 'folder names without' "$(_report)" || return 1
  # The setting path does hold the files below its folder; here another stack is closer.
  _stack_config <<<'stacks: [{name: page, language: typescript, path: web, paths: ["docs/**"], test_cmd: s3cret}, {name: src, language: typescript, paths: ["web/src/**"], test_cmd: "cd web && npx vitest run"}]'
  _check
  _exit_is 0
  ! grep -qF 'folder names without' "$(_report)" || return 1
}

@test "check-merged: a file that no stack owns is named in the report, because a tier decides its command" {
  _js_project
  _stack_config <<<'stacks: [{name: web, language: typescript, paths: ["web/**/*.tsx", "web/*"], test_cmd: s3cret}]'
  _check
  _exit_is 0
  grep -F '**Note:** no stack of the project config owns these files' "$(_report)" | _has 'web/src/add.test.ts'
  ! grep -qF s3cret "$(_report)" || return 1
  # Without stacks there is nothing to say.
  _config_js 'cd web && npx vitest run'
  _check
  _exit_is 0
  ! grep -qF 'no stack of' "$(_report)" || return 1
}

@test "check-merged: a tier or a stack that is passed over is named in the report" {
  _js_project
  local command
  for command in 'make s3cret' 'if [ -d x ]; then s3cret; fi' 'doit s3cret'; do
    { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n    command: "%s"\n' "$command"
      printf '  tier_2:\n    command: "cd web && npx vitest run"\n'; } > "$CONFIG"
    _check
    _exit_is 0
    grep -F '**Note:** passed over, because no runner of the listed tests is named there: test_execution.tier_1.command;' "$(_report)" | _has 'says nothing about that' \
      || { echo "no note: $command"; return 1; }
    jq -e '[.diagnostics[] | select(startswith("passed over"))] | length == 1' "$(_evidence)"
    ! cat "$(_report)" "$(_evidence)" - <<<"$output" | grep -q s3cret || return 1
  done
  _stack_config <<<'stacks: [{name: web, language: cobol, paths: ["web/**"]}]'
  _check
  _exit_is 0
  grep -F '**Note:** passed over' "$(_report)" | _has 'named there: stack web;'
  # A tier that only runs another runner known here needs no note.
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n    command: "bats tests"\n'
    printf '  tier_2:\n    command: "cd web && npx vitest run"\n'; } > "$CONFIG"
  _check
  _exit_is 0
  ! grep -F 'passed over' "$(_report)" || return 1
}

@test "runner: a file filter is accepted only when it surely selects the file, and a sub-command only when it runs the tests" {
  _js_project
  _js_runner vitest; _js_runner jest; _js_runner jest web
  local command
  while IFS= read -r command; do
    _config_js "$command"
    _pick web/src/add.test.ts
    _exit_is 0 || { echo "refused: $command"; return 1; }
  done <<'LIST'
npx vitest run web
npx vitest run web/src/
npx vitest watch web/src/add.test.ts
npx vitest dev
npx vitest web/src
npx vitest run docs web/src
npx vitest run --coverage web
npx vitest run --reporter dot --bail 1 --coverage.include docs web
npx vitest run .
cd web && npx vitest run src
npx jest web/src/add.test.ts
npx jest --ci web
npx jest --maxWorkers 2 --coverageReporters text
cd tests && npx vitest run docs && cd ../web && npx vitest run
LIST
  while IFS= read -r command; do
    _config_js "$command"
    _pick web/src/add.test.ts
    { [ "$status" -eq 3 ] && [[ "$output" == *'cannot follow the test command of test_execution.tier_1.command: it '*'file filter'*'UNVERIFIED'* && "$output" != *s3cret* ]]; } \
      || { printf 'followed: %s\n%s\n' "$command" "$output"; return 1; }
  done <<'LIST'
npx vitest run s3cret
npx vitest s3cret/unit
npx vitest run web/sr
npx vitest run add
npx vitest run src
npx vitest run ./web
npx vitest run web/../web
npx vitest run web/src/add.test.ts:3
npx vitest run web/src/add.test.ts/
npx vitest run run
npx vitest run bench
npx vitest run --coverage s3cret
npx vitest run --silent s3cret
cd web && npx vitest run web
cd web && npm test -- s3cret
npx jest s3cret
npx jest --bail 1
npx jest run
npx jest web+
npx vitest run docs && npx vitest run
LIST
  # In a pattern of jest "+" does not stand for itself.
  _js_file 'web/a+b/x.test.ts' 'pass x'
  _commit plus
  _config_js 'npx jest web/a+b'
  _pick 'web/a+b/x.test.ts'
  _exit_is 3
  for command in bench list related init typecheck; do
    _config_js "npx vitest $command"
    _pick web/src/add.test.ts
    _exit_is 3
    [[ "$output" == *'it calls a sub-command of vitest that does not run the tests'* ]] || { echo "$command: $output"; return 1; }
  done
}

@test "runner: a pnpm-workspace.yaml that changes how pnpm runs a program is refused, without its value" {
  _js_project
  local text command
  _workspace_refused() {
    _pick web/src/add.test.ts
    { [ "$status" -eq 3 ] && [[ "$output" == *'a pnpm-workspace.yaml of the project sets nodeOptions or scriptShell'* && "$output" != *s3cret* ]]; } \
      || { printf 'not refused: %s, %s\n%s\n' "$1" "$command" "$output"; return 1; }
  }
  for text in 'nodeOptions: --s3cret' '"nodeOptions": s3cret' '{packages: [web], scriptShell: s3cret}' '"node\u004fptions": s3cret' \
    'node-options: s3cret' 'packages: [s3cret' $'nodeOptions: s3cret\nnodeOptions: ""' '[s3cret]'; do
    printf '%s\n' "$text" > "$TREE/pnpm-workspace.yaml"
    for command in 'cd web && pnpm test' 'cd web && pnpm run test' 'cd web && pnpm exec vitest run'; do
      _config_js "$command"
      _workspace_refused "$text"
    done
  done
  # npm and npx do not read this file.
  for command in 'cd web && npm test' 'cd web && npx vitest run'; do
    _config_js "$command"
    _pick web/src/add.test.ts
    _exit_is 0
  done
  # In the folder of the call; and one that cannot be opened.
  command='cd web && pnpm test'
  _config_js "$command"
  mv "$TREE/pnpm-workspace.yaml" "$TREE/web/pnpm-workspace.yaml"
  _workspace_refused 'in web'
  rm "$TREE/web/pnpm-workspace.yaml"
  mkdir "$TREE/pnpm-workspace.yaml"
  _workspace_refused 'a folder'
  rmdir "$TREE/pnpm-workspace.yaml"
  # Other settings, an empty file, and one above the code tree do not matter.
  printf 'nodeOptions: s3cret\n' > "$TEST_TMP/pnpm-workspace.yaml"
  for text in $'packages:\n  - web\n# nodeOptions: x\ncatalog:\n  nodeOptions: 1.0.0' ''; do
    printf '%s\n' "$text" > "$TREE/pnpm-workspace.yaml"
    _pick web/src/add.test.ts
    _exit_is 0
  done
}

@test "check-merged: what a test of vitest prints is readable for the user only" {
  _js_project
  _private_outputs
}

# ---------- tests of kinds without a known runner ----------

# _text_file <path> <line>...
_text_file() {
  mkdir -p "$(dirname "$TREE/$1")"
  printf '%s\n' "${@:2}" > "$TREE/$1"
}

# _unknown_kinds <path>...: each is refused by name.
_unknown_kinds() {
  _js_project
  local entry
  local names='lib/foo_test.rb lib/foo_spec.rb src/FooTest.java src/FooIT.kt web/src/foo.e2e.ts app/foo_test.dart tests/shell/test-login.sh tests/test_login.sh'
  names="$names web/src/login-test.ts web/src/login.tests.ts web/src/login_tests.js web/src/login-spec.tsx web/src/login.specs.mjs"
  for entry in $names; do _text_file "$entry" 'x'; done
  _text_file web/src/__tests__/calc.ts "import { it } from 'vitest'" "it('adds', () => {})"
  _text_file web/src/login.integration.ts "import { describe } from 'vitest'" "describe('login', () => {})"
  _text_file web/tests/flow.ts "test.describe('flow', () => {})"
  _text_file tests/Login.java '  @Test' '  void login() {}'
  _commit kinds
  for entry in "$@"; do
    _story '- `tests/listed.bats`' "- \`$entry\`"
    _refused "$entry" 'no test runner is known' 'record verdict=UNVERIFIED'
  done
  _not_eligible
}

_unknown_kinds_in_other_lines() {
  _js_project
  _text_file lib/foo_test.rb 'x'
  _commit kinds
  _story '- `tests/listed.bats`' '| lib/foo_test.rb | new |'
  _refuses 'lib/foo_test.rb'
  _story '- `tests/listed.bats`' '- `lib/gone_test.rb`'
  _refuses 'lib/gone_test.rb' 'not found in the reviewed commit'
}

@test "check-merged: a listed file that is clearly a test but has no known runner is refused by name" {
  _together '_unknown_kinds lib/foo_test.rb lib/foo_spec.rb src/FooTest.java src/FooIT.kt' \
    '_unknown_kinds web/src/foo.e2e.ts app/foo_test.dart tests/shell/test-login.sh tests/test_login.sh' \
    '_unknown_kinds web/src/__tests__/calc.ts web/tests/flow.ts tests/Login.java' \
    '_unknown_kinds web/src/login-test.ts web/src/login.tests.ts web/src/login_tests.js web/src/login-spec.tsx web/src/login.specs.mjs web/src/login.integration.ts' _unknown_kinds_in_other_lines
}

@test "check-merged: helpers and fixtures are not refused, and what is unclear is named in the report" {
  local entry
  local unclear='tests/seed.ts src/__tests__/setup.ts tests/run-all.sh'
  local quiet='tests/test_helper.bash tests/fixtures/foo_test.rb tests/types.d.ts tests/data_test.json scripts/test-env.sh scripts/load-spec.sh scripts/run-tests.sh src/latest.ts src/test-env.ts src/Latest.java'
  for entry in $unclear $quiet; do _text_file "$entry" 'export const x = 1'; done
  _commit helpers
  local lines=()
  for entry in $unclear $quiet; do lines+=("- \`$entry\`"); done
  _story '- `tests/listed.bats`' "${lines[@]}"
  _check
  _exit_is 0
  for entry in $unclear; do
    grep -F 'not run' "$(_report)" | _has "$entry" || { echo "no note for $entry"; cat "$(_report)"; return 1; }
  done
  for entry in $quiet; do
    ! grep -qF "$entry" "$(_report)" || { echo "note for $entry"; return 1; }
  done
  _gate PASSED
  _exit_is 0
}

@test "check-merged: a deleted test of an unknown kind is passed over" {
  _text_file lib/foo_test.rb x
  _commit ruby
  mv "$TREE/lib/foo_test.rb" "$TEST_TMP/foo_test.rb"
  _commit deleted
  _story '- `tests/listed.bats`' '- `lib/foo_test.rb` (deleted)'
  _check
  _exit_is 0
}

# ---------- time limit and proof per file ----------

# _limit_project <seconds> <lines of b.test.ts>...: a passes, b does what the
# lines say, c would pass.
_limit_project() {
  local seconds="$1"; shift
  _js_project
  _js_file web/src/a.test.ts 'pass one'
  _js_file web/src/b.test.ts "$@"
  _js_file web/src/c.test.ts 'pass three'
  _commit limit
  _story '- `web/src/a.test.ts`' '- `web/src/b.test.ts`' '- `web/src/c.test.ts`'
  sed "s/timeout_seconds: 60/timeout_seconds: $seconds/" "$CONFIG" > "$TEST_TMP/limit.yaml"
  cp "$TEST_TMP/limit.yaml" "$CONFIG"
}

# The run was stopped at the limit: message, evidence and gate say so, and no
# process of it is left.
_stopped_at_limit() {
  _exit_is 3
  local child
  child="$(cat "$RAN/child.pid")"
  [ -n "$child" ]
  if kill -0 "$child" 2>/dev/null; then
    kill -9 "$child"
    echo 'a process of the run was still there after the limit'; return 1
  fi
  local result
  result="$(grep -F '**Result:**' "$(_report)")"
  [[ "$result" == *'time limit reached'*'vitest'*'3 seconds'*'test_execution.tier_1.timeout_seconds'* ]] || return 1
  [[ "$result" == *'not finished: web/src/b.test.ts, web/src/c.test.ts'* ]] || return 1
  [[ "$result" != *'web/src/a.test.ts'* ]] || return 1
  [[ "$result" != *'failed'* ]] || return 1
  # a and b were started once each, c never.
  [ "$(wc -l < "$RAN/js.log" | tr -d ' ')" = 2 ]
  jq -e '.suites[0] | .timeout == true and .exit_code != 0 and .fail_count == 0' "$(_evidence)"
  [ "$(jq -c '[.suites[0].files[] | [.part_of_run, .pass_count, .timeout]]' "$(_evidence)")" = '[[true,1,false],[false,0,true],[false,0,true]]' ]
  _not_eligible
}

_hard_end() {
  _limit_project 3 hang
  _check
  _stopped_at_limit
}

_hard_end_without_timeout() {
  _limit_project 3 hang
  _path_without timeout gtimeout
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _check
  _stopped_at_limit
}

_hard_end_without_perl() {
  if ! command -v timeout >/dev/null; then
    [ "$(uname -s)" = Darwin ]   # neither program: such a host cannot run the check
    return
  fi
  _limit_project 3 hang
  _path_without perl
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _check
  _stopped_at_limit
}

_red_before_the_limit() {
  _limit_project 3 hang
  _js_file web/src/a.test.ts 'fail one'
  _commit red
  _check
  _exit_is 2
  local result
  result="$(grep -F '**Result:**' "$(_report)")"
  [[ "$result" == *'at least one listed test failed'*'time limit reached'* ]] || return 1
  _not_eligible
}

@test "check-merged: at the time limit the run ends hard, also without a timeout command or perl, and a failed test before it is reported" {
  _together _hard_end _hard_end_without_timeout _hard_end_without_perl _red_before_the_limit
}

@test "check-merged: a run that is killed before its limit is not called a reached limit" {
  _limit_project 60 killed
  _check
  _exit_is 3
  ! grep -qF 'time limit reached' "$(_report)" || return 1
  grep -F '**Result:**' "$(_report)" | _has 'no test was executed of web/src/b.test.ts'
  jq -e '.suites[0] | .timeout == false and .exit_code == 137 and .fail_count == 0' "$(_evidence)"
  _not_eligible
}

@test "check-merged: an exit code without a failed test is not called a failed test, and is not a pass" {
  _js_project
  _js_file web/src/add.test.ts 'pass adds' 'exit 1'
  _commit exits
  _check
  _exit_is 3
  local result
  result="$(grep -F '**Result:**' "$(_report)")"
  [[ "$result" == *'vitest'*'exit code 1'*'no listed test failed'* ]] || return 1
  grep -qF '1 passed, 0 failed' "$(_report)"
  _not_eligible
}

@test "check-merged: evidence and report say for every listed file whether it was part of the run" {
  _js_project
  _js_file web/src/gone.test.ts 'pass gone' no-entry
  _js_file web/src/off.test.ts 'skip off'
  _commit files
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`' '- `web/src/gone.test.ts`' '- `web/src/off.test.ts`'
  _check
  _exit_is 3
  [ "$(jq -r --arg t "$(cd "$TREE" && pwd -P)/" '[.suites[].files[] | "\(.file | ltrimstr($t)):\(.part_of_run):\(.pass_count + .fail_count):\(.skip_count)"] | sort | join(" ")' "$(_evidence)")" \
    = 'tests/listed.bats:true:1:0 web/src/add.test.ts:true:2:1 web/src/gone.test.ts:false:0:0 web/src/off.test.ts:true:0:1' ]
  grep -qF 'web/src/add.test.ts: 2 executed, 1 skipped, part of the run: yes' "$(_report)"
  grep -qF 'web/src/gone.test.ts: 0 executed, 0 skipped, part of the run: no' "$(_report)"
  local result
  result="$(grep -F '**Result:**' "$(_report)")"
  [[ "$result" == *'web/src/gone.test.ts'*'not part of the run'* ]] || return 1
  [[ "$result" == *'web/src/off.test.ts'*'skipped'* ]] || return 1
  # Every exit code is 0 here, so only the evidence itself can stop a PASSED.
  jq -e 'all(.suites[]; .exit_code == 0) and .skipped == true' "$(_evidence)"
  _not_eligible
}

@test "check-merged: the evidence of other runners uses only fields the schema declares" {
  _js_project
  _check
  _exit_is 0
  local schema="$SCRIPTS_DIR/../schemas/execution-evidence.schema.json"
  jq -e --slurpfile s "$schema" '$s[0].properties.suites.items.properties.files.items as $f
    | all(.suites[].files[]; (keys - ($f.properties | keys)) == [] and (.part_of_run | type) == "boolean")
      and $f.properties.part_of_run.type == "boolean"' "$(_evidence)"
}

@test "check-merged: a story with only .bats files keeps its evidence fields" {
  _check
  _exit_is 0
  [ "$(jq -c '.suites[0].files[0] | keys' "$(_evidence)")" \
    = '["duration_seconds","exit_code","fail_count","file","pass_count","skip_count","skipped_tests","timeout"]' ]
  ! grep -qF 'part of the run' "$(_report)" || return 1
}

@test "check-merged: the run names its time limit and the setting, also when none is set" {
  _js_project
  _check
  [[ "$output" == *'time limit 60 seconds, test_execution.tier_1.timeout_seconds'* ]] || return 1
  sed '/timeout_seconds/d' "$CONFIG" > "$TEST_TMP/none.yaml"
  _check --config "$TEST_TMP/none.yaml"
  _exit_is 0
  [[ "$output" == *'time limit 300 seconds, the default, because test_execution.tier_1.timeout_seconds is not set'* ]] || return 1
}

@test "runner: --pick-runner names runner, folder, time limit and source" {
  _js_project
  _pick web/src/add.test.ts
  _exit_is 0
  [ "$output" = "$(printf 'vitest\tweb\t60\ttest_execution.tier_1.command')" ]
  _pick tests/listed.bats
  _exit_is 0
  [ "$output" = "$(printf 'bats\t.\t60\ttest_execution.tier_1.command')" ]
  # The tier that names the runner gives the limit, whatever its placement.
  { printf 'test_execution:\n  tier_1:\n    placement: local\n    command: "bats tests/"\n    timeout_seconds: 60\n'
    printf '  tier_2:\n    placement: ci-pre-merge\n    command: "cd web && npx vitest run"\n    timeout_seconds: 900\n'; } > "$CONFIG"
  _pick web/src/add.test.ts
  _exit_is 0
  [ "$output" = "$(printf 'vitest\tweb\t900\ttest_execution.tier_2.command')" ]
}

@test "runner: --pick-runner works when the project is a folder of its repository" {
  _js_project
  _config_js 'bats tests/' '  - name: site' '    language: typescript' '    paths:' '      - "web/**"'
  _pick src/add.test.ts "$TREE/web"
  _exit_is 0
  [ "$output" = "$(printf 'vitest\t.\t60\tstack site')" ]
}

@test "runner: --pick-runner refuses other test files, naming file and reason" {
  _js_project
  printf 'x\n' > "$TREE/tests/test_a.py"
  printf 'x\n' > "$TREE/tests/a_spec.rb"
  _commit other
  _config_js 'pytest -k x && rspec'
  _pick tests/test_a.py
  _exit_is 3
  [[ "$output" == *"tests/test_a.py"*"pytest"* ]] || return 1
  _pick tests/a_spec.rb
  _exit_is 3
  [[ "$output" == *"no test runner is known for tests/a_spec.rb"* ]] || return 1
  _pick ../outside.test.ts
  _exit_is 3
  [[ "$output" == *"../outside.test.ts"*"outside"* ]] || return 1
  run bash "$RUNNER" --pick-runner tests/listed.bats --config "$CONFIG"
  _exit_is 1
  [[ "$output" == *"--pick-runner requires --code-tree"* ]] || return 1
}

@test "check-merged: a vitest test that skips itself in the run stops the pass, a skip written into the file does not" {
  _js_project
  # Every form is a file of its own in one story, and each is judged alone.
  # Fields: words of the message, what the fake runner reports, line of the file.
  local forms=(
    "||"
    "||it.skipIf(!process.env.DB)('later', () => {})"
    "||(process.env.DB ? it : it.skip)('later', () => {})"
    "||// it.skip('later')"
  )
  # Beside a skip that is written into the file, one that is decided in the run
  # still stops: the report does not say which of them was skipped.
  forms+=(
    "skipIf|skip later|it.skipIf(!process.env.DB)('x', () => {})"
    "runIf|skip later|describe.runIf(process.env.DB)('x', () => {})"
    "skip()|skip later|it('x', (ctx) => { if (!process.env.DB) ctx.skip() })"
    "skip()|skip later|it('x', ({ skip }) => { skip('no database') })"
    "it.skip|skip later|const maybe = process.env.DB ? it : it.skip"
    "skip:|skip later|it('x', { skip: !process.env.DB }, () => {})"
    ".only|skip later|it.only('one', () => {})"
    "fit|skip later|fit('one', () => {})"
    "only:|skip later|it('one', { only: true }, () => {})"
  )
  local form word line n=0 list=() part
  for form in "${forms[@]}"; do
    n=$((n + 1)); word="${form%%|*}"; line="${form#*|}"
    case "${line%%|*}" in '') _js_file "web/src/f$n.test.ts" 'pass adds' '=// skip later' "=${line#*|}" ;;
      *) _js_file "web/src/f$n.test.ts" 'pass adds' "${line%%|*}" "=${line#*|}" ;; esac
    list+=("- \`web/src/f$n.test.ts\`")
  done
  _commit skips
  _story "${list[@]}"
  _check
  _exit_is 3
  n=0
  for form in "${forms[@]}"; do
    n=$((n + 1)); word="${form%%|*}"
    # The part of the message about this file.
    part="$(_result | awk -v f="web/src/f$n.test.ts" 'BEGIN { RS = "skipped by the run: " } index($0, f) { print }')"
    case "$word" in
      '') [[ "$part" == later*'start the service'*'UNVERIFIED'* ]] ;;
      skip:) [[ "$part" == later*"stopped by \"$word\""*'UNVERIFIED'* ]] ;;
      .only|fit|only:) [[ "$part" == later*"stopped by \"$word\""*'left out'*'remove'*'UNVERIFIED'* ]] ;;
      *) [[ "$part" == later*"stopped by \"$word\""*'into their own file'*'UNVERIFIED'* ]] ;;
    esac || { printf 'form %s: %s\n%s\n' "$n" "$form" "$part"; return 1; }
  done
  _not_eligible

  # Without a skipped test nothing was left out, a remark is no option, and a
  # skip that is written into the file is one on purpose.
  _js_file web/src/w1.test.ts 'pass adds' "=it.only('adds', () => {})"
  _js_file web/src/w2.test.ts 'pass adds' 'skip later' '=  // skip: see the .only below'
  list=('- `web/src/w1.test.ts`' '- `web/src/w2.test.ts`') n=2
  for line in "  it.skip('later', () => {})" "describe.skip('x', () => {" "test.concurrent.skip.each([1])('later', () => {})" "it.todo('later')" "xit('later', () => {})"; do
    n=$((n + 1))
    _js_file "web/src/w$n.test.ts" 'pass adds' '=// skip later' "=$line"
    list+=("- \`web/src/w$n.test.ts\`")
  done
  _commit written
  _story "${list[@]}"
  _check
  _exit_is 0
  while [ "$n" -gt 1 ]; do
    grep -qF "web/src/w$n.test.ts: later (skip:" "$(_report)" || { echo "not named: w$n"; return 1; }
    n=$((n - 1))
  done
}

# ---------- time used up between two .bats files ----------

# _clock_jump: the clock of the check is 100 seconds ahead as soon as
# tests/listed.bats has run, so the time is used up between two files.
_clock_jump() {
  local perl; perl="$(command -v perl)"
  mkdir -p "$TEST_TMP/clock"
  { printf '#!/bin/sh\n'
    printf 'case "$*" in *"printf \\"%%.6f\\", Time::HiRes::time()"*)\n'
    printf '  [ ! -e "%s/listed" ] || exec "%s" -MTime::HiRes -e '"'"'printf "%%.6f", Time::HiRes::time() + 100'"'"' ;;\nesac\n' "$RAN" "$perl"
    printf 'exec "%s" "$@"\n' "$perl"; } > "$TEST_TMP/clock/perl"
  chmod +x "$TEST_TMP/clock/perl"
}

@test "check-merged: a .bats file that was never started because the time was used up is not a pass" {
  _bats_file never "touch '$RAN/never'"
  _commit never
  _story '- `tests/listed.bats`' '- `tests/never.bats`'
  _clock_jump
  PATH="$TEST_TMP/clock:$PATH" _check
  _exit_is 3
  [ -e "$RAN/listed" ]
  [ ! -e "$RAN/never" ]
  [[ "$output" != *'TESTS PASSED'* ]] || return 1
  local result; result="$(grep -F '**Result:**' "$(_report)")"
  [[ "$result" == *'time limit reached'*'test_execution.tier_1.timeout_seconds'*'tests/never.bats'* ]] || return 1
  [[ "$result" != *'tests/listed.bats'* ]] || return 1
  [[ "$result" != *'failed'* ]] || return 1
  _not_eligible
}

@test "check-merged: a failed .bats test stays a failed test when a later file was never started" {
  _bats_file listed "touch '$RAN/listed'; false"
  _bats_file never "touch '$RAN/never'"
  _commit red
  _story '- `tests/listed.bats`' '- `tests/never.bats`'
  _clock_jump
  PATH="$TEST_TMP/clock:$PATH" _check
  _exit_is 2
  [ ! -e "$RAN/never" ]
  grep -qF 'TESTS FAILED: at least one listed test failed' "$(_report)"
  _not_eligible
}

@test "check-merged: a .bats file that was stopped at the limit stays a failed check when a later file was never started" {
  _bats_file listed 'sleep 5'
  _bats_file never "touch '$RAN/never'"
  _commit slow
  _story '- `tests/listed.bats`' '- `tests/never.bats`'
  sed 's/timeout_seconds: 60/timeout_seconds: 1/' "$CONFIG" > "$TEST_TMP/short.yaml"
  _check --config "$TEST_TMP/short.yaml"
  _exit_is 2
  [ ! -e "$RAN/never" ]
  grep -qF 'TESTS FAILED: at least one listed test failed' "$(_report)"
  _not_eligible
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

@test "docs: the skill and the command page say how to set the time limit and what a limit does not reach" {
  local doc
  for doc in "$SCRIPTS_DIR/../skills/gaia-test-automate/SKILL.md" "$SCRIPTS_DIR/../../../documentation/commands/gaia-test-automate.html"; do
    grep -qF 'Time limit of the check.' "$doc"
    grep -F 'Time limit of the check.' "$doc" | grep -F 'timeout_seconds' | grep -F '300' | _has 'container'
    grep -F 'Files of an unknown kind.' "$doc" | grep -F '_test' | _has 'note'
    grep -F 'Tried with real programs.' "$doc" | grep -F 'vitest 2.1.9 and 3.2.6' | _has 'jest'
    grep -F 'Folder and settings of vitest and jest.' "$doc" | grep -F -- '--config' | grep -F -- '--root' | _has 'forceExit'
    grep -F 'Which test commands are followed.' "$doc" | grep -F 'test_cmd' | grep -F '&amp;&amp;
&&' | _has 'never the value'
    grep -F 'Preparing steps are not run.' "$doc" | grep -F 'run them first' | _has 'npm_package_'
    grep -F 'Which test commands are followed.' "$doc" | _has 'no tier takes its place'
    grep -F 'Which test commands are followed.' "$doc" | grep -F 'can never match a file' | _has 'lead to more than one stack'
    grep -F 'go test ./...' "$doc" | _has 'above the module folder'
    grep -F 'also when a stack names the test command' "$doc" | _has 'placement: local'
    grep -F 'Workspace with several packages.' "$doc" | _has 'for each package'
    # The example is the same in both and is valid.
    awk '/Workspace with several packages/ { on = 1 } on && /test_execution:$/ { copy = 1 } copy && /```|<\/pre>/ { if (/services/) print; exit } copy' "$doc" \
      | sed 's/<[^>]*>//g; s/&amp;/\&/g; s/&quot;/"/g; s/^  *test_execution/test_execution/' > "$TEST_TMP/example.yaml"
    [ "$(yq -o=json -I=0 '[.test_execution.tier_1.placement, (.stacks | length)]' "$TEST_TMP/example.yaml")" = '["local",2]' ]
    [ ! -e "$TEST_TMP/first.yaml" ] || diff "$TEST_TMP/first.yaml" "$TEST_TMP/example.yaml"
    cp "$TEST_TMP/example.yaml" "$TEST_TMP/first.yaml"
    grep -F 'Files of an unknown kind.' "$doc" | _has 'stops the check also when all other listed tests are'
    grep -F 'script-shell' "$doc" | _has 'npmrc'
    ! grep -F 'NODE_ENV=test' "$doc" | grep -F 'NO_COLOR' || return 1
    grep -F 'at most 8 scripts' "$doc" | _has 'by the same rule'
    grep -F 'Which test commands are followed.' "$doc" | grep -F 'YAML' | grep -F 'no language' | grep -F 'block of text' | _has 'passed over'
    grep -F 'file filter' "$doc" | _has 'surely selects'
    grep -F 'without a package' "$doc" | _has 'only the folder it starts in'
    grep -F 'pnpm-workspace.yaml' "$doc" | _has 'nodeOptions'
    grep -F 'Go tests.' "$doc" | grep -F 'go.mod' | grep -F 'build' | grep -F 'go mod download' | _has 'Benchmarks'
    grep -F 'Skipped tests.' "$doc" | grep -F '.skip' | grep -F 'first statement' | grep -F '.only' | grep -F 'container' | grep -F 'their own file' | _has 'UNVERIFIED'
    grep -F 'Any commit of the story.' "$doc" | grep -F 'before' | _has 'clean checkout'
    grep -F 'Existing tests are enough.' "$doc" | grep -F '(run, not changed)' | grep -F 'another story' | _has 'refused'
  done
}
