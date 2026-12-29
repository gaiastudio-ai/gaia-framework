# shellcheck shell=bash
# test-automate-check-merged.bash
#
# What the test files of /gaia-test-automate --check-merged share: a temporary git
# repository as the merged checkout, a story, a project config, stand-ins for
# vitest and jest, and the calls of the check and of the review gate.
#
# The scripts are called by path, so a missing script fails the tests with exit 127.

setup() {
  common_setup
  unset REVIEW_GATE_PROOF_OF_EXECUTION
  CHECK="$SCRIPTS_DIR/../skills/gaia-test-automate/scripts/subcmd-check-merged.sh"
  RUNNER="$SCRIPTS_DIR/review-common/qa-test-runner.sh"
  GATE="$SCRIPTS_DIR/review-gate.sh"
  export GAIA_STATE_DIR="$TEST_TMP/state"
  export IMPLEMENTATION_ARTIFACTS="$TEST_TMP/impl"
  # A made-up key, put together here because it belongs to no story.
  KEY="E$((1))-S$((1))"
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

# _together <case>...: cases that do not need each other run side by side, so that
# a limit is waited for once. A case is a function with arguments, in one word.
# Each has a project of its own, as if it were a test, and stops at its first
# failed line. The output of a case that failed is shown.
_together() {
  local case n=0 bad=0 pids=()
  for case in "$@"; do
    n=$((n + 1))
    mkdir -p "$TEST_TMP/case-$n"
    # shellcheck disable=SC2086 # the words of the case are its arguments
    ( set -e; BATS_TEST_TMPDIR="$TEST_TMP/case-$n"; setup; $case ) > "$TEST_TMP/case-$n.log" 2>&1 &
    pids[n]=$!
  done
  n=0
  for case in "$@"; do
    n=$((n + 1))
    wait "${pids[n]}" || { bad=1; printf 'case failed: %s\n' "$case"; cat "$TEST_TMP/case-$n.log"; }
  done
  [ "$bad" -eq 0 ]
}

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
  [[ "$input" == *"$1"* ]] || return 1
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
_refused() {
  # Every line returns by itself: behind || or && bash does not stop at one.
  _check
  _exit_is 3 || return 1
  [ ! -e "$RAN/listed" ] || return 1
  [ ! -e "$RAN/js.log" ] || return 1
  [ "$(jq -r .skipped "$(_evidence)")" = true ] || return 1
  local text
  for text in "$@"; do
    grep -qF -- "$text" "$(_report)" || { printf 'missing: %s\n' "$text" >&2; cat "$(_report)" >&2; return 1; }
  done
}

# The same, and the gate takes no PASSED for it. In a loop over many rows
# _refused is enough, with one _not_eligible at the end: the gate reads the
# evidence, and that is the same for every refusal.
_refuses() {
  _refused "$@" || return 1
  _not_eligible
}

_pick() { # _pick <path> [code tree]
  run bash "$RUNNER" --pick-runner "$1" --code-tree "${2:-$TREE}" --config "$CONFIG"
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

_result() { grep -F '**Result:**' "$(_report)"; }

# _private_outputs: every temporary file the check removes with rm is readable for its
# owner only. The files are looked at by a stand-in for rm.
_private_outputs() {
  local rm; rm="$(command -v rm)"
  mkdir -p "$TEST_TMP/shim"
  { printf '#!/bin/sh\nfor f in "$@"; do [ ! -f "$f" ] || ls -l "$f" >> "%s/modes"; done\n' "$TEST_TMP"
    printf 'exec "%s" "$@"\n' "$rm"; } > "$TEST_TMP/shim/rm"
  chmod +x "$TEST_TMP/shim/rm"
  umask 022
  PATH="$TEST_TMP/shim:$PATH" _check
  _exit_is 0 || return 1
  [ "$(grep -c . "$TEST_TMP/modes")" -ge 1 ] || return 1
  ! grep -v '^-rw-------' "$TEST_TMP/modes" || return 1
}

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

# ---------- Python tests, run with a stand-in for pytest ----------

# _py_runner [folder]: a stand-in for a Python with pytest, in <folder>/bin: "pytest" and
# "python3 -m pytest". It writes the JUnit report of pytest. The lines of a test file say
# what happens: "# pass NAME", "# fail NAME", "# error" (cannot be loaded), "# skip NAME",
# "# xfail NAME", "# no-report", "# other-file" (the results are those of another file),
# "# in CLASS" (the results after it are of that class), "# cut" (the report ends in the middle), "# exit N", "# hang". Without a result line it
# ends with 5, as pytest does without a test. Names in the report are written from the
# folder that holds the settings file, else from the start folder. No real pytest is
# needed or used.
_py_runner() {
  local bin="${1:-$TEST_TMP/py}/bin"
  mkdir -p "$bin"
  cat > "$bin/pytest" <<SH
#!/bin/sh
printf '%s|%s|%s|%s\n' "\${PY_AS:-pytest}" "\$(pwd -P)" "\$*" "\${PYTEST_ADDOPTS-unset}" >> "$RAN/py.log"
out="" config="" before="" cache=""
for a in "\$@"; do
  case "\$a" in --junitxml=*) out="\${a#--junitxml=}" ;; cache_dir=*) cache="\${a#cache_dir=}" ;; esac
  [ "\$before" != -c ] || config="\$a"
  before="\$a" file="\$a"
done
[ -z "\$cache" ] || mkdir -p "\$cache/v"
[ -n "\$cache" ] || { mkdir -p .pytest_cache; echo x > .pytest_cache/x; }
[ -n "\$PYTHONDONTWRITEBYTECODE" ] || { mkdir -p __pycache__; echo x > __pycache__/x; }
root="\$(pwd -P)"
if [ -n "\$config" ]; then root="\$(cd "\$(dirname "\$config")" && pwd -P)"; fi
# A conftest.py with "# breaks" ends the run when pytest loads it: from the folder of the
# file up to the border, which is given or the nearest folder with a project file.
dir="\$(dirname "\$file")" cut=""
for a in "\$@"; do case "\$a" in --confcutdir=*) cut="\$(cd "\${a#--confcutdir=}" && pwd -P)" ;; esac; done
while :; do
  if grep -qs '^# breaks' "\$dir/conftest.py"; then echo 'ImportError while loading conftest' >&2; exit 4; fi
  if [ -z "\$cut" ] && { [ -f "\$dir/pyproject.toml" ] || [ -f "\$dir/setup.py" ] || [ -f "\$dir/pytest.ini" ]; }; then break; fi
  if [ "\$dir" = "\${cut:-\$(pwd -P)}" ] || [ "\$dir" = / ]; then break; fi
  dir="\$(dirname "\$dir")"
done
if grep -q '^# hang' "\$file"; then sleep 15; fi
# Coverage from the settings: a report in the start folder, and a limit that is missed.
if [ -f pytest.ini ] && grep -q -- '^[^#]*--cov=' pytest.ini; then
  case " \$* " in *' --no-cov '*) ;; *) echo report > coverage.xml; exit 1 ;; esac
fi
if grep -q '^# no-report' "\$file"; then exit 0; fi
up=""
while [ "\${file#"\$root"/}" = "\$file" ] && [ "\$root" != / ]; do root="\$(dirname "\$root")" up="../\$up"; done
name="\$up\${file#"\$root"/}"
name="\$(printf '%s' "\${name%.py}" | tr / .)"
if grep -q '^# other-file' "\$file"; then name="tests.test_else"; fi
awk -v name="\$name" '
  function esc(s) { gsub(/&/, "\\\\&amp;", s); gsub(/</, "\\\\&lt;", s); gsub(/>/, "\\\\&gt;", s); gsub(/"/, "\\\\&quot;", s); return s }
  function one(n, inner) { n2++; list = list "<testcase classname=\"" name class "\" name=\"" esc(n) "\" time=\"0.001\"" (inner == "" ? " />" : ">" inner "</testcase>") }
  /^# cut/ { cut = 1 }
  /^# in / { class = "." \$3 }
  /^# error/ { bad = 2; n2++; list = list "<testcase classname=\"\" name=\"" name "\" time=\"0.000\"><error message=\"collection failure\">ImportError</error></testcase>" }
  /^# (pass|fail|skip|xfail) / {
    kind = \$2; sub(/^# [a-z]+ /, "")
    if (kind == "pass") one(\$0, "")
    if (kind == "fail") { if (!bad) bad = 1; one(\$0, "<failure message=\"assert 1 &gt; 2\">text</failure>") }
    if (kind == "skip") one(\$0, "<skipped type=\"pytest.skip\" message=\"not &quot;now&quot;\">x.py:3: not now</skipped>")
    if (kind == "xfail") one(\$0, "<skipped type=\"pytest.xfail\" message=\"known\" />")
  }
  END {
    printf "<?xml version=\"1.0\" encoding=\"utf-8\"?><testsuites name=\"pytest tests\"><testsuite name=\"pytest\" errors=\"0\">%s", list
    if (!cut) printf "</testsuite></testsuites>"
    exit (n2 ? bad : 5)
  }' "\$file" > "\$out"
rc=\$?
echo 'ok 1 a line that only looks like a result'
want="\$(sed -n 's|^# exit ||p' "\$file")"
exit "\${want:-\$rc}"
SH
  cat > "$bin/python3" <<SH
#!/bin/sh
case "\$1 \$2" in
  '-c import pytest') [ ! -e "$TEST_TMP/no-pytest" ]; exit ;;
  '-m pytest') shift 2; PY_AS=python3 exec "$bin/pytest" "\$@" ;;
esac
echo "unexpected call: \$*" >&2
exit 97
SH
  chmod +x "$bin/pytest" "$bin/python3"
}

# _py_file <path> <line>...: a test file for the stand-in; "=line" is copied as it is. A
# "skip NAME" and an "xfail NAME" get the mark that writes them into the file.
_py_file() {
  local path="$TREE/$1" line; shift
  mkdir -p "$(dirname "$path")"
  for line in "$@"; do
    case "$line" in
      =*) printf '%s\n' "${line#=}" ;;
      skip\ *|xfail\ *) printf '# %s\n@pytest.mark.%s(reason="later")\ndef %s(): pass\n' "$line" "${line%% *}" "${line#* }" ;;
      *) printf '# %s\n' "$line" ;;
    esac
  done > "$path"
}

# _py_project [tier command]: a passing Python test; pytest is found on the PATH.
_py_project() {
  _py_runner
  export PATH="$TEST_TMP/py/bin:$PATH"
  # The runner gives its tests the PATH from before bats, where bats has one.
  [ -z "${BATS_SAVED_PATH:-}" ] || export BATS_SAVED_PATH="$TEST_TMP/py/bin:$BATS_SAVED_PATH"
  _py_file tests/test_sum.py 'pass test_adds' 'pass test_big[1-2]'
  _commit python
  _story '- `tests/test_sum.py`'
  _config_js "${1:-pytest}"
}

# ---------- The local test run of the QA review ----------

# _qa [extra args]: the call that the QA Tests page publishes.
_qa() {
  run bash "$RUNNER" --story-key "$KEY" --workdir "$OUT/qa" --config "$CONFIG" --context local \
    --story-file "$STORY" --code-tree "$TREE" --require-story-scope "$@"
}

_qa_evidence() { printf '%s' "$OUT/qa/execution-evidence.json"; }

# _qa_is <jq condition>: what the evidence of the QA run says.
_qa_is() {
  jq -e "$1" "$(_qa_evidence)" >/dev/null || { jq . "$(_qa_evidence)" >&2; return 1; }
}

_qa_gate() { # _qa_gate <verdict>
  printf 'report\n' > "$OUT/qa/report.md"
  run bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict "$1" \
    --sha "$HEAD_X" --repo "$TREE" --report "$OUT/qa/report.md" --execution-evidence "$(_qa_evidence)"
}

_qa_passes() {
  _qa; _exit_is 0 || return 1
  _qa_gate PASSED; _exit_is 0 || return 1
  grep -q '^| QA Tests | PASSED' "$STORY"
}

# _qa_row_refused [text]...: no PASSED from this evidence, and the row stays as it is.
_qa_row_refused() {
  local text
  cp "$STORY" "$TEST_TMP/story.before"
  _qa_gate PASSED; _exit_is 1 || return 1
  cmp "$STORY" "$TEST_TMP/story.before" || return 1
  for text in "$@"; do
    [[ "$output" == *"$text"* ]] || { printf 'missing: %s\n%s\n' "$text" "$output" >&2; return 1; }
  done
}

# _qa_refuses <text>...: exit 3, nothing ran, and the row takes no PASSED.
_qa_refuses() {
  local text said
  _qa; _exit_is 3 || return 1
  said="$output"
  [ -z "$(ls "$RAN")" ] || { echo "something ran: $(ls "$RAN")" >&2; return 1; }
  _qa_is '.skipped == true and .suites == []' || return 1
  for text in "$@"; do
    [[ "$said" == *"$text"* ]] || { printf 'missing: %s\n%s\n' "$text" "$said" >&2; return 1; }
  done
  _qa_row_refused
}
