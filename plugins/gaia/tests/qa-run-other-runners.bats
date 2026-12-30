#!/usr/bin/env bats
# qa-run-other-runners.bats
#
# The local test run of the QA review (qa-test-runner.sh --require-story-scope) with
# listed Go, vitest, jest and Python tests, and what review-gate.sh makes of its
# evidence. Go tests run with the real go command. vitest, jest and pytest are
# stand-ins that write the report of the real program; the fixtures are in
# test-automate-check-merged.bash.
#
# A missing script or a missing go fails these tests. No test here is skipped.

load 'test_helper.bash'
load 'test-automate-check-merged.bash'

# ---------- Go and TypeScript ----------

_whole_project_tier() { # _whole_project_tier <tier command> [extra tier line]
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n    command: "%s"\n    timeout_seconds: 60\n' "$1"
    [ -z "${2:-}" ] || printf '    %s\n' "$2"
    printf 'stacks:\n  - name: api\n    language: go\n    paths: ["api/**"]\n    test_cmd: "cd api && go test ./..."\n'
    printf '  - name: web\n    language: typescript\n    paths: ["web/**"]\n    test_cmd: "cd web && npx vitest run"\n'
  } > "$CONFIG"
}

@test "qa run: listed Go and TypeScript tests run on their own beside every whole-project tier" {
  _js_project
  _go_project
  _go_file api/calc/unlisted_test.go - 'TestUnlisted|t.Fatal("not listed")'
  _commit both
  _story '- `api/calc/plain_test.go`' '- `web/src/add.test.ts`'
  local tier
  for tier in "touch $RAN/full-suite && pnpm test" 'go test ./...' 'vitest run' "touch $RAN/full-suite && pnpm test|required: false"; do
    _whole_project_tier "${tier%%|*}" "$([ "$tier" = "${tier#*|}" ] || printf '%s' "${tier#*|}")"
    _qa; _exit_is 0 || return 1
    [ ! -e "$RAN/full-suite" ] && [ ! -e "$RAN/go-TestUnlisted" ] || return 1
    _qa_is '[.suites[].name] == ["go", "vitest"] and all(.suites[]; .exit_code == 0 and .required == true)
      and .suites[0].pass_count == 1 and .suites[1].pass_count == 2 and .suites[1].skip_count == 1
      and (.suites[0].command | contains("go test")) and (.suites[1].command | contains("vitest run"))
      and all(.suites[].files[]; .part_of_run == true)
      and any(.diagnostics[]; contains("in place of the command of test_execution.tier_1.command"))' || return 1
  done
  _qa_passes
}

@test "qa run: bats, Go and TypeScript tests give one suite each, a red one stops the PASSED" {
  _js_project
  _go_project
  _whole_project_tier 'bats tests/'
  _story '- `tests/listed.bats`' '- `api/calc/plain_test.go`' '- `web/src/add.test.ts`'
  _qa_passes
  _qa_is '[.suites[].name] == ["bats", "go", "vitest"]'
  [ -e "$RAN/listed" ]
  _js_file web/src/red.test.ts 'fail breaks'
  _commit red
  _story '- `tests/listed.bats`' '- `web/src/red.test.ts`'
  _qa; _exit_is 0
  _qa_is '.suites[1].fail_count == 1 and .suites[1].exit_code != 0'
  _qa_row_refused
}

@test "qa run: a listed test that cannot run stops everything before it starts and is named" {
  _js_project
  _go_project
  _whole_project_tier 'bats tests/'
  local good='- `tests/listed.bats`' path
  printf 'class LoginTest {}\n' > "$TREE/tests/LoginTest.java"
  printf 'x\n' > "$TREE/tests/a_spec.rb"
  printf 'x\n' > "$TREE/tests/login_test.robot"
  _commit kinds
  for path in tests/gone.bats web/src/gone.test.ts web/src/gone.spec.ts api/calc/gone_test.go tests/test_gone.py tests/LoginTest.java tests/a_spec.rb tests/login_test.robot; do
    _story "$good" "- \`$path\`"
    _qa_refuses "$path" || { echo "$path"; return 1; }
  done
  # Not in the commit: another commit would be recorded than the one that ran.
  _js_file web/src/new.test.ts 'pass new'
  _story "$good" '- `web/src/new.test.ts`'
  _qa_refuses web/src/new.test.ts 'not found in the reviewed commit'
}

@test "qa run: a tier that cannot be narrowed still refuses, and without required scope it still runs" {
  _config
  sed "s|command: .*|command: \"touch $RAN/full-suite\"|" "$CONFIG" > "$CONFIG.new"; mv "$CONFIG.new" "$CONFIG"
  _story '- `tests/listed.bats`'
  _qa_refuses 'cannot be narrowed'
  _go_project
  sed "s|command: .*|command: \"touch $RAN/full-suite\"|" "$CONFIG" > "$CONFIG.new"; mv "$CONFIG.new" "$CONFIG"
  _story '- `api/calc/plain_test.go`'
  _qa_refuses api/calc/plain_test.go 'no test runner is configured'
  run bash "$RUNNER" --story-key "$KEY" --workdir "$OUT/qa" --config "$CONFIG" --context local --story-file "$STORY" --code-tree "$TREE"
  _exit_is 0
  [ -e "$RAN/full-suite" ]
}

@test "qa run: a story with only bats files gets no runner plan, also by absolute path" {
  _story "- \`$TREE/tests/listed.bats\`"
  _qa_passes
  _qa_is '[.suites[].name] == ["tier_1"] and .diagnostics == [] and (.suites[0].files | length == 1)
    and (.suites[0].files[0] | has("part_of_run") | not)'
  [ ! -e "$RAN/alpha-extra" ]
  # A program in a test folder that may be a test does not run, and the evidence says so.
  printf 'x\n' > "$TREE/tests/thing.sh"
  _commit thing
  _story '- `tests/listed.bats`' '- `tests/thing.sh`'
  _qa_passes
  _qa_is '(.diagnostics | length) == 1 and (.diagnostics[0] | contains("not clear whether they are tests: tests/thing.sh"))'
  # A file that is on disk but not in the commit runs as before.
  _bats_file fresh "touch '$RAN/fresh'"
  _story '- `tests/listed.bats`' '- `tests/fresh.bats`'
  _qa; _exit_is 0
  [ -e "$RAN/fresh" ]
}

@test "qa run: a bats file found for a listed source runs beside a Go test, or is named when it has no runner" {
  _go_project
  _whole_project_tier 'bats tests/'
  _story '- `src/alpha.sh`' '- `api/calc/plain_test.go`'
  _qa_passes
  [ -e "$RAN/alpha-extra" ]
  rm "$RAN/alpha-extra"
  _whole_project_tier 'go test ./...'
  _qa; _exit_is 0
  [ ! -e "$RAN/alpha-extra" ]
  _qa_is 'any(.diagnostics[]; contains("tests/alpha-extra.bats"))'
}

@test "qa run: without a listed test the test files beside the sources run" {
  _js_project
  _go_project
  _py_project
  _go_file api/calc/sum_test.go - 'TestSum|'
  printf 'package calc\n' > "$TREE/api/calc/sum.go"
  printf 'x\n' > "$TREE/web/src/add.ts"
  printf 'x\n' > "$TREE/src/sum.py"
  _commit sources
  _whole_project_tier 'pytest'
  _story '- `api/calc/sum.go`' '- `web/src/add.ts`' '- `src/sum.py`'
  _qa; _exit_is 0
  _qa_is 'any(.diagnostics[]; contains("found by name, not listed") and contains("tests/test_sum.py"))'
  _qa_is '[.suites[].name] == ["go", "pytest", "vitest"] and ([.suites[].files[].file | sub(".*/"; "")] == ["sum_test.go", "test_sum.py", "add.test.ts"])'
  [ ! -e "$RAN/go-TestPlain" ]
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  _story '- `src/alpha.sh`' '- `api/calc/sum.go`'
  _qa_refuses tests/alpha-extra.bats 'list the tests in the File List'
  printf 'x\n' > "$TREE/src/lonely.py"
  _commit lonely
  _story '- `src/lonely.py`'
  _qa_refuses 'list the tests in the File List'
}

@test "qa run: a test found by name is taken only when no other file has its name or the name of the source" {
  _py_project
  printf 'x\n' | tee "$TREE/src/sum.py" > "$TREE/src/calc.py"
  _py_file tests/fixtures/app/test_sum.py 'pass test_fixture'
  printf '[pytest]\naddopts = --ignore=tests/fixtures --import-mode=importlib\n' > "$TREE/pytest.ini"
  _commit one
  _story '- `src/sum.py`'
  _qa_passes
  # Another package's source with the same name.
  mkdir -p "$TREE/lib"; printf 'x\n' > "$TREE/lib/sum.py"
  _commit source
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  _qa_refuses src/sum.py lib/sum.py tests/test_sum.py 'list the tests in the File List'
  # A second test with the name, in a folder that is not looked into.
  git -C "$TREE" rm -q lib/sum.py
  _py_file tests/pkg/test_sum.py 'fail test_other'
  _commit test
  _qa_refuses tests/test_sum.py tests/pkg/test_sum.py 'list the tests in the File List'
  # The only test with the name lies where nobody would expect it.
  _py_file more/deep/test_calc.py 'pass test_calc'
  _commit far
  _story '- `src/calc.py`'
  _qa_refuses more/deep/test_calc.py 'list the tests in the File List'
}

@test "qa run: a test or a source in a folder with a letter such as e-acute is found by name" {
  _py_project
  local folder other
  folder="$(printf '\303\251')" other="$(printf 'b\303\251"c')"
  mkdir -p "$TREE/src" "$TREE/$folder"
  printf 'x\n' | tee "$TREE/src/calc.py" > "$TREE/$folder/only.py"
  _py_file tests/test_calc.py 'pass test_calc'
  _py_file "$folder/test_only.py" 'pass test_only'
  _commit letters
  # A red one beside a green one with the same name is not passed over.
  _story '- `src/calc.py`'
  local path
  for path in "$folder/test_calc.py" "$other/test_calc.py"; do
    _py_file "$path" 'fail test_other'
    _commit red
    _qa_refuses tests/test_calc.py "$path" 'list the tests in the File List' || return 1
    git -C "$TREE" rm -q "$path"
    _commit gone
  done
  # The same for a second source with the name.
  printf 'x\n' > "$TREE/$folder/calc.py"
  _commit source
  _qa_refuses "$folder/calc.py" tests/test_calc.py 'list the tests in the File List'
  # The only test of the source lies there: it runs.
  _story "- \`$folder/only.py\`"
  _qa_passes
  _qa_is '[.suites[0].files[].file | sub(".*/"; "")] == ["test_only.py"]'
}

@test "qa run: a listed file of a fixture folder is not run, and named" {
  _js_project
  _whole_project_tier 'bats tests/'
  local path
  for path in tests/fixtures/app/test_app.py web/fixture/a.test.ts api/testdata/a_test.go; do
    mkdir -p "$(dirname "$TREE/$path")"; printf 'x\n' > "$TREE/$path"
  done
  _commit fixtures
  _story '- `tests/listed.bats`' '- `tests/fixtures/app/test_app.py`' '- `web/fixture/a.test.ts`' '- `api/testdata/a_test.go`'
  _qa_passes
  _qa_is '(.diagnostics | length) == 1 and (.diagnostics[0] | contains("fixture folder") and contains("tests/fixtures/app/test_app.py")) and [.suites[].name] == ["tier_1"]'
  _story '- `web/src/add.test.ts`' '- `tests/fixtures/app/test_app.py`' '- `web/fixture/a.test.ts`' '- `api/testdata/a_test.go`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("fixture folder") and contains("tests/fixtures/app/test_app.py") and contains("web/fixture/a.test.ts") and contains("api/testdata/a_test.go"))'
  _check; _exit_is 0
  grep -qF 'web/fixture/a.test.ts' "$(_report)"
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  _story '- `tests/fixtures/app/test_app.py`'
  _qa_refuses 'list the tests in the File List'
}

@test "qa run: a tier without a command does not stop tests that have a runner, and is named" {
  _js_project
  _whole_project_tier x
  sed '/command: "x"/d' "$CONFIG" > "$CONFIG.new"; mv "$CONFIG.new" "$CONFIG"
  _story '- `web/src/add.test.ts`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("tier_1") and contains("no command"))'
  _story '- `web/src/add.test.ts`' '- `tests/listed.bats`'
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  _qa_refuses tests/listed.bats
}

@test "qa run: without jq the gate refuses a story with other tests than bats, and no other" {
  _js_project
  _whole_project_tier 'bats tests/'
  _path_without jq
  _qa_no_jq() { PATH="$TEST_TMP/path" _qa_gate PASSED; }
  _story '- `web/src/add.test.ts`'
  _qa; _exit_is 0
  _qa_no_jq; _exit_is 1
  [[ "$output" == *jq* ]]
  grep -q '^| QA Tests | UNVERIFIED' "$STORY"
  # The evidence may be of a run that did not know the file.
  _story '- `tests/listed.bats`'
  _qa; _exit_is 0
  _story '- src/alpha.sh' '- `web/src/add.test.ts`'
  _qa_no_jq; _exit_is 1
  [[ "$output" == *jq* ]]
}

# ---------- A run that proves nothing ----------

@test "qa run: Go results without an entry for the listed file, or without any test, back no PASSED" {
  _go_project
  _whole_project_tier 'go test ./...'
  _story '- `api/calc/plain_test.go`'
  mkdir -p "$TEST_TMP/shim"
  { printf '#!/bin/sh\ncase "$1 $* " in test*" -json "*) ;; *) exec "%s" "$@" ;; esac\n' "$(command -v go)"
    printf '%s\n' 'echo "{\"Action\":\"output\",\"Package\":\"example.com/api/calc\",\"Output\":\"ok  \\texample.com/api/calc\\t0.01s\\n\"}"' \
      'echo "{\"Action\":\"pass\",\"Package\":\"example.com/api/calc\",\"Elapsed\":0.01}"'; } > "$TEST_TMP/shim/go"
  chmod +x "$TEST_TMP/shim/go"
  local saved="$PATH"
  PATH="$TEST_TMP/shim:$PATH" _qa
  _exit_is 0
  _qa_is '.suites[0].pass_count == 0 and .suites[0].fail_count == 0 and .suites[0].files[0].part_of_run == false'
  _qa_row_refused api/calc/plain_test.go 'not part of the run'
  # The same beside a file that did run.
  _bats_file listed "touch '$RAN/listed'"
  _whole_project_tier 'bats tests/'
  _story '- `tests/listed.bats`' '- `api/calc/plain_test.go`'
  PATH="$TEST_TMP/shim:$PATH" _qa
  _exit_is 0
  _qa_row_refused api/calc/plain_test.go
  [ "$PATH" = "$saved" ]
}

@test "qa run: a file whose tests were all skipped, or that skips itself in the run, backs no PASSED" {
  _js_project
  _go_project
  _js_file web/src/later.test.ts 'skip later'
  _go_file api/calc/self_test.go - 'TestRuns|' 'TestSelf|if os.Getenv("DB_FOR_TEST") == "" { t.Skip("no database") }'
  _commit skips
  _whole_project_tier 'pnpm test'
  _story '- `web/src/add.test.ts`' '- `web/src/later.test.ts`'
  _qa; _exit_is 0
  _qa_row_refused web/src/later.test.ts 'all its tests were skipped'
  _story '- `api/calc/self_test.go`'
  _qa; _exit_is 0
  _qa_row_refused TestSelf 'skipped by the run'
  # Beside tests that ran, a skip that is written into the file is no obstacle.
  _story '- `web/src/add.test.ts`'
  _qa_passes
}

@test "qa run: evidence whose notes cannot be read backs no PASSED, and the reason is said" {
  _js_project
  _story '- `web/src/add.test.ts`'
  _qa; _exit_is 0
  jq '.diagnostics = "text"' "$(_qa_evidence)" > "$OUT/broken.json"
  mv "$OUT/broken.json" "$(_qa_evidence)"
  _qa_row_refused 'cannot be read'
}

# ---------- Module folder, build tags, time limit ----------

@test "qa run: a Go test behind a build tag runs with its tag, and one that fails is seen" {
  _go_project
  _go_file api/calc/red_test.go '//go:build integration' 'TestRed|t.Fatal("red when it runs")'
  _go_file api/calc/strange_test.go '//go:build strange' 'TestStrange|'
  _commit tags
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _qa_passes
  _qa_is '[.suites[0].files[] | [.module_folder, .build_tags]] | sort == [["api", []], ["api", ["integration"]]]'
  [ -e "$RAN/go-TestStore" ]
  _story '- `api/calc/plain_test.go`' '- `api/calc/red_test.go`'
  _qa; _exit_is 0
  _qa_is '.suites[0].fail_count == 1'
  _qa_row_refused
  # A module of its own folder that does not exist: refused before anything runs.
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  mkdir -p "$TREE/loose"
  _go_file loose/loose_test.go - 'TestLoose|'
  _commit loose
  _story '- `api/calc/plain_test.go`' '- `loose/loose_test.go`'
  _qa_refuses loose/loose_test.go
}

_qa_limit_go() {
  _go_project
  _go_file api/calc/slow_test.go - 'TestSlow|time.Sleep(20 * time.Second)'
  _commit slow
  _go_config 2
  _story '- `api/calc/slow_test.go`'
  _qa; _exit_is 0 || return 1
  _qa_is '.suites[0].timeout == true and .suites[0].exit_code != 0
    and ([.diagnostics[] | select(startswith("time limit reached") and contains("test_execution.tier_1.timeout_seconds"))] | length == 1)' || return 1
  _qa_row_refused
}

_qa_limit_py() {
  _py_project
  _py_file tests/test_slow.py '=def test_slow(): time.sleep(15)'
  _commit slow
  sed 's/timeout_seconds: 60/timeout_seconds: 2/' "$CONFIG" > "$CONFIG.new"; mv "$CONFIG.new" "$CONFIG"
  _story '- `tests/test_slow.py`'
  _qa; _exit_is 0 || return 1
  _qa_is '.suites[0].timeout == true and any(.diagnostics[]; startswith("time limit reached") and contains("test_execution.tier_1.timeout_seconds"))' || return 1
  _qa_row_refused
}

@test "qa run: a reached time limit names its setting and backs no PASSED" {
  _together _qa_limit_go _qa_limit_py
}

# ---------- A test that came in with another story ----------

_qa_later() { # _qa_later <file> <name of its test>
  _js_project
  _go_project
  _whole_project_tier 'pnpm test'
  local analyzer="$SCRIPTS_DIR/../skills/gaia-qa-tests/scripts/phase3a-collect.sh" stack=go-dev result
  case "$1" in *.ts) stack=ts-dev ;; esac
  # The coverage check reads the tests of a TypeScript file from its text.
  case "$1" in *.ts) _js_file "$1" "pass $2" "=it(\"$2\", () => {})" ;; *) _go_file "$1" - "$2|" ;; esac
  _commit later
  mv "$STORY" "$TEST_TMP/story.unused"
  STORY="$IMPLEMENTATION_ARTIFACTS/epic-demo/$KEY-demo/story.md"
  mkdir -p "$(dirname "$STORY")"
  _story "- \`$1\` (run, not changed)"
  awk '/^### File List/ { print "## Acceptance Criteria\n\n- [x] **AC1:** Given a, when b, then c.\n" } { print }' "$STORY" > "$STORY.new"
  mv "$STORY.new" "$STORY"
  _qa_passes || return 1
  _qa_is ".head_sha == \"$HEAD_X\" and ([.suites[].files[]] | length == 1 and .[0].pass_count == 1 and (.[0].file | endswith(\"/$1\")))" || return 1
  mkdir -p "$OUT/collect-MET" "$OUT/collect-MISSING"
  for result in MET MISSING; do
    if [ "$result" = MET ]; then
      jq -n --arg f "$1" --arg t "$2" '{entries: [{ac: "AC1", file: $f, test: $t}]}' > "$(dirname "$STORY")/test-ac-map.json"
    else
      printf '{"entries":[]}\n' > "$(dirname "$STORY")/test-ac-map.json"
    fi
    run bash "$analyzer" --story-key "$KEY" --story-file "$STORY" --output-dir "$OUT/collect-$result" --test-dir "$TREE" --stack "$stack"
    jq -e --arg want "$result" '(.checks[0].ac_results[] | select(.ac_id == "AC1") | .status == "MET") == ($want == "MET")' \
      "$OUT/collect-$result/analysis-results.json" >/dev/null || { cat "$OUT/collect-$result/analysis-results.json" >&2; return 1; }
  done
  printf '{"findings":[]}\n' > "$OUT/findings.json"
  run bash "$SCRIPTS_DIR/verdict-resolver.sh" --skill gaia-review-qa --analysis-results "$OUT/collect-MISSING/analysis-results.json" \
    --llm-findings "$OUT/findings.json" --execution-evidence "$(_qa_evidence)"
  [[ "$output" != *APPROVE* ]] || { printf '%s\n' "$output" >&2; return 1; }
}

@test "qa run: a test that came in with another story is run and counted at the later commit" {
  local other="E$((2))-S$((7))"
  _together "_qa_later api/calc/e2_s7_sum_test.go TestE2S7Sum" "_qa_later web/src/$other-sum.test.ts $other-adds"
}

# ---------- Python ----------

@test "pytest: listed Python tests run one by one, and nothing is left in the checkout" {
  _py_project
  local before; before="$(_tree_state)"
  PYTEST_ADDOPTS='-k nothing' _qa
  _exit_is 0
  _qa_is '.suites[0].name == "pytest" and .suites[0].pass_count == 2 and .suites[0].fail_count == 0 and .suites[0].files[0].part_of_run == true'
  _qa_gate PASSED; _exit_is 0
  [ "$before" = "$(_tree_state)" ]
  # Settings of the reviewer do not reach the run.
  [ "$(cut -d'|' -f4 "$RAN/py.log")" = unset ]
  [ -z "$(ls -d "${TMPDIR:-/tmp}"/*.cache 2>/dev/null)" ]
  _check; _exit_is 0
  _gate PASSED; _exit_is 0
}

@test "pytest: only the tests of the listed file run, in the project's own call" {
  _py_project 'pytest tests'
  _py_file tests/test_other.py "=def test_o(): open('$RAN/other', 'w')"
  _py_file tests/test_red.py 'fail test_r'
  _commit others
  _qa_passes
  [ ! -e "$RAN/other" ]
  _qa_is '.suites[0].command == "(cd . && pytest tests)" and (.suites[0].files | length) == 1'
  [[ "$(cat "$RAN/py.log")" == *' tests|'* && "$(cat "$RAN/py.log")" != *test_sum* ]]
}

@test "pytest: failures, load errors, empty files and runs without an end back no PASSED" {
  _py_project
  _py_file tests/more/test_a.py 'pass test_a'
  _commit more
  local name line want
  while IFS='|' read -r name line want; do
    rm -f "$TREE"/tests/test_x_*.py
    _py_file "tests/test_x_$name.py" 'pass test_a' "$line"
    [ "$name" != empty ] || _py_file tests/test_x_empty.py '=x = 1'
    _commit "$name"
    _story '- `tests/test_sum.py`' "- \`tests/test_x_$name.py\`"
    _qa; _exit_is 0 || return 1
    _qa_is "$want" || { echo "$name"; return 1; }
    _qa_row_refused || { echo "$name"; return 1; }
  done <<'EOF'
red|fail test_b[< & "c"]|.suites[0].fail_count == 1 and .suites[0].pass_count == 3
load|=import not_there|.suites[0].fail_count == 4 and .suites[0].pass_count == 0
empty||[.suites[0].files[].part_of_run] == [true, false] and any(.diagnostics[]; contains("collects no test from") and contains("test_x_empty.py"))
gone|=def test_b(): os._exit(0)|[.suites[0].files[].part_of_run] == [true, false]
exit|=import atexit; atexit.register(os._exit, 1)|any(.diagnostics[]; contains("ended with exit code 1") and contains("tests/test_x_exit.py"))
EOF
  _py_file tests/test_x_red.py 'fail test_b[< & "c"]'
  _commit red
  _story '- `tests/test_x_red.py`'
  _check; _exit_is 2
  grep -qF 'test_b[< & "c"]' "$(_report)"
}

@test "pytest: a skip counts as intended only when a mark right above that test writes it into the file" {
  _py_project
  _py_file tests/test_marks.py 'pass test_a[x # skip y]' 'skip test_later' 'xfail test_known' '=other = lambda f: f' '=@unittest.skip("later")' '=class TestLater(unittest.TestCase):' \
    '=    def test_one(self): pass' '=    class Inner: pass' '=class TestMixed:' \
    '=    @pytest.mark.skip(' '=        reason="later (see 7), not \"now\"",' '=    )  # until then' '=    @other' '=    # why' '=    @pytest.mark.parametrize("p", ["a-b"])' '=    def test_two(self, p): pass'
  _py_file tests/test_short.py 'pass test_a' '=from pytest import fixture, mark' '=@mark.skip(reason="later :) if ever")' '=def test_b(): pass' \
    '=@mark.skip  # later' '=def test_c(): pass' '=@mark.xfail(reason="bug", strict=False)' '=def test_d(): assert 0' '=def skip(n): return n'
  _commit marks
  _story '- `tests/test_marks.py`' '- `tests/test_short.py`'
  _qa_passes
  _qa_is '.suites[0].files[0].skip_count == 4 and any(.suites[0].files[0].skipped_tests[]; .name == "TestLater.test_one")
    and any(.suites[0].files[0].skipped_tests[]; .name == "TestMixed.test_two[a-b]" and .reason == "later (see 7), not \"now\"")'
  # One for each other way: the file always holds a written skip of another test too.
  local n=0 text
  while IFS= read -r text; do
    n=$((n + 1))
    { printf 'import pytest, unittest\nfrom pytest import skip as leave\nno_db = True\nkeep = lambda f: f\nneeds_db = pytest.mark.skipif(no_db, reason="x")\n'
      printf '@pytest.fixture\ndef db(): pytest.skip("no db")\ndef test_a(): pass\n@pytest.mark.skip\ndef test_c(): pass\n%b\n' "$text"; } > "$TREE/tests/test_run$n.py"
  done <<'EOF'
def test_b(db): pass
@needs_db\ndef test_b(): pass
def test_b(): leave("no db")
if True:\n    @pytest.mark.skip\n    def test_b(): pass
@pytest.mark.skip\ndef test_b(): pass\ndef test_b(db): pass
@pytest.mark.skipif(no_db, reason="x")\ndef test_b(): pass
@pytest.mark.xfail(reason="bug")\ndef test_b(): pytest.skip("no db")
@pytest.mark.skip\ndef other(): pass\ndef test_b(db): pass
class TestB:\n    @pytest.mark.skip\n    def test_a(self): pass\n    def test_b(self): leave("no db")
class TestB:\n    if True:\n        @pytest.mark.skip\n        def test_b(self): pass
"""\n@pytest.mark.skip(\n"""\ndef test_b(db): pass
"""\n@pytest.mark.skip\n"""\ndef test_b(db): pass
class mark:\n    skip = needs_db\n@mark.skip\ndef test_b(): pass
pytestmark = [pytest.mark.skip(reason="x")] if no_db else []\ndef test_b(): pass
@pytest.mark.xfail(no_db, reason="x")\ndef test_b(): assert 0
@pytest.mark.xfail(reason="x", condition=no_db)\ndef test_b(): assert 0
@pytest.mark.xfail(\n    no_db, reason="x")\ndef test_b(): assert 0
def test_b(): pytest.xfail("x")
@pytest.mark.skip(reason="no db") if no_db else keep\ndef test_b(): pass
@pytest.mark.skip(\n    reason="no (db"\n) if no_db else keep\ndef test_b(): pass
@pytest.mark.skip if no_db else keep\ndef test_b(): pass
@pytest.mark.xfail(reason="no db") if no_db else pytest.mark.usefixtures("x")\ndef test_b(): assert 0
@unittest.skip("no db") if no_db else keep\ndef test_b(): pass
EOF
  [ "$n" -eq 23 ]
  # A file that leaves while it is loaded.
  _py_file tests/test_whole.py '=pytest.skip("no driver", allow_module_level=True)' 'fail test_a'
  _commit skips
  # All in one run; each file must be named.
  local listed=()
  while [ "$n" -gt 0 ]; do listed+=("- \`tests/test_run$n.py\`"); n=$((n - 1)); done
  _story "${listed[@]}" '- `tests/test_whole.py`'
  _qa; _exit_is 0
  _qa_row_refused || return 1
  _qa_is 'any(.diagnostics[]; contains("the whole file (no driver)") and contains("tests/test_whole.py"))'
  for n in $(seq "${#listed[@]}"); do
    _qa_is "any(.diagnostics[]; startswith(\"skipped by the run\") and contains(\"test_b\") and contains(\"of tests/test_run$n.py;\") and (contains(\"test_c \") | not))" || { cat "$TREE/tests/test_run$n.py"; return 1; }
  done
}

@test "pytest: a conftest.py that the project's own call loads is loaded for the file too" {
  _py_project
  local with command want
  printf 'raise RuntimeError("settings are missing")\n' > "$TREE/conftest.py"
  _py_file svc/tests/test_svc.py 'pass test_svc'
  while IFS='|' read -r with command want; do
    _story '- `svc/tests/test_svc.py`'
    git -C "$TREE" rm -qf --ignore-unmatch svc/pyproject.toml svc/setup.py
    mkdir -p "$TREE/svc"
    [ "$with" = - ] || printf 'x = 1\n' > "$TREE/svc/$with"
    git -C "$TREE" add -A; git -C "$TREE" commit -q --allow-empty -m "$with"; HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
    _config_js "$command"
    _qa; _exit_is 0 || return 1
    if [ "$want" = red ]; then
      _qa_row_refused
    else
      _qa_gate PASSED; _exit_is 0
    fi || { echo "$with $command"; return 1; }
  done <<'EOF'
-|pytest|red
pyproject.toml|pytest|red
setup.py|pytest|red
setup.py|pytest svc|green
pyproject.toml|pytest svc|green
pyproject.toml|cd svc && pytest|green
-|cd svc && pytest|green
EOF
}

# _py_left_out <text>: the project's own call collects nothing from the listed file.
_py_left_out() {
  _commit left
  _qa; _exit_is 0 || return 1
  _qa_is 'any(.diagnostics[]; contains("collects no test from") and contains("tests/it/test_b.py"))' || return 1
  _qa_row_refused
}

@test "pytest: a file that the project's own command leaves out backs no PASSED and is named" {
  _py_project
  _py_file tests/it/test_b.py 'pass test_b' 'pass test_c'
  _story '- `tests/it/test_b.py`'
  local text
  while IFS= read -r text; do
    printf '%b\n' "${text#*|}" > "$TREE/${text%%|*}"
    _py_left_out || { echo "$text"; return 1; }
    git -C "$TREE" rm -qf "${text%%|*}"
  done <<'EOF'
pytest.ini|[pytest]\naddopts = -q --ignore=tests/it
pytest.ini|[pytest]\naddopts = --ignore tests/it/test_b.py
pytest.ini|[pytest]\naddopts = --deselect=tests/it/test_b.py
pytest.ini|[pytest]\naddopts = --ignore-glob=*/it/*
pytest.ini|[pytest]\naddopts =\n    -q\n# slow ones\n    --ignore=tests/it
pytest.ini|[pytest]\npython_files = check_*.py test_sum.py
pytest.ini|[pytest]\ntestpaths = more tests/test_sum.py
setup.cfg|[tool:pytest]\naddopts = --ignore=tests/it
tests/conftest.py|collect_ignore = ["it", "x.py"]
tests/conftest.py|import glob, os\ncollect_ignore = [os.path.basename(p) for p in glob.glob(os.path.dirname(__file__) + "/i*")]
tests/conftest.py|collect_ignore_glob = ["i*"]
EOF
  # Some of its tests: a note names them.
  _story '- `tests/it/test_b.py`'
  printf '[pytest]\naddopts = --deselect=tests/it/test_b.py::test_c\n' > "$TREE/pytest.ini"
  _commit one
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("tests/it/test_b.py") and contains("leave out test_c"))'
}

@test "pytest: a checkout behind a linked folder is run by its real files" {
  _py_project
  _py_file src/login_tests.py 'pass test_c'
  printf '[pytest]\npython_files = test_*.py *_tests.py\n' > "$TREE/pytest.ini"
  _commit names
  mkdir "$TEST_TMP/real"
  mv "$TREE" "$TEST_TMP/real/tree"
  ln -s "$TEST_TMP/real" "$TEST_TMP/linked"
  TREE="$TEST_TMP/linked/tree"
  _story '- `tests/test_sum.py`' '- `src/login_tests.py`'
  _qa_passes
  _qa_is '.suites[0].pass_count == 3 and ([.suites[0].files[].part_of_run] == [true, true])'
  _check; _exit_is 0
}

@test "pytest: a call that does not load the plugin, or gets no whole result from it, backs no PASSED" {
  _py_project
  mkdir -p "$TEST_TMP/own"
  mv "$TEST_TMP/py/bin/pytest" "$TEST_TMP/own/pytest"
  local text
  while IFS= read -r text; do
    printf '#!/bin/sh\n%b\n' "${text//OWN/$TEST_TMP/own/pytest}" > "$TEST_TMP/py/bin/pytest"
    chmod +x "$TEST_TMP/py/bin/pytest"
    _qa; _exit_is 0 || { echo "$text"; return 1; }
    _qa_is '.suites[0].files[0].part_of_run == false and any(.diagnostics[]; contains("no result report was written for") and contains("tests/test_sum.py"))' || { echo "$text"; return 1; }
    _qa_row_refused || { echo "$text"; return 1; }
    _check; _exit_is 3 || { echo "$text"; return 1; }
  done <<'EOF'
echo '2 passed'
echo 'ImportError: Error importing plugin' >&2; exit 4
OWN "$@"; : > "$GAIA_PYTEST_RESULT"
OWN "$@"; echo 'ok 1 test_a' > "$GAIA_PYTEST_RESULT"
OWN "$@"; rm "$GAIA_PYTEST_RESULT"
GAIA_PYTEST_RESULT=/dev/null OWN "$@"
EOF
}

@test "pytest: a list of settings in a text of pyproject.toml is read by pytest itself" {
  _py_project
  _py_file tests/it/test_b.py 'pass test_b'
  _story '- `tests/it/test_b.py`'
  printf '[tool.pytest.ini_options]\naddopts = """\n-q\n--ignore=tests/it\n"""\n' > "$TREE/pyproject.toml"
  _py_left_out
  printf '[tool.pytest.ini_options]\ntestpaths = ["t*"]\n' > "$TREE/pyproject.toml"
  _commit glob
  _story '- `tests/it/test_b.py`'
  _qa_passes
}

@test "pytest: two test files of one name stop the project's own call, also when only one is listed" {
  _py_project
  _py_file a/test_x.py 'pass test_a'
  _py_file b/test_x.py 'pass test_b'
  _commit same
  local lines
  for lines in '- `b/test_x.py`' '- `a/test_x.py` and `b/test_x.py`'; do
    _story "$lines"
    _qa; _exit_is 0
    _qa_is '.suites[0].exit_code == 2 and .suites[0].pass_count == 0'
    _qa_row_refused || return 1
  done
  printf '[pytest]\naddopts = --import-mode=importlib\n' > "$TREE/pytest.ini"
  _commit mode
  _qa_passes
  git -C "$TREE" rm -q pytest.ini
  # In two calls of one command the names do not meet.
  _config_js 'pytest a && pytest b tests'
  _commit calls
  _story '- `a/test_x.py`' '- `b/test_x.py`'
  _qa_passes
}

@test "pytest: the root and the settings are those that pytest finds for the project's own call" {
  _py_project 'pytest a b'
  # Folders without shared settings: pytest takes those of the first one that has some.
  _py_file a/test_a.py 'pass test_a'
  _py_file b/test_b.py '=def test_b(db): assert db'
  printf 'import pytest\n@pytest.fixture\ndef db(): return 1\n' > "$TREE/conftest.py"
  printf '[pytest]\n' > "$TREE/a/pytest.ini"
  _commit fixture
  _story '- `b/test_b.py`'
  _qa; _exit_is 0
  _qa_is '.suites[0].fail_count == 1'
  _qa_row_refused
  printf '[pytest]\npython_files = check_*.py\n' > "$TREE/a/pytest.ini"
  _py_file b/test_b.py 'pass test_b'
  _commit names
  _qa; _exit_is 0
  _qa_is 'any(.diagnostics[]; contains("collects no test from") and contains("b/test_b.py"))'
  _qa_row_refused
  # Where two versions of pytest differ, the one that is installed decides.
  git -C "$TREE" rm -qf a/pytest.ini
  mkdir -p "$TREE/svc"
  printf 'x = 1\n' > "$TREE/setup.py"
  printf '[project]\nname = "svc"\n' > "$TREE/svc/pyproject.toml"
  printf 'raise RuntimeError("settings are missing")\n' > "$TREE/conftest.py"
  _py_file svc/test_s.py 'pass test_s'
  _commit versions
  _config_js 'pytest svc'
  _story '- `svc/test_s.py`'
  _qa_passes
  _story '- `svc/test_s.py`'
  export STAND_IN_ROOT=7
  _qa; _exit_is 0
  _qa_row_refused
}

@test "pytest: a listed file that only the settings of the project call a test runs too" {
  _py_project
  _py_file polls/tests.py 'fail test_p'
  _py_file src/login_tests.py 'pass test_c'
  printf 'x = 1\n' > "$TREE/src/views.py"
  printf '[pytest]\npython_files = tests.py *_tests.py test_*.py\n' > "$TREE/pytest.ini"
  _commit names
  _story '- `tests/test_sum.py`' '- `src/login_tests.py`' '- `src/views.py`'
  _qa_passes
  _qa_is '[.suites[0].files[].file | sub(".*/"; "")] == ["test_sum.py", "login_tests.py"]'
  _story '- `tests/test_sum.py`' '- `polls/tests.py`'
  _qa; _exit_is 0
  _qa_is '.suites[0].fail_count == 1'
  _qa_row_refused
  # It is the only listed test.
  _story '- `src/login_tests.py`' '- `src/views.py`'
  _qa_passes
  # Another listed one that leaves while it is loaded.
  _py_file src/gone_tests.py '=pytest.skip("no driver", allow_module_level=True)'
  _commit leaves
  _story '- `src/login_tests.py`' '- `src/gone_tests.py`'
  _qa; _exit_is 0
  _qa_is 'any(.diagnostics[]; contains("the whole file (no driver)") and contains("src/gone_tests.py"))'
  _qa_row_refused
  # Pytest gives no answer: it cannot load a file of the folder.
  _py_file tests/test_broken.py '=import not_there'
  _commit broken
  _story '- `tests/listed.bats`' '- `src/login_tests.py`'
  _whole_project_tier 'bats tests/ && pytest'
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  _qa_refuses src/login_tests.py 'does not say whether it holds tests'
  git -C "$TREE" rm -q tests/test_broken.py
  # Not called a test there: a note, as before.
  git -C "$TREE" rm -q pytest.ini
  _commit plain
  _story '- `tests/test_sum.py`' '- `polls/tests.py`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests") and contains("polls/tests.py"))'
}

@test "pytest: coverage in the settings is turned off for the run and said" {
  _py_project
  printf '[pytest]\naddopts =\n    -q\n    --cov=src --cov-report=xml --cov-fail-under=80\n' > "$TREE/pytest.ini"
  _commit coverage
  _qa_passes
  [ ! -e "$TREE/coverage.xml" ]
  _qa_is 'any(.diagnostics[]; contains("coverage is turned off"))'
  printf '[pytest]\naddopts = -q\n# --cov=src\n' > "$TREE/pytest.ini"
  _commit plain
  _story '- `tests/test_sum.py`'
  _qa_passes
  _qa_is 'all(.diagnostics[]; contains("coverage") | not)'
}

@test "pytest: the forms of the command that are followed" {
  _py_project
  _py_runner "$TREE/.venv"
  printf '.venv/\n' >> "$TREE/.gitignore"
  mkdir -p "$TREE/svc/tests" "$TREE/conf"
  _py_file svc/tests/test_svc.py 'pass test_svc'
  printf '[pytest]\ntestpaths = nowhere\n' > "$TREE/conf/own.ini"
  _commit forms
  # Python sees the real folder, also where the temporary folder is a link (macOS).
  local n=0 command want path real; real="$(cd "$TREE" && pwd -P)"
  while IFS='|' read -r command path want; do
    _config_js "$command"
    _story "- \`$path\`"
    mv "$RAN" "$TEST_TMP/ran-$((n += 1))"; mkdir "$RAN"
    _qa; _exit_is 0 || { echo "$command: $output"; return 1; }
    [[ "$(cat "$RAN/py.log")" == *"$want"* ]] || { printf '%s\n' "$command"; cat "$RAN/py.log"; return 1; }
    _qa_is '.suites[0].exit_code == 0 and .suites[0].fail_count == 0 and .suites[0].files[0].part_of_run == true' || { echo "$command"; return 1; }
  done <<EOF
pytest -q --tb=short --maxfail 2 -ra|tests/test_sum.py|pytest|$real|
pytest -sv --disable-warnings -p no:cacheprovider --strict-markers|tests/test_sum.py| --strict-markers|
python3 -m pytest tests|tests/test_sum.py|python3|$real|
.venv/bin/python3 -m pytest|tests/test_sum.py|python3|$real|
cd svc && ../.venv/bin/pytest tests/|svc/tests/test_svc.py|pytest|$real/svc|
pytest tests && cd svc && pytest|svc/tests/test_svc.py|pytest|$real/svc|
pytest -c conf/own.ini tests/test_sum.py|tests/test_sum.py|-c conf/own.ini
pytest -c conf/own.ini|tests/test_sum.py|-c conf/own.ini
npm ci && pytest --cov=src --cov-fail-under=80|tests/test_sum.py|pytest|$real|
EOF
  _qa_is 'any(.diagnostics[]; contains("--cov, --cov-fail-under"))'
}

@test "pytest: every other form is refused by name, without a value of the command" {
  _py_project
  _py_file tests/test_b.py 'pass test_b'
  mkdir -p "$TREE/my tests"
  _commit second
  local command
  for command in 'pytest -k s3cret' 'pytest -m s3cret' 'pytest --ignore=s3cret' 'pytest -p s3cret' 'pytest -W s3cret' 'pytest -o x=s3cret' 'pytest tests/test_b.py' \
    'pytest tests/test_sum.py::s3cret' 'pytest s3cret/' 'pytest -c s3cret.ini' 'PYTHONPATH=s3cret pytest' 'CI=true pytest' 'uv run --with s3cret pytest' \
    'poetry run pytest' 'coverage run --rcfile=s3cret -m pytest' 'python3 -W s3cret -m pytest' 'npx s3cret pytest' '/usr/bin/pytest' '../s3cret/bin/pytest' 'gone/bin/pytest' 'gone-python -m pytest' \
    'pytest && pytest tests' 'cd src && pytest'; do
    _config_js "$command"
    _pick tests/test_sum.py
    { [ "$status" -eq 3 ] && [[ "$output" == *'tests/test_sum.py'* && "$output" == *'record verdict=UNVERIFIED'* && "$output" != *s3cret* ]]; } \
      || { printf 'followed: %s\n%s\n' "$command" "$output"; return 1; }
  done
  _qa_refuses tests/test_sum.py
}

@test "pytest: other runners of a joined command are not disturbed by a pytest call that is not followed" {
  _js_project 'pytest -k fast && cd web && npx vitest run'
  _qa_passes
}

@test "pytest: a project without pytest is refused, and nothing is installed" {
  _py_project 'python3 -m pytest'
  touch "$TEST_TMP/no-pytest"
  _qa_refuses tests/test_sum.py 'pytest is not installed' 'nothing is installed'
  rm "$TEST_TMP/py/bin/pytest"
  _config_js 'pytest'
  # Only where this host has no pytest of its own is the program missing.
  _path_without pytest
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _qa_refuses 'pytest is not installed'
}

@test "pytest: a listed source is never a test, also when doctest or a linter makes an item of it" {
  _py_project
  _py_file src/calc.py '=def add(a, b):' '=    """' '=    >>> add(1, 2)' '=    3' '=    """' '=    return a + b'
  _py_file tests/test_calc.py 'fail test_add'
  local option
  for option in --doctest-modules --lint; do
    printf '[pytest]\naddopts = %s\n' "$option" > "$TREE/pytest.ini"
    _commit "source$option"
    _story '- `src/calc.py`'
    _qa; _exit_is 0 || return 1
    _qa_is '([.suites[0].files[].file | sub(".*/"; "")] == ["test_calc.py"]) and .suites[0].fail_count == 1 and .suites[0].pass_count == 0' || return 1
    _qa_row_refused || return 1
  done
  # Also not for a name that pytest is asked about, and not beside a test.
  git -C "$TREE" mv src/calc.py src/calc_tests.py
  _commit asked
  _story '- `tests/test_sum.py`' '- `src/calc_tests.py`'
  _qa_passes
  _qa_is '.suites[0].pass_count == 2 and (.suites[0].files | length) == 1 and any(.diagnostics[]; contains("not clear whether they are tests") and contains("src/calc_tests.py"))'
}

@test "pytest: in a listed test file only test functions count as executed, and a red item counts too" {
  _py_project
  _py_file tests/test_slow.py '=@pytest.mark.slow' 'pass test_a'
  _py_file tests/test_doc.py '=def add(a, b):' '=    """' '=    >>> add(1, 2)' '=    4' '=    """' '=    return a + b' 'pass test_b'
  _py_file tests/test_case.py '=class TestCase(unittest.TestCase):' '=    def test_c(self): pass'
  printf '[pytest]\naddopts = --lint -m "not slow"\n' > "$TREE/pytest.ini"
  _commit lint
  _story '- `tests/test_sum.py`' '- `tests/test_slow.py`'
  _qa; _exit_is 0
  _qa_is '[.suites[0].files[] | [.pass_count, .part_of_run]] | sort == [[0, false], [2, true]]'
  _qa_row_refused tests/test_slow.py
  _story '- `tests/test_case.py`'
  _qa_passes
  _qa_is '.suites[0].pass_count == 1'
  printf '[pytest]\naddopts = --doctest-modules\n' > "$TREE/pytest.ini"
  _commit doctest
  _story '- `tests/test_doc.py`'
  _qa; _exit_is 0
  _qa_is '.suites[0].pass_count == 1 and .suites[0].fail_count == 1'
  _qa_row_refused
}

@test "pytest: a story with only bats tests runs as before when it lists a source and a Python test elsewhere is broken" {
  _py_project
  _py_file tests/test_other.py '=import not_there'
  printf 'x = 1\n' | tee "$TREE/src/gen.py" "$TREE/tests/check_load.py" "$TREE/src/open.e2e.py" > "$TREE/tests/test-data.py"
  _commit broken
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["src/**", "tests/**"], test_cmd: "pytest"}'
  _story '- `tests/listed.bats`' '- `src/gen.py`' '- `tests/check_load.py`' '- `tests/test-data.py`' '- `src/open.e2e.py`'
  _qa_passes
  _qa_is '[.suites[].name] == ["tier_1"] and .diagnostics == [] and (.suites[0].files[0] | has("part_of_run") | not)'
  [ ! -e "$RAN/py.log" ]
}

@test "pytest: a file named like a spec is run or refused, in the qa run and in check-merged" {
  _py_project
  local pair path
  for pair in 'tests/login_spec.py|*_spec.py' 'app/login.spec.py|*.spec.py'; do
    path="${pair%|*}"
    _py_file "$path" 'fail test_login'
    # A name with a second dot can be loaded only in this way.
    printf '[pytest]\npython_files = test_*.py %s\naddopts = --import-mode=importlib\n' "${pair#*|}" > "$TREE/pytest.ini"
    _commit "$path"
    _config_js 'bats tests/' '  - {name: py, language: python, paths: ["tests/**", "app/**"], test_cmd: "pytest"}'
    # Beside a green Python test, beside a green .bats test, and alone.
    _story '- `tests/test_sum.py`' "- \`$path\`"
    _qa; _exit_is 0 || return 1
    _qa_is '.suites[0].fail_count == 1 and .suites[0].pass_count == 2' || { echo "$path"; return 1; }
    _qa_row_refused || return 1
    _story '- `tests/listed.bats`' "- \`$path\`"
    _qa; _exit_is 0 || return 1
    _qa_is '[.suites[] | [.name, .fail_count]] == [["bats", 0], ["pytest", 1]]' || { echo "$path"; return 1; }
    _qa_row_refused || return 1
    _check
    [ "$status" -eq 2 ] || { echo "$path: $status $output"; return 1; }
    [[ "$(_result)" == *'TESTS FAILED'* ]] || return 1
    _gate PASSED; _exit_is 1 || return 1
    _story "- \`$path\`"
    _qa; _exit_is 0 || return 1
    _qa_row_refused || return 1
    git -C "$TREE" rm -q "$path"
  done
  # Pytest cannot say it: refused, nothing runs.
  _py_file tests/login_spec.py 'fail test_login'
  _py_file tests/test_broken.py '=import not_there'
  printf '[pytest]\npython_files = test_*.py *_spec.py\n' > "$TREE/pytest.ini"
  _commit broken
  _story '- `tests/listed.bats`' '- `tests/login_spec.py`'
  _check; _exit_is 3
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  _qa_refuses tests/login_spec.py 'does not say whether it holds tests'
}

@test "pytest: check-merged refuses a file whose name can be a test when pytest cannot be asked" {
  _py_project
  local names='tests/login_spec.py app/login.spec.py app/tests.py app/test.py app/api_tests.py' path command
  for path in $names; do _py_file "$path" 'fail test_login'; done
  _py_file tests/fixtures/tests.py 'fail test_fixture'
  _commit names
  for path in $names; do
    _story '- `tests/listed.bats`' "- \`$path\`"
    _config_js 'bats tests/'
    _refused "$path" 'pytest cannot be asked' 'no test runner is configured' 'a pytest command that this check can use' || return 1
  done
  _not_eligible
  # A command that is not followed, and one whose program is not there.
  for command in 'uv run pytest' '.venv/bin/pytest'; do
    _config_js 'bats tests/' "  - {name: py, language: python, paths: [\"app/**\"], test_cmd: \"$command\"}"
    _refused app/api_tests.py 'pytest cannot be asked' || { echo "$command"; return 1; }
  done
  # Not in the commit, with a command that works.
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["tests/**", "app/**"], test_cmd: "pytest"}'
  for path in tests/gone_spec.py app/gone/tests.py; do
    _story '- `tests/listed.bats`' "- \`$path\`"
    _refuses "$path" 'not found in the reviewed commit' 'correct the path in the File List' || return 1
  done
  # Pytest is asked and finds no test in it, or the file belongs to a fixture: a note.
  _story '- `tests/listed.bats`' '- `tests/login_spec.py`' '- `tests/fixtures/tests.py`'
  _check; _exit_is 0
  grep -F '**Note:**' "$(_report)" | grep -F 'not clear whether they are tests: tests/login_spec.py, tests/fixtures/tests.py;' || { cat "$(_report)"; return 1; }
}

@test "pytest: the qa run refuses a file whose name can be a test and whose text defines tests when pytest cannot be asked" {
  _py_project
  local path command
  _py_file app/tests.py 'fail test_login'
  _py_file app/api_tests.py '=async def test_login(): assert False'
  _py_file app/login_spec.py '=class LoginChecks(unittest.TestCase): pass'
  _py_file app/more_tests.py '=class TestLogin(Base): pass'
  _py_file app/login.test.py 'fail test_login'
  _py_file app/login.tests.py 'fail test_login'
  # It leads to a pipe: nobody can say what it holds.
  mkfifo "$TEST_TMP/pipe"
  ln -s "$TEST_TMP/pipe" "$TREE/app/test.py"
  _commit names
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["app/**"], test_cmd: "uv run pytest"}'
  for path in app/tests.py app/api_tests.py app/login_spec.py app/more_tests.py app/login.test.py app/login.tests.py app/test.py; do
    _story '- `tests/listed.bats`' "- \`$path\`"
    _qa_refuses "$path" 'pytest cannot be asked' 'a pytest command that this check can use' 'verdict=UNVERIFIED' || { echo "$path"; return 1; }
    [[ "$output" != *'another name'* ]] || { echo "$output"; return 1; }
    _check; _exit_is 3 || { echo "$path"; return 1; }
  done
  # The other commands that are not followed, and none at all.
  _story '- `tests/listed.bats`' '- `app/tests.py`'
  for command in 'poetry run pytest' 'pytest -m unit' 'python manage.py test' ''; do
    _config_js 'bats tests/' ${command:+"  - {name: py, language: python, paths: [\"app/**\"], test_cmd: \"$command\"}"}
    _qa_refuses app/tests.py 'pytest cannot be asked' || { echo "$command"; return 1; }
  done
  # It does not exist.
  _story '- `tests/listed.bats`' '- `app/gone/tests.py`'
  _qa_refuses app/gone/tests.py 'not found in the reviewed commit' 'correct the path in the File List'
}

@test "pytest: a source whose name can be a test stops no qa run when pytest cannot be asked, and the evidence names it" {
  _py_project
  _py_file tools/open_spec.py '=# used by the tests of the latest build' '=import testtools' '=from tests.data import path' '=def open_spec(path): return path'
  _py_file app/tests.py 'fail test_login'
  _py_file app/test_broken.py '=import not_there'
  _commit source
  local command
  # Not followed, no command, and a call that gives no answer.
  for command in 'uv run pytest' '' 'pytest'; do
    _config_js 'bats tests/' ${command:+"  - {name: py, language: python, paths: [\"app/**\", \"tools/**\"], test_cmd: \"$command\"}"}
    _story '- `tests/listed.bats`' '- `tools/open_spec.py`'
    _qa_passes || { echo "$command"; return 1; }
    _qa_is '([.suites[].files[].file | sub(".*/"; "")] == ["listed.bats"])
      and any(.diagnostics[]; contains("not clear whether they are tests: tools/open_spec.py"))' || { echo "$command"; return 1; }
    # --check-merged takes only the answer of pytest and refuses the file still.
    _check; _exit_is 3 || { echo "$command"; return 1; }
  done
  rm "$RAN/listed"
  _story '- `tests/listed.bats`' '- `tools/open_spec.py`' '- `app/tests.py`'
  _qa_refuses 'app/tests.py: the project' 'does not say whether it holds tests'
  [[ "$output" != *open_spec.py* ]] || { echo "$output"; return 1; }
  # Pytest answers, and does not take the file for a test: the evidence says it.
  git -C "$TREE" rm -q app/test_broken.py
  _commit answer
  _story '- `tests/listed.bats`' '- `app/tests.py`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests: app/tests.py"))'
}

@test "pytest: the check-merged report names the tests that the settings leave out" {
  _py_project
  _py_file tests/test_sum.py 'pass test_adds' '=@pytest.mark.slow' 'fail test_slow'
  printf '[pytest]\naddopts = -m "not slow"\n' > "$TREE/pytest.ini"
  _commit slow
  _check; _exit_is 0
  grep -F '**Note:**' "$(_report)" | grep -F "tests/test_sum.py" | grep -F 'leave out test_slow' || { cat "$(_report)"; return 1; }
}

@test "pytest: PYTEST_ADDOPTS of the caller is not passed on, and a note says so without its value" {
  _py_project
  local call
  for call in _qa_passes _check; do
    PYTEST_ADDOPTS='-k made_up_word' "$call"; _exit_is 0 || return 1
    grep -q '|unset$' "$RAN/py.log" && ! grep -v '|unset$' "$RAN/py.log" || return 1
    [[ "$output" != *made_up_word* ]] || return 1
  done
  _qa_is 'any(.diagnostics[]; contains("PYTEST_ADDOPTS")) and (tostring | contains("made_up_word") | not)'
  grep -F '**Note:**' "$(_report)" | grep -F PYTEST_ADDOPTS || { cat "$(_report)"; return 1; }
  ! grep -rF made_up_word "$OUT" || return 1
  _qa_passes
  _qa_is 'all(.diagnostics[]; contains("PYTEST_ADDOPTS") | not)'
}

@test "qa run: jest tests run on their own; a red one and a file of which all tests were skipped back no PASSED" {
  _js_project
  _js_runner jest web
  _js_file web/src/red.test.ts 'pass one' 'fail breaks'
  _js_file web/src/later.test.ts 'skip one' 'skip two'
  _commit jest
  _config_js 'pnpm test' '  - {name: web, language: typescript, paths: ["web/**"], test_cmd: "cd web && npx jest"}'
  _story '- `web/src/add.test.ts`'
  _qa_passes
  _qa_is '[.suites[] | [.name, .exit_code, .pass_count, .fail_count, .skip_count]] == [["jest", 0, 2, 0, 1]]'
  grep -q '^jest|' "$RAN/js.log" && ! grep '^vitest|' "$RAN/js.log" || return 1
  _story '- `web/src/add.test.ts`' '- `web/src/red.test.ts`'
  _qa; _exit_is 0
  _qa_is '.suites[0].fail_count == 1 and .suites[0].exit_code != 0'
  _qa_row_refused
  _story '- `web/src/add.test.ts`' '- `web/src/later.test.ts`'
  _qa; _exit_is 0
  _qa_row_refused web/src/later.test.ts 'no executed test'
}

@test "pytest: a listed file that defines tests under another name is named in any folder, and stops nothing" {
  _py_project
  _py_file tests/check_login.py 'fail test_login'
  _py_file tests/check_case.py '=class Case(unittest.TestCase):' '=    async def test_c(self): assert False'
  _py_file src/check_disk.py 'pass test_disk'
  _py_file tests/conftest.py '=@pytest.fixture' '=def test_data(): return 1'
  _py_file tests/login_helpers.py '=def test_user(): return 1'
  printf 'x = "def test_a"\n' > "$TREE/tests/load.py"
  mkfifo "$TEST_TMP/pipe"
  ln -s "$TEST_TMP/pipe" "$TREE/tests/pipe.py"
  _py_file tests/test_other.py '=import not_there'
  _commit names
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["tests/**", "src/**"], test_cmd: "pytest"}'
  _story '- `tests/listed.bats`' '- `tests/check_login.py`' '- `tests/check_case.py`' '- `src/check_disk.py`' \
    '- `tests/conftest.py`' '- `tests/login_helpers.py`' '- `tests/load.py`' '- `tests/pipe.py`'
  local note='not run, because it is not clear whether they are tests: tests/check_login.py, tests/check_case.py, src/check_disk.py, tests/conftest.py, tests/login_helpers.py, tests/pipe.py'
  _qa_passes
  _qa_is ".diagnostics == [\"$note; a test needs a name that says so, such as test_add.py\"]"
  _check; _exit_is 0
  [[ "$(_result)" == *'TESTS PASSED'* ]] || return 1
  grep -F '**Note:**' "$(_report)" | grep -F "$note; a test needs a name that says so, such as test_add.py" || { cat "$(_report)"; return 1; }
  ! grep -F 'add.test.ts' "$(_report)" || return 1
  [ ! -e "$RAN/py.log" ]
  # The name that is proposed fits the kind of the files.
  printf 'x\n' > "$TREE/tests/seed.ts"
  _commit seed
  _story '- `tests/listed.bats`' '- `tests/seed.ts`'
  _check; _exit_is 0
  grep -F '**Note:**' "$(_report)" | grep -F 'tests/seed.ts; a test needs a name that says so, such as add.test.ts' || { cat "$(_report)"; return 1; }
  _story '- `tests/listed.bats`' '- `tests/check_login.py`' '- `tests/seed.ts`'
  _check; _exit_is 0
  grep -F '**Note:**' "$(_report)" | grep -F 'such as test_add.py or add.test.ts' || { cat "$(_report)"; return 1; }
}

@test "pytest: a usage error while the tests are collected is no answer" {
  _py_project
  _py_file polls/tests.py 'fail test_p'
  printf '[pytest]\npython_files = tests.py\naddopts = gone_folder\n' > "$TREE/pytest.ini"
  _commit usage
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["polls/**"], test_cmd: "pytest"}'
  _story '- `tests/listed.bats`' '- `polls/tests.py`'
  _qa_refuses polls/tests.py 'does not say whether it holds tests'
}

@test "pytest: with workers of pytest-xdist the notes reach the report, and a group is no part of a name" {
  _py_project
  _py_file tests/test_a.py 'pass test_ok[a@b]' '=@pytest.mark.slow' 'fail test_slow' '=@pytest.mark.xdist_group("db")' 'skip test_later[c@d]'
  _story '- `tests/test_a.py`'
  local option
  for option in '' '-n auto' '-n auto --dist loadgroup'; do
    printf '[pytest]\naddopts = %s -m "not slow"\n' "$option" > "$TREE/pytest.ini"
    _commit "workers$option"
    _story '- `tests/test_a.py`'
    _qa_passes || { echo "$option"; return 1; }
    _qa_is '.suites[0].pass_count == 1 and [.suites[0].files[0].skipped_tests[].name] == ["test_later[c@d]"]
      and ([.diagnostics[] | select(contains("tests/test_a.py") and endswith("leave out test_slow"))] | length) == 1' || { echo "$option"; return 1; }
  done
}

@test "pytest: a test that fails in its setup or teardown, or does not run to its end, is a failed test" {
  _py_project
  _py_file tests/test_sum.py '=@pytest.fixture' '=def late():' '=    yield 1' '=    raise RuntimeError("late")' '=def test_late(late): assert late'
  _py_file tests/test_early.py '=@pytest.fixture' '=def early(): raise RuntimeError("early")' '=def test_early(early): pass' 'pass test_ok'
  # The run itself ends with 0 here, and only the missing result tells it.
  _py_file tests/test_stop.py 'pass test_ok' '=def test_stop(): pytest.exit("stop", returncode=0)'
  _commit phases
  local case
  for case in 'test_sum.py|test_late|0' 'test_early.py|test_early|1' 'test_stop.py|test_stop did not run to its end|1'; do
    _story "- \`tests/${case%%|*}\`"
    _qa; _exit_is 0 || return 1
    _qa_is ".suites[0].fail_count == 1 and .suites[0].pass_count == ${case##*|}" || { echo "$case"; return 1; }
    case="${case#*|}"
    grep -h '^not ok' "$OUT/qa/"qa-tier-output-*.log | grep -F "${case%|*}" || { echo "$case"; return 1; }
    _qa_row_refused || return 1
  done
}

@test "qa run: a test found by name that is not in the commit stops the run" {
  _py_project
  printf 'x = 1\n' > "$TREE/src/total.py"
  _commit source
  _py_file tests/test_total.py 'pass test_total'
  # git knows the file, the commit does not hold it.
  git -C "$TREE" add tests/test_total.py
  _story '- `src/total.py`'
  _qa_refuses tests/test_total.py "is not a file of the code tree's current commit" 'list the tests in the File List'
}

@test "qa run: a story with only bats files names a listed folder that holds other tests" {
  _py_project
  _py_file app/test_red.py 'fail test_red'
  _commit folder
  _config_js 'bats tests/'
  _story '- `tests/listed.bats`' '- `app/`' '- `src/`'
  _qa_passes
  _qa_is '(.diagnostics | length) == 1 and (.diagnostics[0] | contains("app/ (a folder with tests)") and (contains("src/") | not))'
  # Every test of the folder ran, one of them found for a listed source.
  git -C "$TREE" rm -q tests/test_sum.py
  _commit bats
  _story '- `tests/listed.bats`' '- `src/alpha.sh`' '- `tests/`'
  _qa_passes
  _qa_is '.diagnostics == [] and .suites[0].pass_count == 2'
}

@test "pytest: an ordinary script whose name can be a test stops no qa run, and the evidence names it" {
  _py_project
  _py_file scripts/run_tests.py '=import sys' '=tests = sys.argv[1:]' '=test_dir = "tests"'
  _py_file tools/open_spec.py '=from os.path import *' '=from pkg import testing' '=# def test_old' '=class LatestSpec: pass'
  _py_file tools/ab.test.py '=X = 1'
  _bats_file open_spec true
  _commit scripts
  _config_js 'bats tests/'
  local path
  for path in scripts/run_tests.py tools/ab.test.py; do
    _story '- `tests/listed.bats`' "- \`$path\`"
    _qa_passes || { echo "$path"; return 1; }
    _qa_is "([.suites[].files[].file | sub(\".*/\"; \"\")] == [\"listed.bats\"]) and any(.diagnostics[]; contains(\"not clear whether they are tests: $path;\"))" || { echo "$path"; return 1; }
  done
  # The .bats file of such a source runs, as for every other source; the source itself never does.
  _story '- `tools/open_spec.py`'
  _qa_passes
  _qa_is '[.suites[].files[].file | sub(".*/"; "")] == ["open_spec.bats"]'
}

@test "qa run: a pattern in the File List is refused beside tests of other runners, and named beside bats files" {
  _py_project
  _py_file app/test_red.py 'fail test_red'
  _py_file src/sum.py '=X = 1'
  _commit red
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local entry
  # A pattern of test names was always refused by --check-merged, also beside .bats files.
  _story '- `tests/listed.bats`' '- `app/test_*.py`'
  _check; _exit_is 3
  for entry in 'app/*.py' 'app/test_{red,blue}.py' 'app/{red,test_red}.py' 'app/test_?ed.py' 'app/tests.{py,pyi}' 'app/test_red.{pyi,py}' 'app/*_spec.py' 'api/*.go' 'api/{a,b}.go' 'web/*.ts' 'web/{a,b}.test.js'; do
    rm -f "$RAN"/*
    _story '- `tests/test_sum.py`' "- \`$entry\`"
    _qa_refuses "$entry" 'is a pattern' 'list every file' || { echo "$entry"; return 1; }
    # --check-merged refuses only what stands for the name of a test; the rest is named.
    _check
    case "$entry" in
      'app/*.py'|*.go|'web/*.ts') { _exit_is 0 && grep -F 'not run, because' "$(_report)" | _has "$entry (a pattern)" && _gate PASSED && _exit_is 0; } || { echo "$entry"; return 1; } ;;
      *) _exit_is 3 || { echo "$entry"; return 1; } ;;
    esac
    # Also when the test is only found for a listed source.
    rm -f "$RAN"/*
    _story '- `src/sum.py`' "- \`$entry\`"
    _qa_refuses "$entry" 'is a pattern' || { echo "$entry"; return 1; }
    _story '- `tests/listed.bats`' "- \`$entry\`"
    _qa_passes || { echo "$entry"; return 1; }
    jq -e --arg entry "$entry (a pattern)" 'any(.diagnostics[]; contains($entry))' "$(_qa_evidence)" || { echo "$entry"; return 1; }
  done
  # Type declarations are never tests.
  _story '- `tests/test_sum.py`' '- `web/types/*.d.ts`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("d.ts")) | not'
  _check; _exit_is 0
}

@test "qa run: an entry without a file ending that hides a test is named, and a pattern among them is refused beside other tests" {
  _py_project
  _py_file app/test_red.py 'fail test_red'
  _py_file lib/tests.py 'fail test_lib'
  _py_file 'tools/run_tests.py' '=import sys'
  _py_file app/testdata/test_data.py 'fail test_data'
  _text() { mkdir -p "$(dirname "$TREE/$1")"; printf 'x\n' > "$TREE/$1"; }
  _text docs/a.md; _text web/a.test.ts; _text pkg/b_test.go; _text pkg/sub/c_test.go
  _commit entries
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local entry line test
  for entry in 'app/test_*' 'app/test_r??' 'app/test_red.*' 'app/test_red.p*' 'app/{x,test_red}' '**/test_red*' 'pkg/b_*' 'pkg/*/' "${TREE##*/}/app/test_*"; do
    rm -f "$RAN"/*
    _story '- `tests/test_sum.py`' "- \`$entry\`"
    _qa_refuses "$entry" 'is a pattern' || { echo "$entry"; return 1; }
    _story '- `tests/listed.bats`' "- \`$entry\`"
    _qa_passes || { echo "$entry"; return 1; }
    jq -e --arg entry "$entry (a pattern)" 'any(.diagnostics[]; contains($entry))' "$(_qa_evidence)" || { echo "$entry"; return 1; }
  done
  # A folder or a name without its ending stops nothing.
  for line in '- `app`' '- app' '- `app/`' '- `lib/`' '- New folder: lib/' '- `app/test_red`' '- app/test_red' '- `pkg`' '- `web/a.test`' '| **app/** | new |'; do
    entry="$(printf '%s' "$line" | sed -E 's/^.*(app|lib|pkg|web)/\1/; s/[`|* ].*$//')"
    for test in tests/test_sum.py tests/listed.bats; do
      _story "- \`$test\`" "$line"
      _qa_passes || { echo "$line"; return 1; }
      jq -e --arg entry "${entry%/}" 'any(.diagnostics[]; startswith("not run, because the File List names no single file") and contains($entry))' "$(_qa_evidence)" || { echo "$test $line"; return 1; }
    done
  done
  # Nothing is hidden: no test there, only a script, a fixture, or a test that ran.
  for entry in 'docs/*' 'docs' 'tools/' 'tools/run_*' 'app/testdata/*' 'tests/test_s*' 'app/*/' 'gone/*'; do
    _story '- `tests/test_sum.py`' "- \`$entry\`"
    _qa_passes || { echo "$entry"; return 1; }
    _qa_is 'any(.diagnostics[]; contains("names no single file")) | not' || { echo "$entry"; return 1; }
  done
  # A pattern without an ending in a remark is no entry.
  _story '- `tests/test_sum.py`: replaces `app/test_*`'
  _qa_passes
}

@test "qa run: a star as a bullet or in a line of stars is no pattern" {
  _js_project
  _go_project
  _py_project
  _go_file api/calc/other_test.go - 'TestOther|'
  _js_file web/src/other.test.ts 'pass other'
  _py_file app/test_other.py 'pass test_other'
  _commit others
  _config_js 'bats tests/' '  - {name: api, language: go, paths: ["api/**"], test_cmd: "cd api && go test ./..."}
  - {name: web, language: typescript, paths: ["web/**"], test_cmd: "cd web && npx vitest run"}
  - {name: py, language: python, paths: ["app/**", "tests/**"], test_cmd: "pytest"}'
  local test lines
  for test in api/calc/plain_test.go web/src/add.test.ts tests/test_sum.py tests/listed.bats; do
    for lines in "* $test"$'\n+ `src/calc.sh`\n\n***\n' "+ \`$test\`"$'\n* src/calc.sh' "1. $test"$'\n2. `src/calc.sh`\n\n* * *\n\n- * src/x.sh'; do
      _story "$lines"
      _qa_passes || { echo "$lines"; return 1; }
      _qa_is 'any(.diagnostics[]; contains("a pattern") or contains("names no single file")) | not' || { echo "$lines"; return 1; }
    done
  done
  _story '* api/calc/plain_test.go' '***' '* src/calc.sh'
  _check; _exit_is 0
  # In backticks a star is an entry, and it hides tests that did not run.
  rm -f "$RAN"/*
  _story '- `tests/test_sum.py`' '- `*/*`'
  _qa_refuses 'is a pattern'
}

@test "qa run: a folder with brackets in its name is named when a test there did not run" {
  _py_project
  _py_file 'app/[slug]/test_red.py' 'fail test_red'
  _js_file 'web/app/[id]/page.test.tsx' 'fail page'
  _commit brackets
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local entry test
  for entry in 'app/[slug]/' 'app/[slug]' 'app/[slug]/test_red' 'web/app/[id]/'; do
    for test in tests/listed.bats tests/test_sum.py; do
      _story "- \`$test\`" "- \`$entry\`"
      _qa_passes || { echo "$entry"; return 1; }
      jq -e --arg entry "${entry%/}" 'any(.diagnostics[]; startswith("not run, because the File List names no single file") and contains($entry))' "$(_qa_evidence)" || { echo "$test $entry"; return 1; }
    done
  done
  rm -f "$RAN"/*
  _story '- `tests/test_sum.py`' '- `app/[slug]/test_*`'
  _qa_refuses 'app/[slug]/test_*' 'is a pattern'
}

@test "qa run: a shell file of a test folder is a helper: it is named and stops nothing" {
  _py_project
  local entry test
  for entry in tests/test_common.sh tests/test-automate.bash tests/lib/login_test.sh scripts/login_test.sh; do
    mkdir -p "$(dirname "$TREE/$entry")"; printf 'h() { :; }\n' > "$TREE/$entry"
  done
  _commit helpers
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  for entry in tests/test_common.sh tests/test-automate.bash tests/lib/login_test.sh; do
    for test in tests/listed.bats tests/test_sum.py; do
      _story "- \`$test\`" "- \`$entry\`"
      _qa_passes || { echo "$entry"; return 1; }
      _qa_is "any(.diagnostics[]; contains(\"not clear whether they are tests: $entry\"))" || { echo "$entry"; return 1; }
    done
  done
  rm -f "$RAN"/*
  _story '- `tests/listed.bats`' '- `scripts/login_test.sh`'
  _qa_refuses scripts/login_test.sh 'no test runner is known'
}

@test "qa run: a script of another folder of the repository whose name can be a test is named and stops nothing" {
  mkdir -p "$TREE/product/tests" "$TREE/tools"
  printf '@test "a" { true; }\n' > "$TREE/product/tests/a.bats"
  printf 'import sys\n' > "$TREE/tools/run_tests.py"
  printf 'def test_red():\n    assert False\n' > "$TREE/tools/api_tests.py"
  _commit folders
  _config_js 'bats tests/'
  TREE="$TREE/product"
  _story '- `tests/a.bats`' '- `tools/run_tests.py`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests: tools/run_tests.py"))'
  _story '- `tests/a.bats`' '- `tools/api_tests.py`'
  _qa; _exit_is 3
  _story '- `tests/a.bats`' '- `tools/gone_tests.py`'
  _qa; _exit_is 3
}

@test "qa run: the first path of a line is an entry, and a missing name in a remark behind it is not refused" {
  _py_project
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local line
  for line in '- `src/calc.py`: replaces the old run_tests.py script' '- `src/calc.py`: replaces `test_login.py`' \
    '- src/calc.py replaces the old run_tests.py' '- calc.py replaces the old run_tests.py' '| src/calc.py | replaces the old run_tests.py |' $'- `src/calc.py`\n  replaces the old run_tests.py script' $'- `src/calc.py`:\n\n  it replaces the old run_tests.py'; do
    _story '- `tests/listed.bats`' "$line"
    _qa_passes || { echo "$line"; return 1; }
    _qa_is 'any(.diagnostics[]; test("(run_tests|test_login).py \\(in a remark, not found\\)"))' || { echo "$line"; return 1; }
  done
  # It is there and defines tests, but only a remark names it.
  _py_file scripts/run_tests.py 'fail test_connection'
  _commit script
  _config_js 'bats tests/'
  _story '- `tests/listed.bats`' '- `src/calc.py`: called by `scripts/run_tests.py`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("scripts/run_tests.py"))'
  rm -f "$RAN"/*
  _story '- `tests/listed.bats`' '- `src/calc.py`: called by `scripts/run_tests.py`' '- `scripts/run_tests.py`'
  _qa_refuses scripts/run_tests.py 'pytest cannot be asked'
  for line in '- Added new test `tests/test_gone.py`' '- Added new test tests/test_gone.py' '- New: tests/test_gone.py' \
    '- `src/calc.py`, `app/gone/tests.py`' '- A Node.js and new/old test tests/test_gone.py' '- Replaces the old run_tests.py script' \
    '| the new test tests/test_gone.py |' $'- `src/calc.py`\n- the new test tests/test_gone.py' $'- `src/calc.py`\n  tests/test_gone.py' \
    $'- `src/calc.py`\n\nNew test tests/test_gone.py'; do
    rm -f "$RAN"/*
    _story '- `tests/listed.bats`' "$line"
    _qa_refuses 'not found in the reviewed commit' || { echo "$line"; return 1; }
  done
}

@test "qa run: a listed Python file that defines tests under any other name, or does not exist, is named" {
  _py_project
  local path
  for path in app/LoginTest.py app/login_Test.py app/Tests.py tools/check_login.py tests/fixtures/check.py; do _py_file "$path" 'fail test_red'; done
  _py_file app/test_old.py 'pass test_old'
  _commit names
  git -C "$TREE" rm -q app/test_old.py
  _commit deleted
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  for path in app/LoginTest.py app/login_Test.py app/Tests.py tools/check_login.py tests/fixtures/check.py 'tests/check_gone.py (not found)' 'app/test_old.py (deleted)'; do
    _story '- `tests/listed.bats`' "- \`${path%% *}\`"
    _qa_passes || { echo "$path"; return 1; }
    jq -e --arg path "$path" 'any(.diagnostics[]; startswith("not run, ") and contains($path))' "$(_qa_evidence)" || { echo "$path"; return 1; }
  done
}

@test "gate: the runner decides which entries came into the File List after the run" {
  _py_project
  _py_file 'app/my_test tool.py' 'fail test_red'
  _py_file app/tests.py 'fail test_red'
  _py_file app/LoginTest.py 'fail test_red'
  _commit late
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local path
  for path in 'app/my_test tool.py' app/tests.py app/LoginTest.py 'app/*.py' 'app/tests.{py,pyi}'; do
    _story '- `tests/listed.bats`'
    _qa_passes || return 1
    _story '- `tests/listed.bats`' "- \`$path\`"
    _qa_row_refused "$path" || { echo "$path"; return 1; }
  done
  # Headings and code blocks are read as the runner reads them.
  _story '- `tests/listed.bats`'
  _qa_passes
  _story '- `tests/listed.bats`' '```' '# more' 'app/tests.py' '```'
  _qa_row_refused app/tests.py
  _story '- `tests/listed.bats`' '- `app/tests.py`'
  sed 's/File List/FILE LIST/' "$STORY" > "$TEST_TMP/upper.md" && cp "$TEST_TMP/upper.md" "$STORY"
  _qa_row_refused app/tests.py
  # A source needs no result, and no jq either.
  _story '- `src/alpha.sh`'
  _qa_passes
  _story '- `src/alpha.sh`' '- `src/calc.py`'
  _path_without jq
  PATH="$TEST_TMP/path" _qa_gate PASSED; _exit_is 0
}

# ---------- Evidence that cannot be read ----------

@test "gate: evidence whose results per file cannot be read backs no PASSED" {
  _go_project
  _story '- `api/calc/plain_test.go`'
  _qa_passes
  _story '- `api/calc/plain_test.go`'
  jq '.suites[0].files = "none"' "$(_qa_evidence)" > "$TEST_TMP/text.json"
  cp "$TEST_TMP/text.json" "$(_qa_evidence)"
  _qa_row_refused 'the per-file results of the execution evidence cannot be read'
}

@test "check-merged: when the rule about files without a test cannot be asked, the tests did not pass" {
  _py_project
  mkdir -p "$TEST_TMP/shim"
  # jq fails only for that rule.
  printf '#!/bin/sh\ncase "$*" in *"it holds no test"*) exit 5 ;; esac\nexec "%s" "$@"\n' "$(command -v jq)" > "$TEST_TMP/shim/jq"
  chmod +x "$TEST_TMP/shim/jq"
  PATH="$TEST_TMP/shim:$PATH" _check
  _exit_is 3
  [[ "$(_result)" == *'NO EVIDENCE: no test was executed that the evidence shows'* ]] || { _result; return 1; }
  _not_eligible
}

# ---------- The File List grew after the run ----------

@test "gate: a listed test of any runner that has no result in the evidence backs no PASSED" {
  _js_project
  _go_project
  _whole_project_tier 'bats tests/'
  _js_file web/src/later.test.ts 'fail breaks'
  _js_file web/src/later.spec.ts 'fail breaks'
  _py_file tests/test_later.py 'fail test_l'
  _go_file api/calc/later_test.go - 'TestLater|t.Fatal("red")'
  _commit later
  local first path
  for first in '- `tests/listed.bats`' '- `api/calc/plain_test.go`'; do
    for path in web/src/later.test.ts web/src/later.spec.ts tests/test_later.py api/calc/later_test.go; do
      _story "$first"
      _qa_passes || return 1
      _story "$first" "- \`$path\`"
      _qa_row_refused "$path" 'no result in this evidence' || { echo "$first $path"; return 1; }
    done
  done
  # The same for a name that can be a test: the evidence has no result and no note for it.
  _py_file app/tests.py 'fail test_l'
  _py_file app/open_spec.py '=x = 1'
  _commit asked
  for first in '- `tests/listed.bats`' '- `api/calc/plain_test.go`'; do
    _story "$first" '- `app/open_spec.py`'
    _qa_passes || return 1
    _story "$first" '- `app/open_spec.py`' '- `app/tests.py`'
    _qa_row_refused app/tests.py 'no result in this evidence' || { echo "$first"; return 1; }
    [[ "$output" != *open_spec.py* ]] || return 1
  done
  # A listed file that is not in the commit cannot be compared.
  _story '- `api/calc/plain_test.go`' '- `api/calc/gone_test.go`'
  _qa_row_refused api/calc/gone_test.go
  # Totals of a CI run at the commit know no files.
  jq '.suites[].files = [] | .tier = "ci" | .ci_source = {provider: "github-actions"}' "$(_qa_evidence)" > "$TEST_TMP/ci.json"
  cp "$TEST_TMP/ci.json" "$(_qa_evidence)"
  _qa_gate PASSED; _exit_is 0
  # The commit of the row decides, not a later one that deletes the file.
  _story '- `api/calc/plain_test.go`'
  _qa_passes
  _story '- `api/calc/plain_test.go`' '- `api/calc/later_test.go`'
  git -C "$TREE" rm -q api/calc/later_test.go
  git -C "$TREE" commit -q -m gone
  _qa_row_refused api/calc/later_test.go
  # A deleted one needs no result.
  git -C "$TREE" rm -q web/src/later.test.ts
  _commit deleted
  _story '- `api/calc/plain_test.go`' '- `web/src/later.test.ts`'
  _qa_passes
}
