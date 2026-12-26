#!/usr/bin/env bats
# check-tests-need-script.bats — the guard that shows test files fail, and do
# not skip, when the script they test is missing.
#
# Every case builds a temporary repository with a base and a head commit, and a
# second tree that holds the guard and the test files it brings along. The
# fixture test files are written with printf and a variable for the keyword, so
# that bats does not count their tests as tests of this file.

bats_require_minimum_version 1.5.0
load 'test_helper.bash'

setup() {
  common_setup
  SOURCE="$SCRIPTS_DIR/check-tests-need-script.sh"
  # Without the guard every test here fails; none may skip or pass by accident.
  if [ ! -f "$SOURCE" ] || [ ! -x "$SOURCE" ]; then
    echo "script under test missing or not executable: $SOURCE" >&2
    return 1
  fi
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  export HOME="$TEST_TMP/home" TMPDIR="$TEST_TMP/tmp" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TMPDIR"
  git config --global user.name "Test"
  git config --global user.email "test@example.invalid"
  git config --global commit.gpgsign false

  REPO="$TEST_TMP/repo"
  OWN="$TEST_TMP/own"
  mkdir -p "$REPO/scripts" "$REPO/tests" "$OWN/plugins/gaia/scripts" "$OWN/tests"
  cp "$SOURCE" "$OWN/plugins/gaia/scripts/"
  GUARD="$OWN/plugins/gaia/scripts/check-tests-need-script.sh"

  git -C "$REPO" init -q
  echo start > "$REPO/README"
  commit base
  BASE="$(git -C "$REPO" rev-parse HEAD)"
  printf '%s\n' '#!/bin/sh' 'echo hello' > "$REPO/scripts/tool.sh"
  chmod +x "$REPO/scripts/tool.sh"
  commit head
  HEAD_ID="$(git -C "$REPO" rev-parse HEAD)"
  PAIR="tests/tool.bats=scripts/tool.sh"
  KEYWORD="@test"
  TOOL='"$BATS_TEST_DIRNAME/../scripts/tool.sh"'
}

teardown() { common_teardown; }

commit() {
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "$1"
}

# test_file <path> <body>... — a bats file with one test per body.
test_file() {
  local file="$1" n=0 body
  shift
  printf '#!/usr/bin/env bats\n' > "$file"
  for body in "$@"; do
    n=$((n + 1))
    printf '%s "case %d" {\n  %s\n}\n' "$KEYWORD" "$n" "$body" >> "$file"
  done
}

guard() {
  run "$GUARD" --repo "$REPO" --base "$BASE" --head "$HEAD_ID" -- "$@"
  printf '%s\n' "$output"
}

@test "need-script: tests that all fail without the script pass the check" {
  test_file "$OWN/tests/tool.bats" "$TOOL" "[ \"\$($TOOL)\" = hello ]"
  guard "$PAIR"
  [ "$status" -eq 0 ]
  [ "$output" = "tests/tool.bats: with script passed; without script 2 of 2 failed" ]
}

@test "need-script: a test that skips without the script is reported" {
  test_file "$OWN/tests/tool.bats" "$TOOL" "[ -x $TOOL ] || skip 'no script'; $TOOL"
  guard "$PAIR"
  [ "$status" -eq 1 ]
  [ "$output" = "tests/tool.bats: with script passed; without script 1 of 2 failed" ]
}

@test "need-script: a test that passes by accident without the script is reported" {
  test_file "$OWN/tests/tool.bats" "$TOOL" "! grep -q eval $TOOL"
  guard "$PAIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"without script 1 of 2 failed"* ]]
}

@test "need-script: tests that fail with the script do not count" {
  test_file "$OWN/tests/tool.bats" "$TOOL" "false"
  guard "$PAIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"with script failed"* ]]
}

@test "need-script: tests that only skip with the script do not count" {
  test_file "$OWN/tests/tool.bats" "[ ! -x $TOOL ] || skip 'not now'; false"
  guard "$PAIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"with script failed; without script 1 of 1 failed"* ]]
}

@test "need-script: a file without tests does not count" {
  test_file "$OWN/tests/tool.bats"
  guard "$PAIR"
  [ "$status" -eq 1 ]
}

@test "need-script: the head commit gives the script, the guard's own tree the tests" {
  test_file "$REPO/tests/tool.bats" "true"
  commit "tests that need no script"
  HEAD_ID="$(git -C "$REPO" rev-parse HEAD)"
  echo 'exit 1' > "$REPO/scripts/tool.sh"
  test_file "$OWN/tests/tool.bats" "$TOOL"
  guard "$PAIR"
  [ "$status" -eq 0 ]
}

@test "need-script: check_pair looks at every pair and one bad pair fails the check" {
  test_file "$OWN/tests/loose.bats" "true"
  test_file "$OWN/tests/tool.bats" "$TOOL"
  guard "tests/loose.bats=scripts/tool.sh" "$PAIR"
  [ "$status" -eq 1 ]
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[0]}" == "tests/loose.bats:"*"0 of 1 failed" ]]
  [[ "${lines[1]}" == "tests/tool.bats:"*"1 of 1 failed" ]]
}

@test "need-script: a script that is not in the head commit is reported" {
  test_file "$OWN/tests/tool.bats" "$TOOL"
  guard "tests/tool.bats=scripts/gone.sh"
  [ "$status" -eq 1 ]
  [ "$output" = "scripts/gone.sh: not in the head commit" ]
}

@test "need-script: run_tests hides the caller's bats settings and project from the tests" {
  test_file "$OWN/tests/tool.bats" "$TOOL; [ -z \"\${PROJECT_ROOT:-}\${GAIA_PARALLEL_EXECUTION:-}\${BATS_OUTER_SETTING:-}\" ]"
  export PROJECT_ROOT=/elsewhere GAIA_PARALLEL_EXECUTION=1 BATS_OUTER_SETTING=1
  guard "$PAIR"
  [ "$status" -eq 0 ]
}

# outer_bats — put a stand-in for the internal directory of an outer bats first
# in PATH, instead of the real one.
outer_bats() {
  export PATH=":$PATH:"
  PATH="${PATH//":$BATS_LIBEXEC:"/:}"
  PATH="${PATH#:}"
  export BATS_LIBEXEC="$TEST_TMP/libexec"
  mkdir -p "$BATS_LIBEXEC"
  printf '%s\n' '#!/bin/sh' 'exit 1' > "$BATS_LIBEXEC/bats"
  chmod +x "$BATS_LIBEXEC/bats"
  PATH="$BATS_LIBEXEC:${PATH%:}"
}

@test "need-script: run_tests does not call the internal command of an outer bats" {
  test_file "$OWN/tests/tool.bats" "$TOOL"
  outer_bats
  guard "$PAIR"
  [ "$status" -eq 0 ]
}

@test "need-script: a run without a test plan does not count as failed tests" {
  test_file "$OWN/tests/tool.bats" "$TOOL"
  mkdir "$TEST_TMP/bin"
  printf '%s\n' '#!/bin/sh' '[ -f scripts/tool.sh ] || exit 1' 'echo 1..1' 'echo "ok 1 case"' > "$TEST_TMP/bin/bats"
  chmod +x "$TEST_TMP/bin/bats"
  PATH="$TEST_TMP/bin:$PATH" guard "$PAIR"
  [ "$status" -eq 1 ]
  [ "$output" = "tests/tool.bats: with script passed; without script 0 of 0 failed" ]
}

@test "need-script: the repository is left as it is and nothing stays in the temporary directory" {
  test_file "$OWN/tests/tool.bats" "$TOOL"
  guard "$PAIR"
  [ "$status" -eq 0 ]
  [ -z "$(git -C "$REPO" status --porcelain)" ]
  [ "$(git -C "$REPO" rev-parse HEAD)" = "$HEAD_ID" ]
  [ -z "$(ls -A "$TMPDIR" | grep '^need-script-' || true)" ]
}

@test "need-script: two runs give the same output" {
  test_file "$OWN/tests/tool.bats" "$TOOL"
  guard "$PAIR"
  first="$output"
  guard "$PAIR"
  [ "$output" = "$first" ]
}

@test "need-script: input that cannot be checked exits 2 and names the cause" {
  test_file "$OWN/tests/tool.bats" "$TOOL"
  run "$GUARD" --repo "$REPO" --head "$HEAD_ID" -- "$PAIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--base"* ]]
  run "$GUARD" --repo "$REPO" --base "$BASE" --head "$HEAD_ID"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no <test file>=<script> pair"* ]]
  run "$GUARD" --repo "$REPO" --base "$HEAD_ID" --head "$BASE" -- "$PAIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"is not an ancestor"* ]]
  run "$GUARD" --repo "$REPO" --base "$BASE" --head no-such-commit -- "$PAIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"no-such-commit"* ]]
  run "$GUARD" --unknown
  [ "$status" -eq 2 ]
  guard "tests/gone.bats=scripts/tool.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"tests/gone.bats"* ]]
}

@test "need-script: split_pair refuses paths outside the tree" {
  for bad in "tests/tool.bats" "=scripts/tool.sh" "tests/tool.bats=" "/etc/a=scripts/tool.sh" "tests/tool.bats=../tool.sh" "tests/../../a=scripts/tool.sh"; do
    guard "$bad"
    [ "$status" -eq 2 ]
    [[ "$output" == *"not a pair of paths"* ]]
  done
}
