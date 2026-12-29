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

# _has <text>: the input holds the text. "grep -q" would end at the first match,
# and the command before it could then fail with a broken pipe.
_has() {
  local input
  input="$(cat)"
  [[ "$input" == *"$1"* ]]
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
# "// coverage" (the project always measures coverage: unless the caller turns it
# off, a coverage folder is written and the runner ends with 1),
# "// needs FILE WORD" (fails unless the first line of FILE is WORD),
# "// no-entry", "// no-report", "// exit N" (after its results), "// killed"
# (ends itself with KILL), "// hang" (goes on for 15 seconds, in a child that ignores TERM),
# "// needs-config WORD" (fails unless its config file has the line "// word WORD"),
# "// needs-ci" (fails unless CI=true), "// temp-file" (leaves a file in .vite-temp).
# The config file is found as the real programs do it: --config from the start
# folder, else upwards from there; jest stops at the first package.json. With
# "// include PREFIX" in it, only files below PREFIX, seen from the start folder,
# are run. With "// projects FOLDER..." in it, a file below one of these folders runs
# from there with the config of that folder; with "// inline-projects" the config
# holds the projects itself and applies as it is. "// needs-here FILE" (fails unless
# FILE is in the folder the test runs in), "// needs-unset NAME" (fails when the
# variable NAME is set). vitest leaves an empty .vite-temp behind when it reads a config file.
_js_runner() {
  local bin="$TREE/${2:+$2/}node_modules/.bin"
  mkdir -p "$bin"
  cat > "$bin/$1" <<SH
#!/bin/sh
printf '%s|%s|%s\n' "$1" "\$(pwd -P)" "\$*" >> "$RAN/js.log"
config="" before=""
for a in "\$@"; do
  case "\$a" in --outputFile=*) out="\${a#--outputFile=}" ;; --config=*) config="\${a#--config=}" ;; esac
  [ "\$before" != "--config" ] || config="\$a"
  file="\$a" before="\$a"
done
if [ -n "\$config" ]; then
  [ -f "\$config" ] || { echo "config not found: \$config"; exit 1; }
else
  dir="\$(pwd -P)"
  while [ "\$dir" != / ]; do
    if [ "$1" = jest ]; then
      for f in "\$dir"/jest.config.*; do [ ! -f "\$f" ] || { config="\$f"; break 2; }; done
      [ ! -f "\$dir/package.json" ] || break
    else
      for f in "\$dir"/vitest.config.* "\$dir"/vite.config.*; do [ ! -f "\$f" ] || { config="\$f"; break 2; }; done
    fi
    dir="\$(dirname "\$dir")"
  done
fi
temp="\$(cd "\$(dirname "\$0")/.." && pwd -P)/.vite-temp"
if [ -n "\$config" ]; then
  for f in \$(sed -n 's|^// projects ||p' "\$config"); do
    case "\$file" in "\$(pwd -P)/\$f"/*) ;; *) continue ;; esac
    cd "\$f" || exit 1
    config=""
    for f in jest.config.* vitest.config.* vite.config.*; do [ ! -f "\$f" ] || config="\$f"; done
    break
  done
fi
if [ -n "\$config" ]; then
  [ "$1" = jest ] || mkdir -p "\$temp"
  only="\$(sed -n 's|^// include ||p' "\$config")"
  case "\${file#"\$(pwd -P)"/}" in "\$only"*) ;; *) echo '{"testResults":[]}' > "\$out"; exit 1 ;; esac
fi
if grep -q '^// temp-file' "\$file"; then mkdir -p "\$temp"; echo x > "\$temp/left.mjs"; fi
bad=""
word="\$(sed -n 's|^// needs-config ||p' "\$file")"
if [ -n "\$word" ]; then { [ -n "\$config" ] && grep -qx "// word \$word" "\$config"; } || bad=needs-config; fi
if grep -q '^// needs-ci' "\$file" && [ "\$CI" != true ]; then bad=needs-ci; fi
word="\$(sed -n 's|^// needs-here ||p' "\$file")"
if [ -n "\$word" ] && [ ! -f "\$word" ]; then bad=needs-here; fi
word="\$(sed -n 's|^// needs-unset ||p' "\$file")"
if [ -n "\$word" ] && printenv "\$word" >/dev/null; then bad=needs-unset; fi
if [ -n "\$bad" ]; then
  printf '{"testResults":[{"name":"%s","status":"failed","assertionResults":[{"fullName":"%s","status":"failed"}]}]}' "\$file" "\$bad" > "\$out"
  exit 1
fi
if grep -q '^// killed' "\$file"; then kill -KILL \$\$; fi
if grep -q '^// hang' "\$file"; then
  (trap '' TERM; sh -c 'echo \$PPID' > "$RAN/child.pid"; for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do sleep 1; done) &
  wait
fi
awk -v file="\$file" -v root="\$(cd "\$(dirname "\$0")/../../.." && pwd)" '
  /^\/\/ no-report/ { none = 1 }
  /^\/\/ no-entry/ { file = file ".other" }
  /^\/\/ needs / {
    word = ""; getline word < (root "/" \$3)
    if (word != \$4) { bad = 1; list = list (list == "" ? "" : ",") "{\"fullName\":\"needs\",\"title\":\"needs\",\"status\":\"failed\"}" }
  }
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
if grep -q '^// coverage' "\$file"; then
  case " \$* " in
    *" --coverage.enabled=false "*|*" --coverage=false "*) ;;
    *) mkdir -p coverage; echo report > coverage/lcov.info; rc=1 ;;
  esac
fi
# No line end: the first result must not be glued to this text.
printf 'ok 1 a line that only looks like a result'
want="\$(sed -n 's|^// exit ||p' "\$file")"
exit "\${want:-\$rc}"
SH
  chmod +x "$bin/$1"
}

# _js_file <path> <line>...: a test file for the stand-in. A "skip NAME" line is
# written as a skip of the file too; "=line" is copied as it is.
_js_file() {
  local path="$TREE/$1"; shift
  mkdir -p "$(dirname "$path")"
  local line
  for line in "$@"; do
    case "$line" in
      =*) printf '%s\n' "${line#=}" ;;
      skip\ *) printf '// %s\nit.skip("%s")\n' "$line" "${line#skip }" ;;
      *) printf '// %s\n' "$line" ;;
    esac
  done > "$path"
}

# _js_project [tier command]: a web folder with one passing test, vitest installed.
_js_project() {
  printf 'node_modules/\n' >> "$TREE/.gitignore"
  _js_file web/src/add.test.ts 'pass adds' 'pass adds # skip nothing' 'skip later'
  printf '{"name":"web","scripts":{"test":"vitest run"}}\n' > "$TREE/web/package.json"
  _js_runner vitest web
  _commit web
  _story '- `web/src/add.test.ts`'
  _config_js "${1:-bats tests && cd web && npx vitest run}"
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
  # It is installed below the folder the command starts in.
  mv "$TEST_TMP/taken" "$TREE/web/node_modules"
  _config_js 'npx vitest run'
  _story '- `web/src/add.test.ts`'
  _refuses 'vitest is not installed' 'in . or above it' 'start in the folder that has them'
}

@test "check-merged: an unreadable package.json is refused, naming it" {
  _js_project
  printf '{ broken\n' > "$TREE/web/package.json"
  _commit broken
  _config_js 'npm test'
  _refuses 'web/package.json' 'not valid JSON' 'web/src/add.test.ts'
}

@test "check-merged: three runners give one suite each and every file runs once" {
  _js_project
  _js_file app/one.spec.tsx 'pass one'
  _js_file app/two.test.js 'pass two' 'pass three'
  printf '{"scripts":{"test":"jest"}}\n' > "$TREE/app/package.json"
  _js_runner jest app
  _commit app
  _config_js 'bats tests && cd web && npx vitest run' '  - name: app' '    language: javascript' '    paths:' '      - "app/**"'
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
  [[ "$(_result)" == *'the run changed the code tree'* ]]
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
  _config_js 'pnpm -r test'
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

@test "check-merged: a script of the start folder is followed before one of the package" {
  _js_project 'npm test'
  _js_runner vitest
  printf '{"scripts":{"test":"vitest run"}}\n' > "$TREE/package.json"
  _js_file web/src/add.test.ts 'pass adds' 'needs-here src/alpha.sh'
  _commit top
  _check
  _exit_is 0
  _ran_in .
  # When it leads to no runner, or the command names the packages, the package decides.
  _js_file web/src/add.test.ts 'pass adds'
  _commit plain
  _config_js 'npm --prefix web test'
  _check
  _exit_is 0
  _ran_in web
  printf '{"scripts":{"test":"turbo run test"}}\n' > "$TREE/package.json"
  _commit turbo
  _config_js 'npm test'
  _check
  _exit_is 0
  _ran_in web
}

@test "check-merged: a start folder that is not certain is refused, with and without --config" {
  _js_project
  _js_runner vitest
  _settings vitest.ci.config.ts 'word top'
  _settings web/vitest.ci.config.ts 'word web'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config web'
  _commit both
  local command
  for command in 'if [ -d web ]; then cd web; fi && npx vitest run' '{ cd web; } && npx vitest run' \
    'test -d web && cd web; npx vitest run' 'pushd web && npx vitest run' 'cd $WEB && npx vitest run' 'cd $X && cd .. && npx vitest run' \
    'cd gone && npx vitest run' 'true || cd web && npx vitest run'; do
    _config_js "$command --config vitest.ci.config.ts"
    _refuses 'web/src/add.test.ts' 'vitest.ci.config.ts, and the folder it starts in is not certain' 'test_cmd' 'UNVERIFIED' || { echo "$command"; return 1; }
    _config_js "$command"
    _refuses 'web/src/add.test.ts' 'in a folder that is not certain' 'test_cmd' 'UNVERIFIED' || { echo "$command"; return 1; }
  done
  _config_js 'cd src && npx vitest run'
  _refuses 'web/src/add.test.ts' 'in the folder src, which does not hold the file'
  # Certain: the cd comes first in its chain, or ends with its brackets.
  for command in 'true; cd web && npx vitest run' 'true && true; cd web; npx vitest run' '[ -d web ] || exit 1 && cd web && npx vitest run' '(true && cd src && true); cd web && npx vitest run'; do
    _config_js "$command --config vitest.ci.config.ts"
    _check
    _exit_is 0 || { echo "$command"; return 1; }
    _ran_in web
  done
}

@test "check-merged: a variable in front of the command is refused by name, and its value is shown nowhere" {
  _js_project
  _js_runner jest web
  local case
  # A test that is red with the variable, and one that is red without it.
  _js_file web/src/add.test.ts 'pass adds' 'needs-unset STRICT'
  _commit strict
  for case in 'cd web && STRICT=s3cret npx vitest run|STRICT' 'cd web && TZ=s3cret npx vitest run|TZ' \
    'cd web && NODE_OPTIONS=--s3cret npx jest|NODE_OPTIONS' 'cd web && env STRICT=s3cret npx jest|STRICT' \
    'cd web && npx cross-env NODE_ENV=s3cret vitest run|NODE_ENV' 'export STRICT=s3cret && cd web && npm test|STRICT' \
    'STRICT=s3cret; export STRICT; cd web && npm test|STRICT' 'cd web && STRICT=s3cret npm test|STRICT' 'STRICT=s3cret npm --prefix web test|STRICT' \
    'cd web && npx dotenv -e s3cret -- vitest run|dotenv' 'cd web && env-cmd -f s3cret vitest run|env-cmd' \
    'cd web && . ./s3cret && npx vitest run|source' 'set -a; cd web && npx vitest run|set' 'unset CI; cd web && npx vitest run|unset' \
    'cd web && STRICT=$(cat s3cret && true) npx vitest run|STRICT' 'cd web && CI=s3cret npx vitest run|CI'; do
    _config_js "${case%|*}"
    _refuses 'web/src/add.test.ts' "with ${case##*|} in front of it, which sets variables" 'config file of' 'UNVERIFIED' || { echo "$case"; return 1; }
    ! cat "$(_report)" "$(_evidence)" - <<<"$output" | grep -q s3cret || { echo "value shown: $case"; return 1; }
  done
  printf '{"scripts":{"test":"STRICT=s3cret vitest run"}}\n' > "$TREE/web/package.json"
  _commit script
  _config_js 'cd web && npm test'
  _refuses 'with STRICT in front of it'
  # Harmless ones, and variables of another command.
  for case in 'cd web && CI=true NODE_ENV=test NO_COLOR=1 FORCE_COLOR=0 npx vitest run' 'STRICT=1 bats tests && cd web && npx vitest run' \
    'set -euo pipefail; cd web && timeout 60 npx --yes vitest run' 'A=$(pwd) && cd web && npx -p vitest vitest run'; do
    _config_js "$case"
    _check
    _exit_is 0 || { echo "$case"; return 1; }
  done
}

@test "check-merged: a test that is red only with the variable of the project's script gets no pass" {
  _js_project 'cd web && npm test'
  printf '{"scripts":{"test":"STRICT=1 vitest run"}}\n' > "$TREE/web/package.json"
  _js_file web/src/add.test.ts 'pass adds' 'needs-unset STRICT'
  _commit strict
  _refuses 'web/src/add.test.ts' 'runs vitest with STRICT in front of it'
  _gate PASSED
  [ "$status" -ne 0 ]
}

@test "check-merged: a test that is green only with the time zone of the project's script is not called failed" {
  _js_project 'cd web && npm test'
  printf '{"scripts":{"test":"TZ=Asia/Tokyo vitest run"}}\n' > "$TREE/web/package.json"
  _js_file web/src/add.test.ts 'fail in every other time zone'
  _commit zone
  _refuses 'web/src/add.test.ts' 'runs vitest with TZ in front of it'
  [[ "$(_result)" == *'NO EVIDENCE'* ]]
}

@test "check-merged: a word in front of the command or a content that is not known is refused by name" {
  _js_project
  local case
  for case in 'cd web && doppler run -- npx vitest run|doppler' 'pnpm --filter web exec vitest run|--filter' \
    'yarn workspace web vitest run|workspace' 'cd web && node --import=x node_modules/.bin/vitest run|--import' 'cd web && env -i npx vitest run|-i'; do
    _config_js "${case%|*}"
    _refuses 'web/src/add.test.ts' "with ${case##*|} in front of it, which this check cannot follow" 'UNVERIFIED' || { echo "$case"; return 1; }
  done
  _config_js 'cd web && npx vitest run $OPTS'
  _refuses 'with $OPTS, and what that stands for is not known'
}

@test "check-merged: the config option of the project's command is passed on, seen from the folder of the command" {
  _js_project
  _settings web/it.config.ts 'word it'
  _settings web/vitest.config.ts 'word unit'
  _js_file web/src/add.test.ts 'pass adds' 'needs-config it'
  _commit config
  local command
  for command in 'cd web && npx vitest run --config it.config.ts' 'cd web && npx vitest run --config=./it.config.ts' \
    '(cd web && pnpm exec vitest -c it.config.ts run)' 'cd web && yarn vitest run -c=it.config.ts --coverage' \
    'cd tests && cd ../web && node_modules/.bin/vitest run --config it.config.ts' 'cd tree/web; npx vitest@3 --config it.config.ts'; do
    _config_js "$command"
    _check
    _exit_is 0 || { echo "$command"; return 1; }
    _ran_in web
  done
  jq -e '.suites[0].command | contains("cd web && vitest run --config it.config.ts")' "$(_evidence)"
  _gate PASSED
  _exit_is 0
  # The command stands in package.json, or gets the option from outside.
  printf '{"scripts":{"test":"vitest run --config it.config.ts"}}\n' > "$TREE/web/package.json"
  _commit script
  _config_js 'npm test'
  _check
  _exit_is 0
  printf '{"scripts":{"test":"vitest run"}}\n' > "$TREE/web/package.json"
  _commit plain
  for command in 'npm test -- --config it.config.ts' 'pnpm test -c it.config.ts'; do
    _config_js "$command"
    _check
    _exit_is 0 || { echo "$command"; return 1; }
  done
  # npm keeps an option without "--" for itself.
  _config_js 'cd web && npm test --config it.config.ts'
  _check
  _exit_is 2
  _ran_in web
  ! tail -n 1 "$RAN/js.log" | grep -q 'it.config.ts' || return 1
  # The script of the top, with a config file in a folder below.
  _js_runner vitest
  printf '{"scripts":{"test:it":"vitest run --config web/it.config.ts"}}\n' > "$TREE/package.json"
  _commit top
  _config_js 'npm run test:it'
  _check
  _exit_is 0
  _ran_in .
  # What a pair of brackets changes ends with it.
  _config_js '(cd tests && bats .) && npx vitest run --config web/it.config.ts'
  _check
  _exit_is 0
  _ran_in .
  _js_runner jest
  _config_js 'npx jest -c web/it.config.ts'
  _check
  _exit_is 0
  grep '^jest|' "$RAN/js.log" | _has '--config web/it.config.ts'
}

@test "check-merged: a config option that cannot be followed is refused by name" {
  _js_project
  _settings web/it.config.ts 'word it'
  _settings web/unit.config.ts 'word unit'
  _commit config
  local case
  for case in 'npx vitest run && cd web && npx vitest run|more than once' \
    'cd web && npx vitest run --config gone.config.ts|gone.config.ts, which is not a file' \
    'cd web && npx vitest run --config ../../outside.ts|outside.ts, which is not a file' \
    'cd web && npx vitest run --config|--config' \
    'cd web && npx vitest run --config it.config.ts -c unit.config.ts|more than one' \
    'cd $HOME && npx vitest run --config it.config.ts|folder' \
    'cd web && npx vitest run --config it.config.ts && npx vitest run --config unit.config.ts|more than once' \
    'cd web && npx vitest run && npx vitest run --config it.config.ts|more than once'; do
    _config_js "${case%|*}"
    _refuses 'web/src/add.test.ts' "${case##*|}" 'test_cmd' 'UNVERIFIED' || { echo "$case"; return 1; }
  done
}

@test "check-merged: an option that changes tests or settings is refused by name, a harmless one is ignored" {
  _js_project
  _js_runner jest web
  local option
  for option in --root --dir=src --project --mode=ci --environment -t --exclude --globals --workspace; do
    _config_js "cd web && npx vitest run $option x"
    _refuses 'web/src/add.test.ts' "option ${option%%=*}" 'test_cmd' 'UNVERIFIED' || { echo "$option"; return 1; }
  done
  for option in --selectProjects --testPathPattern=x --env=jsdom --rootDir --setupFiles; do
    _config_js "cd web && npx jest $option x"
    _refuses 'web/src/add.test.ts' "option ${option%%=*}" || { echo "$option"; return 1; }
  done
  # Also behind a script of package.json.
  printf '{"scripts":{"test":"vitest run --project unit"}}\n' > "$TREE/web/package.json"
  _commit script
  _config_js 'npm test'
  _refuses 'option --project'
  _config_js 'cd web && npx vitest run --reporter=verbose --reporter json --outputFile.json=x --coverage.provider v8 --coverage --watch=false --no-color --silent --passWithNoTests --maxWorkers 2 --bail 1 src/'
  _check
  _exit_is 0
  _config_js 'cd web && npx jest --ci --runInBand -i --verbose --coverageDirectory=x --watchAll=false --forceExit'
  _check
  _exit_is 0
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

@test "check-merged: the files of one runner share the smallest of their time limits" {
  _js_project
  _js_file app/one.test.ts 'pass one'
  printf '{"scripts":{"slow":"vitest run"}}\n' > "$TREE/app/package.json"
  _js_runner vitest app
  _commit app
  { printf 'project_path: tree\ntest_execution:\n'
    printf '  tier_1:\n    placement: local\n    command: "npm run slow"\n    timeout_seconds: 700\n'
    printf '  tier_2:\n    placement: ci-pre-merge\n    command: "npm test"\n    timeout_seconds: 50\n'; } > "$CONFIG"
  local list
  for list in 'web/src/add.test.ts app/one.test.ts' 'app/one.test.ts web/src/add.test.ts'; do
    _story "- \`${list% *}\`" "- \`${list#* }\`"
    _check
    _exit_is 0
    [[ "$output" == *'time limit 50 seconds, test_execution.tier_2.timeout_seconds'* ]] || { echo "$output"; return 1; }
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
  mkdir -p "$TREE/more" "$TREE/app" "$TREE/t" "$TREE/plain"
  _js_file more/b.test.ts 'pass b'
  printf 'x\n' > "$TREE/app/tests.py"
  printf 'x\n' > "$TREE/t/x.t"
  printf 'x\n' > "$TREE/plain/a.txt"
  _commit more
  _story '- `web/src/add.test.ts`, all of `more/*.test.ts` too' '- `more/` (new tests)' '- `plain/`' '- `web/src/`' '- `app/tests.py`' '- `t/x.t`'
  _check
  _exit_is 0
  local text notes
  notes="$(grep -F '**Note:**' "$(_report)")"
  for text in 'more/*.test.ts' 'more/ ' 'app/tests.py' 't/x.t'; do
    [[ "$notes" == *"$text"* ]] || { echo "missing: $text in: $notes"; return 1; }
  done
  # A folder without tests, and one whose tests are all listed, need no note.
  [[ "$notes" != *plain/* && "$notes" != *web/src/* ]]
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

@test "check-merged: control characters reach neither terminal nor report nor evidence" {
  _go_project
  local esc=$'\033' name
  _go_file api/calc/plain_test.go - 'TestPlain|t.Run("x \x1b[31m y", func(t *testing.T) { t.Fatal("red") })' \
    'TestSkips|t.Skip("off \x1b]0;PWNED\x07 \x1b[2J \u009b2J")'
  _commit control
  _story '- `api/calc/plain_test.go`'
  _plain_outputs() {
    jq -e . "$(_evidence)" > /dev/null
    [ "$(cat "$(_report)" "$(_evidence)" - <<<"$output" | LC_ALL=C tr -d '\011\012\040-\176\200-\377' | wc -c | tr -d ' ')" = 0 ]
    ! cat "$(_report)" "$(_evidence)" - <<<"$output" | LC_ALL=C grep -q "$(printf '\302\233')" || return 1
    ! jq -r '.. | strings' "$(_evidence)" | LC_ALL=C grep -q "$esc" || return 1
  }
  _check
  _exit_is 2
  _plain_outputs
  grep -F 'TestPlain/x_' "$(_report)" | _has 'not ok'
  # File names: one that runs, and one that is refused.
  name="tests/a${esc}cb.bats"
  mv "$TREE/tests/listed.bats" "$TREE/$name"
  _commit name
  _story "- \`$name\`"
  _check
  _exit_is 0
  _plain_outputs
  printf '%s\n' "@test \"red ${esc}c name\" {" false '}' > "$TREE/tests/red.bats"
  _commit red
  _story '- `tests/red.bats`'
  _check
  _exit_is 2
  grep -qF 'not ok 1 red' "$(_report)"
  _plain_outputs
  _story "- \`tests/gone${esc}c.bats\`"
  _check
  _exit_is 3
  _plain_outputs
  _story '- `api/calc/plain_test.go`' "- \`api/gone${esc}c_test.go\`"
  _check
  _exit_is 3
  _plain_outputs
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

# _go_command <command of tier 1> [command of tier 2]
_go_command() {
  { printf 'project_path: tree\ntest_execution:\n'
    printf '  tier_1:\n    placement: local\n    command: "%s"\n    timeout_seconds: 120\n' "$1"
    [ -z "${2:-}" ] || printf '  tier_2:\n    placement: ci-pre-merge\n    command: "%s"\n    timeout_seconds: 900\n' "$2"
  } > "$CONFIG"
}

@test "check-merged: a variable in front of go test is refused by name, and its value is shown nowhere" {
  _go_project
  _go_file api/calc/strict_test.go - 'TestStrict|if os.Getenv("STRICT") != "" { t.Fatal("strict") }'
  _commit strict
  _story '- `api/calc/strict_test.go`'
  local case
  for case in 'STRICT=s3cret go test ./...|STRICT' 'cd api && env STRICT=s3cret go test ./...|STRICT' \
    'export STRICT=s3cret; go test ./...|STRICT' 'CI=true go test ./...|CI' 'GOFLAGS=-s3cret go test ./...|GOFLAGS'; do
    _go_command "${case%|*}"
    _go_refuses 'api/calc/strict_test.go' "runs go with ${case##*|} in front of it, which sets variables" 't.Setenv' 'UNVERIFIED' || { echo "$case"; return 1; }
    ! cat "$(_report)" "$(_evidence)" - <<<"$output" | grep -q s3cret || { echo "value shown: $case"; return 1; }
  done
  # The tier with the build tag of the file runs it, not the first one that names go.
  _story '- `api/calc/store_test.go`'
  _go_command 'STRICT=1 go test ./...' 'cd api && DB=s3cret go test -tags=integration ./...'
  _go_refuses 'api/calc/store_test.go' 'test_execution.tier_2.command runs go with DB in front of it'
  _go_command 'STRICT=1 go test ./...' 'cd api && go test -tags=integration ./...'
  _check
  _exit_is 0
}

@test "check-merged: options of go test that change a result are not passed on, and the report names them" {
  _go_project
  _story '- `api/calc/plain_test.go`'
  _go_command 'cd api && go test -race --short -vet=off -v -count=1 -timeout 5m -coverprofile=c.out ./... -args -deep'
  _check
  _exit_is 0
  grep -F '**Note:**' "$(_report)" | _has "options of the project's go test command that this check does not pass on: -args, -race, -short, -vet;"
  jq -e '[.diagnostics[] | select(startswith("options of the project"))] | length == 1' "$(_evidence)"
  ! jq -r '.suites[].command' "$(_evidence)" | grep -qE 'race|short|deep' || return 1
  _gate PASSED
  _exit_is 0
  _go_command 'cd api && go test -v -count=1 -tags=integration ./...'
  _check
  _exit_is 0
  ! grep -qF '**Note:**' "$(_report)" || return 1
}

@test "check-merged: a conditional Go skip is not taken for the written one of a test with a longer name" {
  _go_project
  _go_file api/calc/names_test.go - 'TestA|if len(os.Args) > 0 { t.Skip("no service") }' \
    '=func TestAB(t *testing.T) { t.Skip("later") }'
  _commit names
  _story '- `api/calc/names_test.go`' '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [[ "$(_result)" == *'skipped by the run: TestA (no service)'* ]] || { _result; return 1; }
  [[ "$(_result)" != *'TestAB ('* ]] || { _result; return 1; }
  _not_eligible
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

# ---------- Go tests, run with the real go command ----------

# _go_file <path> <build line or -> <NAME|body, or =line>...: a Go test file.
# "NAME|body" is a test function, "=line" is copied as it is.
_go_file() {
  local path="$TREE/$1" build="$2" package item; shift 2
  mkdir -p "$(dirname "$path")"
  package="$(basename "$(dirname "$path")")"
  { [ "$build" = - ] || printf '%s\n\n' "$build"
    printf 'package %s\n\nimport (\n\t"flag"\n\t"os"\n\t"os/exec"\n\t"testing"\n\t"time"\n)\n\n' "${GO_PACKAGE:-$package}"
    printf 'var _, _, _, _, _ = flag.Lookup, os.Args, exec.Command, testing.Short, time.Now\n\n'
    for item in "$@"; do
      case "$item" in
        =*) printf '%s\n' "${item#=}" ;;
        *) printf 'func %s(t *testing.T) { os.WriteFile("%s/go-%s", nil, 0o644); %s }\n' "${item%%|*}" "$RAN" "${item%%|*}" "${item#*|}" ;;
      esac
    done; } > "$path"
}

# _go_module <folder>: its go.mod, written here because a committed one would be
# taken for a module of this repository.
_go_module() {
  mkdir -p "$TREE/$1"
  printf 'module example.com/%s\n\ngo 1.21\n' "$1" > "$TREE/$1/go.mod"
}

# _go_project: a module below the top of the repository. Its package calc has a
# plain test and one behind a build tag. A missing go fails the test.
_go_project() {
  command -v go >/dev/null || { echo 'the go command is needed for this test'; return 1; }
  # One build cache for all tests of this run, outside of the checkout.
  export GOCACHE="$BATS_RUN_TMPDIR/gocache"
  _go_module api
  _go_file api/calc/plain_test.go - 'TestPlain|'
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|'
  _go_config
  _commit go
}

_go_config() { # _go_config [limit of tier 1] [limit of tier 2]
  { printf 'project_path: tree\ntest_execution:\n'
    printf '  tier_1:\n    placement: local\n    command: "bats tests && go test ./..."\n    timeout_seconds: %s\n' "${1:-120}"
    printf '  tier_2:\n    placement: ci-pre-merge\n    command: "cd api && go test -tags=integration ./..."\n    timeout_seconds: %s\n' "${2:-900}"
  } > "$CONFIG"
}

# _go_refuses <text>...: refused before anything ran.
_go_refuses() {
  _refuses "$@"
  [ -z "$(ls "$RAN")" ] || { echo "something ran: $(ls "$RAN")"; return 1; }
}

# _go_shim <sh lines>: a go command that runs the lines first, then the real one.
_go_shim() {
  local real; real="$(command -v go)"
  mkdir -p "$TEST_TMP/shim"
  { printf '#!/usr/bin/env bash\n%s\n' "$1"; printf 'exec "%s" "$@"\n' "$real"; } > "$TEST_TMP/shim/go"
  chmod +x "$TEST_TMP/shim/go"
}

_result() { grep -F '**Result:**' "$(_report)"; }

# One line per listed Go file: path, part of the run, executed, skipped.
_go_files() {
  jq -r --arg t "$(cd "$TREE" && pwd -P)/" '[.suites[] | select(.name == "go") | .files[]
    | "\(.file | ltrimstr($t)):\(.part_of_run):\(.pass_count + .fail_count):\(.skip_count)"] | sort | join(" ")' "$(_evidence)"
}

@test "check-merged: listed Go tests run from their own module with the tags of their build line" {
  _go_project
  _go_module tools
  _go_file tools/lint/lint_test.go - 'TestLint|'
  # Not listed, in the same package: it must not run.
  _go_file api/calc/other_test.go - 'TestOther|t.Fatal("not listed")'
  _commit modules
  _story '- `tests/listed.bats`' '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`' '- `tools/lint/lint_test.go`'
  _check
  _exit_is 0
  [ -e "$RAN/go-TestPlain" ]
  [ -e "$RAN/go-TestStore" ]
  [ -e "$RAN/go-TestLint" ]
  [ ! -e "$RAN/go-TestOther" ]
  [ "$(jq -r '[.suites[] | "\(.name):\(.pass_count):\(.exit_code)"] | sort | join(" ")' "$(_evidence)")" = 'bats:1:0 go:3:0' ]
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:1:0 api/calc/store_test.go:true:1:0 tools/lint/lint_test.go:true:1:0' ]
  # Module folder, tags and time limit of every run.
  [ "$(jq -c '[.suites[] | select(.name == "go") | .files[] | [.module_folder, .build_tags, .time_limit_seconds > 110, .time_limit_seconds > 800]] | sort' "$(_evidence)")" \
    = '[["api",[],true,false],["api",["integration"],true,true],["tools",[],true,false]]' ]
  grep -F 'api/calc/store_test.go' "$(_report)" | grep -F 'module api' | grep -F 'tags integration' | _has 'time limit'
  _gate PASSED
  _exit_is 0
}

@test "go: plain go test leaves a tagged file out and ends with 0" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|t.Fatal("broken")'
  cd "$TREE/api"
  run go test -v ./calc
  _exit_is 0
  [[ "$output" == *TestPlain* ]]
  [[ "$output" != *TestStore* ]]
  run go test -v -tags=integration ./calc
  _exit_is 1
}

@test "check-merged: a failing Go test behind a build tag is run and reported as failed" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|t.Fatal("broken")'
  _commit red
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 2
  grep -qE '^not ok .*TestStore' "$(_report)"
  _not_eligible
}

@test "check-merged: without the tag in the go command the left-out file is named and nothing passes" {
  _go_project
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _go_shim 'if [ "$1" = test ]; then for a in "$@"; do shift; case "$a" in -tags=*) ;; *) set -- "$@" "$a" ;; esac; done; fi'
  PATH="$TEST_TMP/shim:$PATH" _check
  _exit_is 3
  [ ! -e "$RAN/go-TestStore" ]
  [[ "$(_result)" == *'api/calc/store_test.go'*'not part of the run'* ]]
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:1:0 api/calc/store_test.go:false:0:0' ]
  _not_eligible
}

@test "check-merged: a package reported as ok without an entry for the listed file is no proof" {
  _go_project
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _go_shim 'case "$*" in test*TestStore*)
    printf "%s\n" "{\"Action\":\"run\",\"Package\":\"p\",\"Test\":\"TestPlain\"}" "{\"Action\":\"pass\",\"Package\":\"p\",\"Test\":\"TestPlain\"}" \
      "{\"Action\":\"output\",\"Package\":\"p\",\"Output\":\"ok  p 0.1s TestStore\\n\"}" "{\"Action\":\"pass\",\"Package\":\"p\"}"; exit 0 ;; esac'
  PATH="$TEST_TMP/shim:$PATH" _check
  _exit_is 3
  [[ "$(_result)" == *'api/calc/store_test.go'*'not part of the run'* ]]
  _not_eligible
}

@test "check-merged: a Go file that this host cannot compile is refused by name before anything runs" {
  _go_project
  local other=windows; [ "$(go env GOHOSTOS)" != windows ] || other=linux
  _go_file api/calc/host_test.go "//go:build $other && integration" 'TestHost|'
  _go_file "api/calc/name_${other}_test.go" - 'TestName|'
  _go_file api/calc/never_test.go '//go:build ignore' 'TestNever|'
  _go_file api/calc/cgo_test.go '//go:build cgo' 'TestCgo|'
  _go_file loose/loose_test.go - 'TestLoose|'
  _commit host
  _story '- `tests/listed.bats`' '- `api/calc/plain_test.go`' '- `api/calc/host_test.go`'
  _go_refuses 'api/calc/host_test.go' "//go:build $other && integration" 'cannot be met on this host'
  _story '- `api/calc/plain_test.go`' "- \`api/calc/name_${other}_test.go\`"
  _go_refuses "api/calc/name_${other}_test.go" 'its file name'
  _story '- `api/calc/plain_test.go`' '- `api/calc/never_test.go`'
  _go_refuses 'api/calc/never_test.go' '//go:build ignore'
  _story '- `api/calc/plain_test.go`' '- `api/calc/cgo_test.go`'
  CGO_ENABLED=0 _go_refuses 'api/calc/cgo_test.go' '//go:build cgo'
  _story '- `api/calc/plain_test.go`' '- `loose/loose_test.go`'
  _go_refuses 'loose/loose_test.go' 'no go.mod above it'
}

@test "check-merged: build lines of every form get the tags they need, contradicting ones in separate runs" {
  _go_project
  _go_file api/calc/not_test.go '//go:build !integration' 'TestNot|'
  _go_file api/calc/or_test.go '//go:build (e2e || integration) && !slow' 'TestOr|'
  _go_file api/calc/and_test.go '//go:build e2e && slow && go1.18' 'TestAnd|'
  _go_module old
  printf 'module example.com/old\n\ngo 1.16\n' > "$TREE/old/go.mod"
  _go_file old/calc/old_test.go '// +build e2e,!slow' 'TestOld|'
  _commit forms
  _story '- `api/calc/store_test.go`' '- `api/calc/not_test.go`' '- `api/calc/or_test.go`' '- `api/calc/and_test.go`' '- `old/calc/old_test.go`'
  _check
  _exit_is 0
  # For "e2e || integration" the tag that a tier names is taken.
  [ "$(jq -Sc '[.suites[0].files[] | {(.file | split("/") | last): .build_tags}] | add' "$(_evidence)")" \
    = '{"and_test.go":["e2e","slow"],"not_test.go":[],"old_test.go":["e2e"],"or_test.go":["integration"],"store_test.go":["integration"]}' ]
  [ "$(jq '.suites[0].pass_count' "$(_evidence)")" = 5 ]
}

@test "check-merged: a Go build line with too many tags to try is refused by name" {
  _go_project
  _go_file api/calc/many_test.go '//go:build a1 && a2 && a3 && a4 && a5 && a6 && a7' 'TestMany|'
  _commit many
  _story '- `api/calc/plain_test.go`' '- `api/calc/many_test.go`'
  _go_refuses 'api/calc/many_test.go' 'more than 6 tags' 'verdict=UNVERIFIED'
}

@test "check-merged: a listed Go helper file is part of the run it was compiled into, and refused alone" {
  _go_project
  _go_file api/calc/helper_test.go '//go:build integration' '=func help(t *testing.T) { t.Helper() }'
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|help(t)'
  _commit helper
  _story '- `api/calc/helper_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 0
  [ "$(_go_files)" = 'api/calc/helper_test.go:true:0:0 api/calc/store_test.go:true:1:0' ]
  _gate PASSED
  _exit_is 0
  mv "$RAN" "$TEST_TMP/ran-before"; mkdir "$RAN"
  _story '- `api/calc/helper_test.go`' '- `api/calc/plain_test.go`'
  _go_refuses 'api/calc/helper_test.go' 'holds no test' 'list a test file of its package'
}

@test "check-merged: a Go skip is intended only as the first statement of its test, every other one stops the pass" {
  _go_project
  _story '- `api/calc/store_test.go`'
  local body
  for body in 'if os.Getenv("DB") == "" { t.Skip("requires minio") }' 'if os.Getenv("DB") == "" { t.Skipf("set %s=1 to run", "DB") }' \
    'x := 1; _ = x; t.Skip("flaky on Tuesdays")' 'away(t)' 'func() { t.Skip("later") }()' '{ t.SkipNow() }' \
    't.Run("one", func(t *testing.T) { t.Skip("later") })' '/* t.Skip() */ _ = "{ t.Skip()"; t.SkipNow()'; do
    _go_file api/calc/store_test.go '//go:build integration' 'TestStore|' "=func away(t *testing.T) { t.Skip(\"no text helps\") }" \
      "=func TestSkips(t *testing.T) { $body }"
    _commit "run $body"
    _check
    _exit_is 3
    [[ "$(_result)" == *'skipped by the run: TestSkips'*'api/calc/store_test.go'*'start the service'*'UNVERIFIED'*'first statement'* ]] \
      || { _result; return 1; }
    # The text without file and line, and no word that is said to have decided.
    [[ "$(_result)" != *'_test.go:'* && "$(_result)" != *'stopped by'* ]] || { _result; return 1; }
    _not_eligible
  done
  # The evidence says it once.
  [ "$(jq '[.diagnostics[] | select(contains("TestSkips"))] | length' "$(_evidence)")" = 1 ]
  for body in 't.Skip("the database server is not decided yet") }' 't.Skipf("needs %s", "minio"); t.Fatal("no") }' 't.SkipNow() }' \
    $'\n\n\t// a remark { with t.Fatal\n\t/* and\n\tanother */ t.Skip(\n\t\t"docker")\n\tt.Fatal("no")\n}'; do
    _go_file api/calc/store_test.go '//go:build integration' 'TestStore|' "=func TestSkips(t *testing.T) { $body"
    _commit "written $body"
    _check
    _exit_is 0
    grep -F 'TestSkips (skip: ' "$(_report)"
  done
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|' \
    $'=func TestSkips(\n\ttb *testing.T,\n) {\n\ttb.Skip("the server is not decided yet")\n}' $'=func FuzzSkips(f *testing.F) {\n\tf.Skip("later")\n}'
  _commit forms
  _check
  _exit_is 0
  grep -qF 'api/calc/store_test.go: TestSkips (skip: the server is not decided yet)' "$(_report)"
  _gate PASSED
  _exit_is 0
}

@test "check-merged: a Go test that fails itself while its subtests pass is named as failed" {
  _go_project
  _go_file api/calc/plain_test.go - 'TestPlain|t.Run("one", func(t *testing.T) {}); t.Error("after the subtests")'
  _commit parent
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 2
  grep -qE '^not ok [0-9]+ TestPlain$' "$(_report)"
  jq -e '.suites[0] | .pass_count == 1 and .fail_count == 1' "$(_evidence)"
  _not_eligible
}

@test "check-merged: a Go test that only prints the words of a failed build is not a failed build" {
  _go_project
  _go_file api/calc/plain_test.go - 'TestPlain|os.Stdout.WriteString("saw [build failed] in log\nFAIL\tx [build failed]\n")'
  _commit words
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 0
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:1:0' ]
}

@test "check-merged: a Go test whose subtests were all skipped is not an executed test" {
  _go_project
  _go_file api/calc/plain_test.go - 'TestPlain|t.Run("one", func(t *testing.T) { t.Skip("later") })'
  _commit subtests
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:0:1' ]
  [[ "$(_result)" == *'all its tests were skipped'* ]]
  _not_eligible
}

@test "check-merged: a vitest test that skips itself in the run stops the pass, a skip written into the file does not" {
  _js_project
  local line
  for line in '' "it.skipIf(!process.env.DB)('later', () => {})" "(process.env.DB ? it : it.skip)('later', () => {})" "// it.skip('later')"; do
    _js_file web/src/add.test.ts 'pass adds' '=// skip later' "=$line"
    _commit "skip $line"
    _check
    _exit_is 3
    [[ "$(_result)" == *'later'*'web/src/add.test.ts'*'start the service'*'UNVERIFIED'* ]] || { _result; return 1; }
    _not_eligible
  done
  # Beside a skip that is written into the file, one that is decided in the run
  # still stops: the report does not say which of them was skipped.
  local word
  for word in "skipIf|it.skipIf(!process.env.DB)('x', () => {})" "runIf|describe.runIf(process.env.DB)('x', () => {})" \
    "skip()|it('x', (ctx) => { if (!process.env.DB) ctx.skip() })" "skip()|it('x', ({ skip }) => { skip('no database') })" \
    "it.skip|const maybe = process.env.DB ? it : it.skip"; do
    _js_file web/src/add.test.ts 'pass adds' 'skip later' "=${word#*|}"
    _commit "beside $word"
    _check
    _exit_is 3
    [[ "$(_result)" == *'later'*"stopped by \"${word%%|*}\""*'into their own file'*'UNVERIFIED'* ]] || { _result; return 1; }
    _not_eligible
  done
  for word in "skip:|it('x', { skip: !process.env.DB }, () => {})" ".only|it.only('one', () => {})" "fit|fit('one', () => {})" \
    "only:|it('one', { only: true }, () => {})"; do
    _js_file web/src/add.test.ts 'pass adds' 'skip later' "=${word#*|}"
    _commit "option $word"
    _check
    _exit_is 3
    [[ "$(_result)" == *'later'*"stopped by \"${word%%|*}\""*'UNVERIFIED'* ]] || { _result; return 1; }
    [ "${word%%|*}" = skip: ] || [[ "$(_result)" == *'left out'*'remove'* ]] || { _result; return 1; }
    _not_eligible
  done
  # Without a skipped test nothing was left out, and a remark is no option.
  _js_file web/src/add.test.ts 'pass adds' "=it.only('adds', () => {})"
  _commit 'only one'
  _check
  _exit_is 0
  _js_file web/src/add.test.ts 'pass adds' 'skip later' '=  // skip: see the .only below'
  _commit remark
  _check
  _exit_is 0
  for line in "  it.skip('later', () => {})" "describe.skip('x', () => {" "test.concurrent.skip.each([1])('later', () => {})" "it.todo('later')" "xit('later', () => {})"; do
    _js_file web/src/add.test.ts 'pass adds' '=// skip later' "=$line"
    _commit "written $line"
    _check
    _exit_is 0
    grep -qF 'web/src/add.test.ts: later (skip:' "$(_report)"
  done
}

@test "check-merged: a Go run at the time limit ends with its child process, before the limit of go itself" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' \
    "TestStore|c := exec.Command(\"sh\", \"-c\", \"trap '' TERM; echo \$\$ > $RAN/child.pid; for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do sleep 1; done\"); c.Run()"
  _go_file api/calc/zlast_test.go '//go:build integration' 'TestLast|'
  _commit hang
  _go_config 120 8
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`' '- `api/calc/zlast_test.go`'
  _check
  _exit_is 3
  local child
  child="$(cat "$RAN/child.pid")"
  [ -n "$child" ]
  if kill -0 "$child" 2>/dev/null; then kill -9 "$child"; echo 'the child process was still there'; return 1; fi
  [[ "$(_result)" == *'time limit reached'*'go'*'8 seconds'*'test_execution.tier_2.timeout_seconds'* ]]
  [[ "$(_result)" == *'not finished: api/calc/store_test.go, api/calc/zlast_test.go'* ]]
  [[ "$(_result)" != *'failed'* ]]
  [ ! -e "$RAN/go-TestLast" ]
  _not_eligible
}

@test "check-merged: the time limit of the project is passed on to go test" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' \
    "TestStore|os.WriteFile(\"$RAN/limit\", []byte(flag.Lookup(\"test.timeout\").Value.String()), 0o644)"
  _commit limit
  _story '- `api/calc/store_test.go`'
  _check
  _exit_is 0
  # Tier 2 names the tag: 900 seconds and a little more, not the 10 minutes of go.
  [[ "$(cat "$RAN/limit")" == 15m* ]] || { cat "$RAN/limit"; return 1; }
}

@test "check-merged: Go files of different tiers do not share one time limit" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|time.Sleep(4 * time.Second)'
  _commit slow
  # Fill the build cache, so that the short limit is not used up by compiling.
  (cd "$TREE/api" && go test -run '^$' ./calc && go test -run '^$' -tags=integration ./calc)
  _go_config 3 60
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 0
  jq -e '.suites | length == 1' "$(_evidence)"
}

@test "check-merged: a missing Go module is refused, nothing is downloaded and go.mod stays as it is" {
  _go_project
  _go_file api/calc/dep_test.go - 'TestDep|'
  sed 's|"flag"|"flag"; _ "example.invalid/dep"|' "$TREE/api/calc/dep_test.go" > "$TEST_TMP/dep"
  cp "$TEST_TMP/dep" "$TREE/api/calc/dep_test.go"
  _commit dep
  _story '- `api/calc/dep_test.go`'
  _tree_state > "$TEST_TMP/before"
  # Not even when the user lets go change go.mod on its own.
  GOFLAGS=-mod=mod GOPROXY=direct _go_refuses 'api/calc/dep_test.go' 'example.invalid/dep' 'go mod download'
  _tree_state > "$TEST_TMP/after"
  cmp "$TEST_TMP/before" "$TEST_TMP/after"
}

@test "check-merged: vendored packages and a go.work of the checkout are used, a go.work above it is not" {
  _go_project
  _go_module lib
  mkdir -p "$TREE/lib/sum" "$TREE/api/vendor/example.com/dep"
  printf 'package sum\n\nfunc Two() int { return 2 }\n' > "$TREE/lib/sum/sum.go"
  _go_file api/calc/work_test.go - 'TestWork|if sum.Two() != 2 { t.Fatal() }'
  sed 's|"flag"|"example.com/lib/sum"; "flag"|' "$TREE/api/calc/work_test.go" > "$TEST_TMP/work"
  cp "$TEST_TMP/work" "$TREE/api/calc/work_test.go"
  mv "$TREE/api/vendor" "$TEST_TMP/vendor"
  _commit work
  printf 'go 1.21\n\nuse (\n\t./tree/api\n\t./tree/lib\n)\n' > "$TEST_TMP/go.work"
  _story '- `api/calc/work_test.go`'
  _go_refuses 'api/calc/work_test.go' 'example.com/lib/sum'
  printf 'go 1.21\n\nuse (\n\t./api\n\t./lib\n)\n' > "$TREE/go.work"
  _commit go-work
  _check
  _exit_is 0
  mv "$TREE/go.work" "$TEST_TMP/used.work"
  mkdir -p "$TREE/api/vendor/example.com/lib/sum"
  cp "$TREE/lib/sum/sum.go" "$TREE/api/vendor/example.com/lib/sum/"
  printf '\nrequire example.com/lib v1.0.0\n' >> "$TREE/api/go.mod"
  printf '# example.com/lib v1.0.0\n## explicit; go 1.21\nexample.com/lib/sum\n' > "$TREE/api/vendor/modules.txt"
  _commit vendor
  _check
  _exit_is 0
}

@test "check-merged: a Go package that does not compile, or a test that panics, fails the check" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|nope()'
  _commit build
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 2
  grep -E '^not ok .*could not be built' "$(_report)" | _has 'undefined: nope'
  _not_eligible
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|panic("boom")' 'TestAfter|'
  _commit panic
  _check
  _exit_is 2
  grep -qE '^not ok .*TestStore' "$(_report)"
  _not_eligible
}

@test "check-merged: a TestMain that ends without running the tests is not a pass" {
  _go_project
  _go_file api/calc/main_test.go - '=func TestMain(m *testing.M) { os.Exit(0) }'
  _commit main
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [[ "$(_result)" == *'api/calc/plain_test.go'*'not part of the run'* ]]
  _not_eligible
}

@test "check-merged: Go test names come from code, not from comments or texts" {
  _go_project
  _go_file api/calc/names_test.go - '=/*' '=func TestInComment(t *testing.T) {' '=*/' \
    '=var text = `' '=func TestInText(t *testing.T) {' '=`' '=func Testify() string { return text + "/*" }' 'Test_real|Testify()' \
    '=func FuzzSeed(f *testing.F) { f.Add(1); f.Fuzz(func(t *testing.T, n int) {}) }' \
    '=func ExampleTestify() {}' '=func BenchmarkIt(b *testing.B) { b.Fatal("benchmarks do not run") }'
  _commit names
  _story '- `api/calc/names_test.go`'
  _check
  _exit_is 0
  # The real test and the seed of the fuzz test; an example without output does not run.
  [ "$(_go_files)" = 'api/calc/names_test.go:true:2:0' ]
}

@test "check-merged: a Go test name that two files of the package share is no proof" {
  _go_project
  GO_PACKAGE=calc_test _go_file api/calc/outer_test.go - 'TestPlain|'
  _commit twice
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [[ "$output" == *'more than one result for TestPlain'* ]]
  _not_eligible
}

@test "check-merged: a Go file with only benchmarks is not a pass and says why" {
  _go_project
  _go_file api/calc/bench_test.go - '=func BenchmarkIt(b *testing.B) {}'
  _commit bench
  _story '- `api/calc/bench_test.go`'
  _go_refuses 'api/calc/bench_test.go' 'holds no test' 'benchmarks do not count'
}

@test "check-merged: a missing go command and a file name that fits two modules are refused" {
  _go_project
  _go_module tools
  _go_file tools/calc/plain_test.go - 'TestPlain|'
  _commit two
  _story '- `plain_test.go`'
  _go_refuses 'plain_test.go'
  _story '- `api/calc/plain_test.go`'
  _path_without go
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _go_refuses 'api/calc/plain_test.go' 'go is not installed'
}

@test "check-merged: the evidence of a Go run uses only fields the schema declares" {
  _go_project
  _go_file api/calc/helper_test.go - '=func help() {}'
  _commit helper
  _story '- `api/calc/plain_test.go`' '- `api/calc/helper_test.go`'
  _check
  _exit_is 0
  jq -e --slurpfile s "$SCRIPTS_DIR/../schemas/execution-evidence.schema.json" '$s[0].properties.suites.items.properties.files.items.properties as $p
    | all(.suites[].files[]; (keys - ($p | keys)) == [] and has("module_folder") and has("build_tags") and has("time_limit_seconds"))' "$(_evidence)"
}

@test "runner: --pick-runner names the module folder and the time limit of a Go file" {
  _go_project
  _pick api/calc/plain_test.go
  _exit_is 0
  [ "$output" = "$(printf 'go\tapi\t120\ttest_execution.tier_1.command')" ]
  # The tier whose command names the tag gives the limit.
  _pick api/calc/store_test.go
  _exit_is 0
  [ "$output" = "$(printf 'go\tapi\t900\ttest_execution.tier_1.command')" ]
}

@test "runner: a Go file is found through a link to the code tree, with and without a go.work" {
  _go_project
  ln -s "$TREE" "$TEST_TMP/link"
  _pick api/calc/store_test.go "$TEST_TMP/link"
  _exit_is 0
  printf 'go 1.21\n\nuse ./api\n' > "$TREE/go.work"
  _pick api/calc/store_test.go "$TEST_TMP/link"
  _exit_is 0
  [ "$output" = "$(printf 'go\tapi\t900\ttest_execution.tier_1.command')" ]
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
  [[ "$output" != *'TESTS PASSED'* ]]
  local result; result="$(grep -F '**Result:**' "$(_report)")"
  [[ "$result" == *'time limit reached'*'test_execution.tier_1.timeout_seconds'*'tests/never.bats'* ]]
  [[ "$result" != *'tests/listed.bats'* ]]
  [[ "$result" != *'failed'* ]]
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

# ---------- before and after merge, tests of other stories ----------

# _checkout <commit>: a clean checkout of that commit in a folder of its own,
# with the runner of the web folder installed, as a reviewer makes one.
_checkout() {
  local dir="$TEST_TMP/checkout-$1"
  if [ ! -d "$dir" ]; then
    git -C "$REPO" worktree add -q --detach "$dir" "$1"
  fi
  TREE="$dir"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  [ ! -e "$TREE/web/package.json" ] || _js_runner vitest web
}

# _merge_story <branch>: a squash merge, so that the merged commit is another one.
_merge_story() {
  git -C "$REPO" checkout -q main
  git -C "$REPO" merge -q --squash "$1" >/dev/null
  git -C "$REPO" commit -qm "merge $1"
}

# _new_rows: the story file as it is before a review.
_new_rows() { _story "${LISTED[@]}"; }

_row_of() { awk -F'|' -v gate=" $1 " '$2 == gate { gsub(/ /, "", $3); print $3 }' "$STORY"; }

_record() { # _record <gate>
  run bash "$GATE" update --story "$KEY" --gate "$1" --verdict PASSED --sha "$HEAD_X" \
    --repo "$TREE" --report "$(_report)" --execution-evidence "$(_evidence)"
}

# Both rows are recorded as PASSED for exactly the checked commit.
_both_rows_pass() {
  _new_rows
  _check
  _exit_is 0 || return 1
  [ "$(jq -r .head_sha "$(_evidence)")" = "$HEAD_X" ] || return 1
  local gate
  for gate in 'Test Automation' 'Test Review'; do
    _record "$gate"
    _exit_is 0 || return 1
    grep -F "| $gate | PASSED |" "$STORY" | _has "| $HEAD_X |" || return 1
  done
}

# Neither row can be recorded as PASSED. For the last try the Test Automation row
# is a PASSED of this commit, written by hand, so that Test Review is refused
# because of the evidence.
_both_rows_refused() { # _both_rows_refused <exit code of the check>
  _new_rows
  _check
  _exit_is "$1" || return 1
  _record 'Test Automation'
  _exit_is 1 || return 1
  [ "$(_row_of 'Test Automation')" = UNVERIFIED ] || return 1
  sed -e 's/^| Review | Status | Report |.*/| Review | Status | Report | Reviewed SHA |/' -e 's/^|---|---|---|.*/|---|---|---|---|/' \
    -e "s/^\(| [A-Z][A-Za-z ]* | UNVERIFIED | — |\).*/\1 absent |/" \
    -e "s/^| Test Automation |.*/| Test Automation | PASSED | report.md | $HEAD_X |/" "$STORY" > "$TEST_TMP/by-hand"
  cp "$TEST_TMP/by-hand" "$STORY"
  _record 'Test Review'
  _exit_is 1 || return 1
  [[ "$output" == *evidence* ]] || { printf '%s\n' "$output" >&2; return 1; }
  [ "$(_row_of 'Test Review')" = UNVERIFIED ]
}

# _repo: a repository with a Go module and a web folder, on branch main.
_repo() {
  _js_project
  _go_project
  printf 'package calc\n\nfunc Add(a, b int) int { return a + b }\n' > "$TREE/api/calc/calc.go"
  _config_js 'bats tests && (cd web && npx vitest run) && go test -tags=integration ./...'
  _commit project
  REPO="$TREE"
  git -C "$REPO" branch -M main
}

# _before_and_after <go|ts>: a story with a new test, checked at its branch
# commit and at the merged commit; green, then red, then not run.
_before_and_after() {
  _repo
  local state file commit branch
  for state in green red skipped; do
    git -C "$REPO" checkout -q -b "story-$1-$state" main
    TREE="$REPO"
    case "$1" in go) file="api/calc/${state}_test.go" ;; *) file="web/src/$state.test.ts" ;; esac
    case "$1:$state" in
      go:green)   _go_file "$file" '//go:build integration' 'TestNew|if Add(1, 2) != 3 { t.Fatal("sum") }' ;;
      go:red)     _go_file "$file" '//go:build integration' 'TestRed|t.Fatal("broken")' ;;
      go:skipped) _go_file "$file" '//go:build integration' 'TestSkipped|t.Skip("later")' ;;
      ts:green)   _js_file "$file" 'pass new' ;;
      ts:red)     _js_file "$file" 'pass new' 'fail broken' ;;
      ts:skipped) _js_file "$file" 'skip later' ;;
    esac
    _commit "$state"
    branch="$HEAD_X"
    _merge_story "story-$1-$state"
    LISTED=("- \`$file\`")
    for commit in "$branch" "$(git -C "$REPO" rev-parse main)"; do
      _checkout "$commit"
      case "$state" in
        green) _both_rows_pass ;;
        red) _both_rows_refused 2 ;;
        skipped) _both_rows_refused 3 ;;
      esac || { echo "$state at $commit" >&2; return 1; }
    done
  done
}

@test "check-merged: a Go story can record both rows before and after its merge, and neither when a test failed or did not run" {
  _before_and_after go
}

@test "check-merged: a TypeScript story can record both rows before and after its merge, and neither when a test failed or did not run" {
  _before_and_after ts
}

@test "check-merged: a story whose only listed test is an unchanged file records both rows before and after its merge" {
  _repo
  git -C "$REPO" checkout -q -b story main
  printf 'package calc\n\nfunc Add(a, b int) int { return b + a }\n' > "$TREE/api/calc/calc.go"
  _commit story
  local branch="$HEAD_X" file commit
  _merge_story story
  for file in tests/listed.bats web/src/add.test.ts api/calc/store_test.go; do
    [ -z "$(git -C "$REPO" diff --name-only main~1 main -- "$file")" ]
    LISTED=('- `api/calc/calc.go`' "- \`$file\` (run, not changed)")
    for commit in "$branch" "$(git -C "$REPO" rev-parse main)"; do
      _checkout "$commit"
      _both_rows_pass || { echo "$file at $commit" >&2; return 1; }
      jq -e --arg f "/$file" '[.suites[].files[].file] | length == 1 and (.[0] | endswith($f))' "$(_evidence)"
    done
  done
}

# _product <Go expression> <word>: the product code of both languages.
_product() {
  printf 'package calc\n\nfunc Add(a, b int) int { return %s }\n' "$1" > "$TREE/api/calc/calc.go"
  printf '%s\n' "$2" > "$TREE/web/src/add.ts"
}

# The key of another story, put together here because it is made up.
OTHER="E$((2))-S$((7))"

# _later_test <file> <with-fix|alone>: the story of this test merges first, then
# another story brings the missing test, whose name holds that story's key.
_later_test() {
  local own other="$OTHER" file="$1" name="TestE2S7_${2%%-*}"
  TREE="$REPO"
  if [ "$2" = with-fix ]; then _product 'a - b' broken; else _product '0 + a + b' fixed; fi
  _commit "merge story"
  own="$HEAD_X"
  case "$file" in
    *.go) _go_file "$file" - "$name|"'if Add(1, 2) != 3 { t.Fatal("sum") }' ;;
    *) _js_file "$file" "pass $other adds" 'needs web/src/add.ts fixed' ;;
  esac
  LISTED=('- `api/calc/calc.go`' "- \`$file\` (run, not changed)")
  if [ "$2" = with-fix ]; then
    # Without the fix that comes with it the test fails.
    _commit "test without the fix"
    _checkout "$HEAD_X"
    _both_rows_refused 2 || return 1
    grep -qE "^not ok .*($name|needs)\$" "$(_report)" || { cat "$(_report)" >&2; return 1; }
    TREE="$REPO"
    git -C "$TREE" reset -q --soft "$own"
    _product 'a + b' fixed
  fi
  _commit "merge $other"
  _checkout "$HEAD_X"
  _both_rows_pass || return 1
  jq -e --arg f "/$file" '[.suites[].files[]] | length == 1 and (.[0].file | endswith($f))
    and .[0].part_of_run == true and .[0].pass_count == 1 and .[0].fail_count == 0' "$(_evidence)" || return 1
  # At the commit of the story itself the file does not exist.
  mv "$RAN" "$TEST_TMP/ran-$own"; mkdir "$RAN"
  _checkout "$own"
  _new_rows
  _refuses "$file" || return 1
  [ -z "$(ls "$RAN")" ] || { echo "something ran: $(ls "$RAN")" >&2; return 1; }
}

@test "check-merged: a Go test that came in with another story counts at that commit and is refused at the story's own" {
  _repo
  _later_test api/calc/e2_s7_sum_test.go alone
  _later_test api/calc/e2_s7_diff_test.go with-fix
}

@test "check-merged: a TypeScript test that came in with another story counts at that commit and is refused at the story's own" {
  _repo
  _later_test "web/src/$OTHER-sum.test.ts" alone
  _later_test "web/src/$OTHER-diff.test.ts" with-fix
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
    grep -F 'Folder and settings of vitest and jest.' "$doc" | grep -F -- '--config' | grep -F -- '--root' | grep -F 'test_cmd' | grep -F 'never the value' | _has 'forceExit'
    grep -F 'Go tests.' "$doc" | grep -F 'go.mod' | grep -F 'build' | grep -F 'go mod download' | grep -F -- '-race' | _has 'Benchmarks'
    grep -F 'Skipped tests.' "$doc" | grep -F '.skip' | grep -F 'first statement' | grep -F '.only' | grep -F 'container' | grep -F 'their own file' | _has 'UNVERIFIED'
    grep -F 'Any commit of the story.' "$doc" | grep -F 'before' | _has 'clean checkout'
    grep -F 'Existing tests are enough.' "$doc" | grep -F '(run, not changed)' | grep -F 'another story' | _has 'refused'
  done
}
