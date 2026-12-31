#!/usr/bin/env bats
# qa-run-file-list-entries.bats
#
# What the local test run of the QA review and --check-merged make of the entries of
# a File List that name no single test file: folders, patterns, bullets, remarks,
# helpers and scripts, and what review-gate.sh makes of entries without a result.
# Go tests run with the real go command. vitest, jest and pytest are stand-ins that
# write the report of the real program; the fixtures are in
# test-automate-check-merged.bash.
#
# A missing script or a missing go fails these tests. No test here is skipped.

load 'test_helper.bash'
load 'test-automate-check-merged.bash'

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

@test "pytest: a file whose name can be a test needs the answer of pytest, whatever its text says" {
  _py_project
  _py_file app/cases.py 'fail test_red'
  _py_file app/tests.py '=from app.cases import *'
  _py_file app/k/login_tests.py '=import app.cases as cases' '=test_red = cases.test_red'
  _py_file scripts/run_tests.py '=import sys' '=tests = sys.argv[1:]'
  _py_file tools/open_spec.py '=X = 1'
  _bats_file open_spec true
  _py_file app/broken/test_broken.py '=import not_there'
  _commit names
  local command path text
  # No command, one that is not followed, and a call that gives no answer.
  for command in '' 'uv run pytest' 'pytest'; do
    _config_js 'bats tests/' ${command:+"  - {name: py, language: python, paths: [\"**\"], test_cmd: \"$command\"}"}
    text='pytest cannot be asked'; [ "$command" != pytest ] || text='does not say whether it holds tests'
    for path in app/tests.py app/k/login_tests.py scripts/run_tests.py tools/open_spec.py; do
      _story '- `tests/listed.bats`' "- \`$path\`"
      _qa_refuses "listed file $path" "$text" 'verdict=UNVERIFIED' || { echo "$command $path"; return 1; }
    done
    _check; _exit_is 3 || return 1
  done
  # Without the folder of the code nothing can be asked either.
  _config_js 'bats tests/'
  sed "s|^project_path: .*|project_path: $TREE|" "$CONFIG" > "$TEST_TMP/abs.yaml"
  run bash "$RUNNER" --story-key "$KEY" --workdir "$OUT/qa" --config "$TEST_TMP/abs.yaml" --context local --story-file "$STORY" --require-story-scope
  _exit_is 3
  [[ "$output" == *'--code-tree'* ]] || { echo "$output"; return 1; }
  # Pytest answers: a file without a test goes on and is named.
  git -C "$TREE" rm -qr app/broken
  _commit answer
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  for path in scripts/run_tests.py app/tests.py; do
    _story '- `tests/listed.bats`' "- \`$path\`"
    _qa_passes || { echo "$path"; return 1; }
    _qa_is "([.suites[].files[].file | sub(\".*/\"; \"\")] == [\"listed.bats\"]) and any(.diagnostics[]; contains(\"not clear whether they are tests: $path;\"))" || { echo "$path"; return 1; }
  done
  # The .bats file of such a source runs, as for every other source.
  _story '- `tools/open_spec.py`'
  _qa_passes
  _qa_is '[.suites[].files[].file | sub(".*/"; "")] == ["open_spec.bats"]'
}

@test "pytest: a listed file of any other name runs when pytest collects a test from it" {
  _py_project
  _py_file app/check_login.py '=def check_red(): assert False' 'fail test_red'
  _py_file app/check_disk.py 'pass test_disk'
  _py_file app/calc.py '=X = 1'
  _py_file app/sub/calc.py '=X = 1'
  _py_file app/fixtures/check_old.py 'fail test_old'
  printf '[pytest]\npython_files = check_*.py test_*.py\n' > "$TREE/pytest.ini"
  _commit names
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local first
  for first in '- `tests/listed.bats`' '- `tests/test_sum.py`'; do
    _ran_anew
    _story "$first" '- `app/calc.py`' '- `app/check_login.py`' '- `app/sub/calc.py`' '- `app/check_disk.py`' '- `app/fixtures/check_old.py`'
    _qa; _exit_is 0 || return 1
    _qa_is '[.suites[] | select(.name == "pytest") | .files[] | [(.file | sub(".*/"; "")), .fail_count]] | contains([["check_login.py", 1], ["check_disk.py", 0]])' || return 1
    _qa_is '.diagnostics | any(contains("calc.py") or contains("check_login")) | not' || return 1
    # A file of a fixture folder is never run.
    _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests: app/fixtures/check_old.py;"))' || return 1
    _qa_row_refused || return 1
    # One question for all files of one call.
    [ "$(grep -c -- ' --collect-only' "$RAN/py.log")" -eq 1 ] || { cat "$RAN/py.log"; return 1; }
  done
  _check
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
  _story '- `tests/listed.bats`' '- `app/check_disk.py`'
  _qa_passes
  # Pytest cannot be asked, or gives no answer: a note, and the run goes on.
  _story '- `tests/listed.bats`' '- `app/check_login.py`'
  _config_js 'bats tests/'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests: app/check_login.py;"))'
  _py_file tests/test_broken.py '=import not_there'
  _commit broken
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests: app/check_login.py;"))'
  # The other file has a name that can be a test: it alone is refused.
  _py_file app/tests.py 'fail test_red'
  _commit asked
  _story '- `tests/listed.bats`' '- `app/check_login.py`' '- `app/tests.py`'
  _ran_anew
  _qa_refuses 'listed file app/tests.py: the project'
}

@test "qa run: a pattern in the File List is refused beside tests of other runners, and beside bats files when it is one of test names" {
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
    _ran_anew
    _story '- `tests/listed.bats`' "- \`$entry\`"
    case "$entry" in
      'app/*.py'|*.go|'web/*.ts')
        _qa_passes || { echo "$entry"; return 1; }
        jq -e --arg entry "$entry (a pattern)" 'any(.diagnostics[]; contains($entry))' "$(_qa_evidence)" || { echo "$entry"; return 1; } ;;
      *) _qa_refuses "$entry" 'is a pattern' || { echo "$entry"; return 1; } ;;
    esac
  done
  # Type declarations are never tests.
  _story '- `tests/test_sum.py`' '- `web/types/*.d.ts`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("d.ts")) | not'
  _check; _exit_is 0
}

@test "qa run: an entry without a file ending that hides a test is refused when it stands for tests, and a folder is named" {
  _py_project
  _py_file app/test_red.py 'fail test_red'
  _py_file lib/tests.py 'fail test_lib'
  _py_file 'tools/run_tests.py' '=import sys'
  _py_file app/testdata/test_data.py 'fail test_data'
  _text() { mkdir -p "$(dirname "$TREE/$1")"; printf 'x\n' > "$TREE/$1"; }
  _text docs/a.md; _text web/a.test.ts; _text pkg/b_test.go; _text pkg/sub/c_test.go; _text lib/r.bats
  _commit entries
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local entry line test
  for entry in 'app/test_*' 'app/test_r??' 'app/test_red.*' 'app/test_red.p*' 'app/{x,test_red}' '**/test_red*' 'pkg/b_*' 'pkg/*/' "${TREE##*/}/app/test_*"; do
    rm -f "$RAN"/*
    _story '- `tests/test_sum.py`' "- \`$entry\`"
    _qa_refuses "$entry" 'is a pattern' || { echo "$entry"; return 1; }
    _ran_anew
    _story '- `tests/listed.bats`' "- \`$entry\`"
    case "$entry" in
      # It stands for any file: named beside .bats files.
      pkg/*) _qa_passes && jq -e --arg entry "$entry (a pattern)" 'any(.diagnostics[]; contains($entry))' "$(_qa_evidence)" || { echo "$entry"; return 1; } ;;
      *) _qa_refuses "$entry" 'is a pattern' || { echo "$entry"; return 1; } ;;
    esac
  done
  # A name without its ending.
  for entry in app/test_red web/a.test lib/r; do
    for test in tests/test_sum.py tests/listed.bats; do
      _ran_anew
      _story "- \`$test\`" "- \`$entry\`"
      _qa_refuses "$entry" 'without its ending' 'list every file' || { echo "$test $entry"; return 1; }
    done
  done
  # A file of the commit that has no ending is itself the entry.
  _text bin/deploy; _text bin/deploy.bats
  _commit deploy
  for entry in bin/deploy "${TREE##*/}/bin/deploy"; do
    _story '- `tests/listed.bats`' "- \`$entry\`"
    _qa_passes || { echo "$entry"; return 1; }
    _qa_is 'any(.diagnostics[]; contains("bin/deploy"))' || return 1
  done
  # A folder stops nothing, also when its tests.py only imports.
  _py_file more/tests.py '=from app.test_red import *'
  _commit more
  for line in '- `app`' '- app' '- `app/`' '- `lib/`' '- New folder: lib/' '- `more/`' '- `tools/`' '- `pkg`' '| **app/** | new |'; do
    entry="$(printf '%s' "$line" | sed -E 's/^.*(app|lib|pkg|more|tools)/\1/; s/[`|* ].*$//')"
    for test in tests/test_sum.py tests/listed.bats; do
      _story "- \`$test\`" "$line"
      _qa_passes || { echo "$line"; return 1; }
      jq -e --arg entry "${entry%/}" 'any(.diagnostics[]; startswith("not run, because the File List names no single file") and contains($entry))' "$(_qa_evidence)" || { echo "$test $line"; return 1; }
    done
  done
  # Nothing is hidden: no test there, only a fixture, or a test that ran.
  for entry in 'docs/*' 'docs' 'app/testdata/*' 'tests/test_s*' 'app/*/' 'gone/*'; do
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

@test "qa run: a folder with brackets or a blank in its name is named when a test there did not run" {
  _py_project
  _py_file 'app/[slug]/test_red.py' 'fail test_red'
  _py_file 'app/(auth)/test_in.py' 'fail test_in'
  _py_file 'my app/test_my.py' 'fail test_my'
  _js_file 'web/app/[id]/page.test.tsx' 'fail page'
  _commit brackets
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local entry test
  for entry in 'app/[slug]/' 'app/[slug]' 'web/app/[id]/' 'app/(auth)/' 'app/(auth)' 'my app/'; do
    for test in tests/listed.bats tests/test_sum.py; do
      _story "- \`$test\`" "- \`$entry\`"
      _qa_passes || { echo "$entry"; return 1; }
      jq -e --arg entry "${entry%/}" 'any(.diagnostics[]; startswith("not run, because the File List names no single file") and contains($entry))' "$(_qa_evidence)" || { echo "$test $entry"; return 1; }
    done
  done
  for entry in 'app/[slug]/test_*' 'app/[slug]/test_red' 'app/(auth)/test_*' 'my app/test_*' 'my app/test_my'; do
    _ran_anew
    _story '- `tests/listed.bats`' "- \`$entry\`"
    _qa_refuses "listed entry $entry is" || { echo "$entry"; return 1; }
  done
  # A command names no entry.
  _story '- `tests/listed.bats`' '- `make -C app all`'
  _qa_passes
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

@test "qa run: a script of another folder of the repository whose name can be a test is refused" {
  mkdir -p "$TREE/product/tests" "$TREE/tools"
  printf '@test "a" { true; }\n' > "$TREE/product/tests/a.bats"
  printf 'import sys\n' > "$TREE/tools/run_tests.py"
  printf 'def test_red():\n    assert False\n' > "$TREE/tools/api_tests.py"
  _commit folders
  _config_js 'bats tests/'
  TREE="$TREE/product"
  local path
  for path in run_tests api_tests gone_tests; do
    _story '- `tests/a.bats`' "- \`tools/$path.py\`"
    _qa_refuses "tools/$path.py" || return 1
  done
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
  # Some editors put a mark in front of the first line.
  printf '\357\273\277def test_red(): assert False\n' > "$TREE/app/marked.py"
  _py_file app/test_old.py 'pass test_old'
  _commit names
  git -C "$TREE" rm -q app/test_old.py
  _commit deleted
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  for path in app/LoginTest.py app/login_Test.py app/Tests.py tools/check_login.py tests/fixtures/check.py app/marked.py 'tests/check_gone.py (not found)' 'app/test_old.py (deleted)'; do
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
  _py_file app/test_r.py 'fail test_red'
  mkdir "$TREE/bin"; echo x > "$TREE/bin/a.bats"
  _commit late
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
  local path
  for path in 'app/my_test tool.py' app/tests.py app/LoginTest.py 'app/*.py' 'app/tests.{py,pyi}' 'app/test_*' 'app/test_r' 'app/*' 'bin/a'; do
    _story '- `tests/listed.bats`'
    _qa_passes || return 1
    _story '- `tests/listed.bats`' "- \`$path\`"
    _qa_row_refused "$path" || { echo "$path"; return 1; }
  done
  # A pattern whose tests all ran hides nothing.
  _story '- `tests/listed.bats`'
  _qa_passes
  _story '- `tests/listed.bats`' '- `tests/list*`'
  _qa_gate PASSED; _exit_is 0
  # The test it stands for is named by a note of its own.
  _config_js 'pytest'
  _story '- `tests/test_sum.py`' '- `tests/l*`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; startswith("not run, because no test command") and contains("tests/listed.bats"))'
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["**"], test_cmd: "pytest"}'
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
  _py_project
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
  printf '  - {name: py, language: python, paths: ["app/**"], test_cmd: "pytest"}\n' >> "$CONFIG"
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
