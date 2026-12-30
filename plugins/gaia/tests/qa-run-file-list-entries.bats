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

@test "pytest: a file whose name can be a test and that imports its tests is refused when pytest cannot be asked" {
  _py_project
  local n=0 text command path
  _py_file app/cases.py 'fail test_red'
  mkdir "$TREE/app/k0"; printf '\357\273\277from app.cases import *\n' > "$TREE/app/k0/tests.py"
  _py_file app/broken/test_broken.py '=import not_there'
  # Tests by name: one line, brackets, "as", a condition, a line that goes on, no blanks.
  for text in 'from app.cases import test_red' $'from app.cases import (\n    other,  # (one)\n    test_red,\n)' 'from app.cases import red as test_red' \
      'from app.cases import other, TestLogin' $'try:\n    from .cases import test_red\nexcept ImportError: pass' $'from app.cases \\\n    import other, \\\n    test_red' \
      'import os; from app.cases import(test_red)' $'from app.cases import \\\r\n    test_red\r' \
      'from app.cases import *' $'from app.cases import (  \n    *)' 'from .cases import*' 'from . import *' 'from ..other import *' 'from app . cases import *' 'from cases import *' 'from app.gone import *  # made by a build' \
      $'"""Which names to import (all of them.\n"""\nfrom app.cases import (test_red)'; do
    n=$((n + 1))
    _py_file "app/k$n/tests.py" "=$text"
  done
  _commit imports
  # A command that is not followed, and a call that gives no answer.
  for command in 'uv run pytest' 'pytest'; do
    _config_js 'bats tests/' "  - {name: py, language: python, paths: [\"app/**\"], test_cmd: \"$command\"}"
    text='pytest cannot be asked'; [ "$command" != pytest ] || text='does not say whether it holds tests'
    for path in $(seq 0 "$n"); do
      # One of each kind is enough for the second command.
      case "$command:$path" in pytest:1|pytest:9|uv*) ;; *) continue ;; esac
      _story '- `tests/listed.bats`' "- \`app/k$path/tests.py\`"
      _qa_refuses "app/k$path/tests.py" "$text" || { cat "$TREE/app/k$path/tests.py"; return 1; }
    done
    _check; _exit_is 3
  done
  # Pytest answers: it decides alone.
  git -C "$TREE" rm -qr app/broken
  _commit answer
  _story '- `tests/listed.bats`' '- `app/k1/tests.py`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests: app/k1/tests.py"))'
}

@test "pytest: a script whose name can be a test and that imports no tests stops no qa run" {
  _py_project
  local n=0 text path
  _py_file app/cases.py 'fail test_red'
  mkdir -p "$TREE/docs/html"; echo x > "$TREE/docs/html/index.txt"
  for text in 'from os.path import *' 'from html import *' 'from sqlalchemy import testing' 'import testing, app.cases' 'import app.test_cases as test_cases' $'test_dir = "x"\ntests = test_dir' \
      'from tests.data import path' 'from app.cases import test_red as red' 'from app.cases import latest, contest' '# from app.cases import *' $'"""Taken from the old app: import test_red"""'; do
    n=$((n + 1))
    _py_file "tools/k$n/run_tests.py" "=$text"
  done
  _commit scripts
  _config_js 'bats tests/' '  - {name: py, language: python, paths: ["tools/**"], test_cmd: "uv run pytest"}'
  for path in $(seq "$n"); do
    _story '- `tests/listed.bats`' "- \`tools/k$path/run_tests.py\`"
    _qa_passes || { cat "$TREE/tools/k$path/run_tests.py"; return 1; }
    _qa_is "any(.diagnostics[]; contains(\"not clear whether they are tests: tools/k$path/run_tests.py;\"))" || return 1
  done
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
  printf 'from tools.api_tests import *\n' > "$TREE/tools/star_tests.py"
  _commit folders
  _config_js 'bats tests/'
  TREE="$TREE/product"
  _story '- `tests/a.bats`' '- `tools/run_tests.py`'
  _qa_passes
  _qa_is 'any(.diagnostics[]; contains("not clear whether they are tests: tools/run_tests.py"))'
  _story '- `tests/a.bats`' '- `tools/api_tests.py`'
  _qa; _exit_is 3
  _story '- `tests/a.bats`' '- `tools/star_tests.py`'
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
