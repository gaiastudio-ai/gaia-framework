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
  # A program in a test folder that may be a test is no part of the evidence here.
  printf 'x\n' > "$TREE/tests/thing.sh"
  _commit thing
  _story '- `tests/listed.bats`' '- `tests/thing.sh`'
  _qa_passes
  _qa_is '.diagnostics == []'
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
  _qa_is '[.suites[].name] == ["go", "pytest", "vitest"] and ([.suites[].files[].file | sub(".*/"; "")] == ["sum_test.go", "test_sum.py", "add.test.ts"])'
  [ ! -e "$RAN/go-TestPlain" ]
  _story '- `src/alpha.sh`' '- `api/calc/sum.go`'
  _qa; _exit_is 3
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
  _py_file tests/test_slow.py 'hang' 'pass test_slow'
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

@test "pytest: failures, load errors, empty files and unusable reports back no PASSED" {
  _py_project
  _py_file tests/test_red.py 'pass test_a' 'fail test_b < & "c"'
  _py_file tests/test_load.py 'error'
  _py_file tests/test_empty.py '=x = 1'
  _py_file tests/test_none.py 'no-report'
  _py_file tests/test_cut.py 'pass test_a' 'pass test_b' 'cut'
  _py_file tests/test_wrong.py 'pass test_a' 'other-file'
  _py_file tests/test_exit.py 'pass test_a' 'exit 1'
  _commit results
  local name
  for name in red load empty none cut wrong exit; do
    _story '- `tests/test_sum.py`' "- \`tests/test_$name.py\`"
    _qa; _exit_is 0 || return 1
    case "$name" in
      red) _qa_is '.suites[0].fail_count == 1 and .suites[0].pass_count == 3' ;;
      load) _qa_is '.suites[0].fail_count == 1' ;;
      exit) _qa_is 'any(.diagnostics[]; contains("ended with exit code 1") and contains("tests/test_exit.py"))' ;;
      *) _qa_is '[.suites[0].files[].part_of_run] == [true, false]' ;;
    esac || { echo "$name"; return 1; }
    _qa_row_refused || { echo "$name"; return 1; }
  done
  _story '- `tests/test_red.py`'
  _check; _exit_is 2
  grep -qF 'test_b < & "c"' "$(_report)"
}

@test "pytest: a skip counts as intended only when a mark writes it into the file" {
  _py_project
  _py_file tests/test_marks.py 'pass test_a' 'skip test_later' 'xfail test_known'
  _commit marks
  _story '- `tests/test_marks.py`'
  _qa_passes
  _qa_is '.suites[0].pass_count == 1 and .suites[0].skip_count == 2 and .suites[0].files[0].skipped_tests[0].reason == "not \"now\""'
  local word n=0
  for word in '@pytest.mark.skipif(no_db, reason="x")' '    pytest.skip("no db")' '    pytest.importorskip("numpy")' '    self.skipTest("no")' \
    '@unittest.skipUnless(db, "x")' '    raise unittest.SkipTest("x")' '    pytest.xfail("x")' '    skip("x")' 'mark = pytest.mark.skip' '# nothing'; do
    n=$((n + 1))
    printf '# pass test_a\n# skip test_b\n%s\n' "$word" > "$TREE/tests/test_run$n.py"
    # A written mark for another test does not excuse the one from the run.
    [ "$n" -gt 8 ] || printf '@pytest.mark.skip\ndef test_c(): pass\n' >> "$TREE/tests/test_run$n.py"
  done
  _commit skips
  while [ "$n" -gt 0 ]; do
    _story "- \`tests/test_run$n.py\`"
    _qa; _exit_is 0 || return 1
    _qa_row_refused 'skipped by the run' test_b || { cat "$TREE/tests/test_run$n.py"; return 1; }
    n=$((n - 1))
  done
}

@test "pytest: coverage in the settings is turned off for the run and said" {
  _py_project
  printf '[pytest]\naddopts =\n    -q\n    --cov=src --cov-report=xml --cov-fail-under=80\n' > "$TREE/pytest.ini"
  _commit coverage
  _qa_passes
  [ ! -e "$TREE/coverage.xml" ]
  _qa_is 'any(.diagnostics[]; contains("coverage in pytest.ini"))'
  # Without coverage there, the option is not given: pytest knows it only with its plugin.
  printf '[pytest]\naddopts = -q\n# --cov=src\n' > "$TREE/pytest.ini"
  _commit plain
  _qa_passes
  [[ "$(tail -1 "$RAN/py.log")" != *--no-cov* ]]
}

@test "pytest: the forms of the command that are followed" {
  _py_project
  _py_runner "$TREE/.venv"
  printf '.venv/\n' >> "$TREE/.gitignore"
  mkdir -p "$TREE/svc/tests" "$TREE/conf"
  _py_file svc/tests/test_svc.py 'pass test_svc'
  printf '[pytest]\n' > "$TREE/conf/own.ini"
  _commit forms
  local n=0 command want path
  while IFS='|' read -r command path want; do
    _config_js "$command"
    _story "- \`$path\`"
    mv "$RAN" "$TEST_TMP/ran-$((n += 1))"; mkdir "$RAN"
    _qa; _exit_is 0 || { echo "$command: $output"; return 1; }
    [[ "$(cat "$RAN/py.log")" == *"$want"* ]] || { printf '%s\n' "$command"; cat "$RAN/py.log"; return 1; }
    _qa_is '.suites[0].exit_code == 0 and .suites[0].fail_count == 0 and .suites[0].files[0].part_of_run == true' || { echo "$command"; return 1; }
  done <<EOF
pytest -q --tb=short --maxfail 2 -ra|tests/test_sum.py|pytest|$TREE|
python3 -m pytest tests|tests/test_sum.py|python3|$TREE|
.venv/bin/python3 -m pytest|tests/test_sum.py|python3|$TREE|
cd svc && ../.venv/bin/pytest tests/|svc/tests/test_svc.py|pytest|$TREE/svc|
pytest tests && cd svc && pytest|svc/tests/test_svc.py|pytest|$TREE/svc|
pytest -c conf/own.ini tests/test_sum.py|tests/test_sum.py|-c conf/own.ini
npm ci && pytest --cov=src --cov-fail-under=80|tests/test_sum.py|pytest|$TREE|
EOF
  _qa_is 'any(.diagnostics[]; contains("--cov, --cov-fail-under"))'
}

@test "pytest: every other form is refused by name, without a value of the command" {
  _py_project
  _py_file tests/test_b.py 'pass test_b'
  _commit second
  local command
  for command in 'pytest -k s3cret' 'pytest -m s3cret' 'pytest --ignore=s3cret' 'pytest -p s3cret' 'pytest -o x=s3cret' 'pytest tests/test_b.py' \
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

@test "pytest: the settings that the project's command reads decide, not those near the file" {
  _py_project
  _py_file more/test_more.py 'pass test_more'
  printf '[pytest]\ntestpaths =\n    tests\n    unit\n' > "$TREE/pytest.ini"
  _commit settings
  _qa_passes
  _story '- `more/test_more.py`'
  mv "$RAN" "$TEST_TMP/ran-1"; mkdir "$RAN"
  _qa_refuses more/test_more.py testpaths
  # Folders behind pytest take the place of testpaths.
  _config_js 'pytest more tests'
  _qa; _exit_is 0
  # The same setting as a list in pyproject.toml, and one that cannot be read.
  git -C "$TREE" rm -q pytest.ini
  printf '[tool.pytest.ini_options]\ntestpaths = [\n  "tests",\n]\n' > "$TREE/pyproject.toml"
  _commit toml
  _config_js 'pytest'
  mv "$RAN" "$TEST_TMP/ran-2"; mkdir "$RAN"
  _qa_refuses more/test_more.py testpaths
  _story '- `tests/test_sum.py`'
  _qa; _exit_is 0
  printf '[tool.pytest.ini_options]\ntestpaths = ["t*"]\n' > "$TREE/pyproject.toml"
  _commit glob
  mv "$RAN" "$TEST_TMP/ran-3"; mkdir "$RAN"
  _qa_refuses tests/test_sum.py testpaths
  # A settings file beside the test that the project's command does not read.
  printf '[tool.pytest.ini_options]\npython_files = "check_*.py"\n' > "$TREE/pyproject.toml"
  _commit names
  _qa; _exit_is 0
  _qa_is 'any(.diagnostics[]; contains("python_files"))'
  printf '[pytest]\n' > "$TREE/tests/pytest.ini"
  _commit inner
  mv "$RAN" "$TEST_TMP/ran-4"; mkdir "$RAN"
  _qa_refuses tests/test_sum.py 'settings'
}
