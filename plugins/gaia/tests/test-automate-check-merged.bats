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

# ---------- tests of other runners ----------

# _js_runner <vitest|jest> [folder]: a stand-in in node_modules/.bin that writes
# the JSON report format vitest and jest share. The lines of a test file say
# what happens: "// pass NAME", "// fail NAME", "// skip NAME", "// load-error",
# "// no-entry", "// no-report", "// exit N" (after its results), "// killed"
# (ends itself with KILL), "// hang" (goes on for 15 seconds, in a child that ignores TERM).
_js_runner() {
  local bin="$TREE/${2:+$2/}node_modules/.bin"
  mkdir -p "$bin"
  cat > "$bin/$1" <<SH
#!/bin/sh
printf '%s|%s|%s\n' "$1" "\$(pwd -P)" "\$*" >> "$RAN/js.log"
for a in "\$@"; do
  case "\$a" in --outputFile=*) out="\${a#--outputFile=}" ;; esac
  file="\$a"
done
if grep -q '^// killed' "\$file"; then kill -KILL \$\$; fi
if grep -q '^// hang' "\$file"; then
  (trap '' TERM; sh -c 'echo \$PPID' > "$RAN/child.pid"; for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do sleep 1; done) &
  wait
fi
awk -v file="\$file" '
  /^\/\/ no-report/ { none = 1 }
  /^\/\/ no-entry/ { file = file ".other" }
  /^\/\/ load-error/ { msg = "Failed to load url ./nope"; bad = 1 }
  /^\/\/ (pass|fail|skip) / {
    st = \$2 == "pass" ? "passed" : \$2 == "fail" ? "failed" : "skipped"
    if (\$2 == "fail") bad = 1
    sub(/^\/\/ [a-z]+ /, "")
    list = list (list == "" ? "" : ",") "{\"fullName\":\"" \$0 "\",\"title\":\"" \$0 "\",\"status\":\"" st "\"}"
  }
  END {
    if (none) exit 9
    printf "{\"success\":%s,\"testResults\":[{\"name\":\"%s\",\"status\":\"%s\",\"message\":\"%s\",\"assertionResults\":[%s]}]}\n", \
      (bad ? "false" : "true"), file, (bad ? "failed" : "passed"), msg, list
    exit bad
  }' "\$file" > "\$out"
rc=\$?
[ "\$rc" -ne 9 ] || { rm -f "\$out"; exit 0; }
# No line end: the first result must not be glued to this text.
printf 'ok 1 a line that only looks like a result'
want="\$(sed -n 's|^// exit ||p' "\$file")"
exit "\${want:-\$rc}"
SH
  chmod +x "$bin/$1"
}

# _js_file <path> <line>...: a test file for the stand-in.
_js_file() {
  local path="$TREE/$1"; shift
  mkdir -p "$(dirname "$path")"
  printf '// %s\n' "$@" > "$path"
}

# _js_project [tier command]: a web folder with one passing test, vitest installed.
_js_project() {
  printf 'node_modules/\n' >> "$TREE/.gitignore"
  _js_file web/src/add.test.ts 'pass adds' 'pass adds # skip nothing' 'skip later'
  printf '{"name":"web","scripts":{"test":"vitest run"}}\n' > "$TREE/web/package.json"
  _js_runner vitest web
  _commit web
  _story '- `web/src/add.test.ts`'
  _config_js "${1:-bats tests && npx vitest run}"
}

_config_js() { # _config_js <tier_1 command> [line of a stack]...
  local cmd="$1"; shift
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n'
    printf '    command: "%s"\n    timeout_seconds: 60\n' "$cmd"
    [ $# -eq 0 ] || { printf 'stacks:\n'; printf '%s\n' "$@"; }
  } > "$CONFIG"
}

# _refuses <text>...: nothing ran, no usable evidence, and the report has the texts.
_refuses() {
  _check
  _exit_is 3
  [ ! -e "$RAN/listed" ]
  [ ! -e "$RAN/js.log" ]
  [ "$(jq -r .skipped "$(_evidence)")" = true ]
  local text
  for text in "$@"; do
    grep -qF -- "$text" "$(_report)" || { printf 'missing: %s\n' "$text" >&2; cat "$(_report)" >&2; return 1; }
  done
  _not_eligible
}

_pick() { # _pick <path> [code tree]
  run bash "$RUNNER" --pick-runner "$1" --code-tree "${2:-$TREE}" --config "$CONFIG"
}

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

@test "check-merged: a package script is followed into the nearest package.json that has it" {
  _js_project 'cd jest && pnpm -r test'
  printf '{"name":"top","scripts":{"test":"npm run test:all","test:all":"jest"}}\n' > "$TREE/package.json"
  printf '{"name":"web","scripts":{"test":"npm run unit","unit":"CI=1 vitest run"}}\n' > "$TREE/web/package.json"
  _commit scripts
  _check
  _exit_is 0
  [ "$(jq -r '.suites[0].name' "$(_evidence)")" = vitest ]
}

@test "check-merged: a package script that calls itself ends in a refusal" {
  _js_project 'npm test'
  printf '{"scripts":{"test":"npm test"}}\n' > "$TREE/web/package.json"
  _commit loop
  _refuses 'no test runner is configured' 'web/src/add.test.ts'
}

@test "check-merged: a listed test without a configured runner is refused with file, runner and way out" {
  _js_project 'bats tests/'
  _story '- `tests/listed.bats`' '- `web/src/add.test.ts`'
  _refuses 'no test runner is configured' 'web/src/add.test.ts' 'vitest or jest' 'test_cmd'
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
}

@test "check-merged: an unreadable package.json is refused, naming it" {
  _js_project
  printf '{ broken\n' > "$TREE/web/package.json"
  _commit broken
  _config_js 'npm test'
  _refuses 'web/package.json' 'not valid JSON' 'web/src/add.test.ts'
}

@test "check-merged: a listed Go test is refused by name while Go tests cannot be proven to run" {
  _js_project 'bats tests && npx vitest run && go test ./...'
  printf 'package a\n' > "$TREE/src/a_test.go"
  _commit go
  _story '- `web/src/add.test.ts`' '- `src/a_test.go`'
  _refuses 'src/a_test.go' 'Go tests cannot be run by this check yet'
}

@test "check-merged: three runners give one suite each and every file runs once" {
  _js_project
  _js_file app/one.spec.tsx 'pass one'
  _js_file app/two.test.js 'pass two' 'pass three'
  printf '{"scripts":{"test":"jest"}}\n' > "$TREE/app/package.json"
  _js_runner jest app
  _commit app
  _config_js 'bats tests && npx vitest run' '  - name: app' '    language: javascript' '    paths:' '      - "app/**"'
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

@test "check-merged: a listed Python test is refused in every form of line" {
  _js_project
  local line
  for line in '- `tests/test_a.py`' '| tests/test_a.py | new |' '- `tests/test_a.py tests/helper.py`' '- `pytest tests/test_a.py -q tests/conftest.py`'; do
    _story '- `tests/listed.bats`' "$line"
    _refuses 'tests/test_a.py' 'pytest'
  done
}

@test "check-merged: the gate refuses an empty .bats file next to a passing one and a vitest suite" {
  _js_project
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/empty.bats"
  _commit empty
  _story '- `tests/listed.bats`' '- `tests/empty.bats`' '- `web/src/add.test.ts`'
  _check
  _not_eligible
  [[ "$output" == *"tests/empty.bats"* ]]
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
  local line
  for line in '| web/src/add.test.ts | new |' '- [x] web/src/add.test.ts' '1. **web/src/add.test.ts**: new' \
    '- [add](./web//src/add.test.ts)' 'web/src/../src/add.test.ts'; do
    _story '- `tests/listed.bats`' "$line"
    _check
    _exit_is 0
    [ "$(jq -r '[.suites[].name] | join(" ")' "$(_evidence)")" = 'bats vitest' ]
  done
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

# ---------- tests of kinds without a known runner ----------

# _text_file <path> <line>...
_text_file() {
  mkdir -p "$(dirname "$TREE/$1")"
  printf '%s\n' "${@:2}" > "$TREE/$1"
}

@test "check-merged: a listed file that is clearly a test but has no known runner is refused by name" {
  _js_project
  local entry
  local names='lib/foo_test.rb lib/foo_spec.rb src/FooTest.java src/FooIT.kt web/src/foo.e2e.ts app/foo_test.dart tests/shell/test-login.sh tests/test_login.sh'
  for entry in $names; do _text_file "$entry" 'x'; done
  _text_file web/src/__tests__/calc.ts "import { it } from 'vitest'" "it('adds', () => {})"
  _text_file web/tests/flow.ts "test.describe('flow', () => {})"
  _text_file tests/Login.java '  @Test' '  void login() {}'
  _commit kinds
  for entry in $names web/src/__tests__/calc.ts web/tests/flow.ts tests/Login.java; do
    _story '- `tests/listed.bats`' "- \`$entry\`"
    _refuses "$entry" 'no test runner is known' 'record verdict=UNVERIFIED'
  done
  _story '- `tests/listed.bats`' '| lib/foo_test.rb | new |'
  _refuses 'lib/foo_test.rb'
  _story '- `tests/listed.bats`' '- `lib/gone_test.rb`'
  _refuses 'lib/gone_test.rb' 'not found in the reviewed commit'
}

@test "check-merged: helpers and fixtures are not refused, and what is unclear is named in the report" {
  local entry
  local unclear='tests/seed.ts src/__tests__/setup.ts tests/run-all.sh'
  local quiet='tests/test_helper.bash tests/fixtures/foo_test.rb tests/types.d.ts tests/data_test.json scripts/test-env.sh scripts/load-spec.sh src/Latest.java'
  for entry in $unclear $quiet; do _text_file "$entry" 'export const x = 1'; done
  _commit helpers
  local lines=()
  for entry in $unclear $quiet; do lines+=("- \`$entry\`"); done
  _story '- `tests/listed.bats`' "${lines[@]}"
  _check
  _exit_is 0
  for entry in $unclear; do
    grep -F 'not run' "$(_report)" | grep -qF "$entry" || { echo "no note for $entry"; cat "$(_report)"; return 1; }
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

# _path_without <program>...: a folder with every program of this host but these.
_path_without() {
  local dir="$TEST_TMP/path" d old_ifs="$IFS" name
  mkdir -p "$dir"
  IFS=:
  for d in ${BATS_SAVED_PATH:-$PATH}; do
    IFS="$old_ifs"
    [ -d "$d" ] || continue
    ln -s "$d"/* "$dir/" 2>/dev/null || true
  done
  IFS="$old_ifs"
  for name in "$@"; do
    rm -f "${dir:?}/$name"
    [ ! -e "$dir/$name" ] || return 1
  done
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
  [[ "$result" == *'time limit reached'*'vitest'*'3 seconds'*'test_execution.tier_1.timeout_seconds'* ]]
  [[ "$result" == *'not finished: web/src/b.test.ts, web/src/c.test.ts'* ]]
  [[ "$result" != *'web/src/a.test.ts'* ]]
  [[ "$result" != *'failed'* ]]
  # a and b were started once each, c never.
  [ "$(wc -l < "$RAN/js.log" | tr -d ' ')" = 2 ]
  jq -e '.suites[0] | .timeout == true and .exit_code != 0 and .fail_count == 0' "$(_evidence)"
  [ "$(jq -c '[.suites[0].files[] | [.part_of_run, .pass_count, .timeout]]' "$(_evidence)")" = '[[true,1,false],[false,0,true],[false,0,true]]' ]
  _not_eligible
}

@test "check-merged: at the time limit the run ends hard, and the message names setting and unfinished files" {
  _limit_project 3 hang
  _check
  _stopped_at_limit
}

@test "check-merged: the hard end at the time limit holds without a timeout command" {
  _limit_project 3 hang
  _path_without timeout gtimeout
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _check
  _stopped_at_limit
}

@test "check-merged: the hard end at the time limit holds without perl" {
  if ! command -v timeout >/dev/null; then
    [ "$(uname -s)" = Darwin ]   # neither program: such a host cannot run the check
    return
  fi
  _limit_project 3 hang
  _path_without perl
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _check
  _stopped_at_limit
}

@test "check-merged: a failed test before the time limit is reported together with the limit" {
  _limit_project 3 hang
  _js_file web/src/a.test.ts 'fail one'
  _commit red
  _check
  _exit_is 2
  local result
  result="$(grep -F '**Result:**' "$(_report)")"
  [[ "$result" == *'at least one listed test failed'*'time limit reached'* ]]
  _not_eligible
}

@test "check-merged: a run that is killed before its limit is not called a reached limit" {
  _limit_project 60 killed
  _check
  _exit_is 3
  ! grep -qF 'time limit reached' "$(_report)" || return 1
  grep -F '**Result:**' "$(_report)" | grep -qF 'no test was executed of web/src/b.test.ts'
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
  [[ "$result" == *'vitest'*'exit code 1'*'no listed test failed'* ]]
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
  [[ "$result" == *'web/src/gone.test.ts'*'not part of the run'* ]]
  [[ "$result" == *'web/src/off.test.ts'*'skipped'* ]]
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
  [[ "$output" == *'time limit 60 seconds, test_execution.tier_1.timeout_seconds'* ]]
  sed '/timeout_seconds/d' "$CONFIG" > "$TEST_TMP/none.yaml"
  _check --config "$TEST_TMP/none.yaml"
  _exit_is 0
  [[ "$output" == *'time limit 300 seconds, the default, because test_execution.tier_1.timeout_seconds is not set'* ]]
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
    printf '  tier_2:\n    placement: ci-pre-merge\n    command: "npx vitest run"\n    timeout_seconds: 900\n'; } > "$CONFIG"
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
  _config_js 'pytest && rspec'
  _pick tests/test_a.py
  _exit_is 3
  [[ "$output" == *"tests/test_a.py"*"pytest"* ]]
  _pick tests/a_spec.rb
  _exit_is 3
  [[ "$output" == *"no test runner is known for tests/a_spec.rb"* ]]
  _pick ../outside.test.ts
  _exit_is 3
  [[ "$output" == *"../outside.test.ts"*"outside"* ]]
  run bash "$RUNNER" --pick-runner tests/listed.bats --config "$CONFIG"
  _exit_is 1
  [[ "$output" == *"--pick-runner requires --code-tree"* ]]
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
    grep -F 'Time limit of the check.' "$doc" | grep -F 'timeout_seconds' | grep -F '300' | grep -qF 'container'
    grep -F 'Files of an unknown kind.' "$doc" | grep -F '_test' | grep -qF 'note'
    grep -F 'Tried with real programs.' "$doc" | grep -F 'vitest 2.1.9' | grep -qF 'jest'
  done
}
