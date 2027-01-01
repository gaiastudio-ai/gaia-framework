#!/usr/bin/env bats
# flakiness-analyzer.bats — unit tests for plugins/gaia/scripts/review-common/flakiness-analyzer.sh (E67-S1)
# Covers AC2, AC6, AC7 and TC-RSV2-TESTREVIEW-2.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/review-common/flakiness-analyzer.sh"

  # A project folder of its own, so that no configuration of the host is read.
  export PROJECT_ROOT="$TEST_TMP" CLAUDE_PROJECT_ROOT="$TEST_TMP" GAIA_NO_PROJECT_WALKUP=1
  unset GAIA_COMPLIANCE_REGIMES GAIA_RESOLVE_CONFIG GAIA_SHARED_CONFIG GAIA_LOCAL_CONFIG CLAUDE_SKILL_DIR
  cd "$TEST_TMP"
}
teardown() { cd "$BATS_TEST_DIRNAME"; common_teardown; }

assert_json_check_status() {
  printf '%s\n' "$1" | grep -F "\"status\":\"$2\"" >/dev/null
}
assert_json_finding_rule() {
  printf '%s\n' "$1" | grep -F "\"rule\":\"$2\"" >/dev/null
}
assert_json_finding_category() {
  printf '%s\n' "$1" | grep -F "\"category\":\"$2\"" >/dev/null
}

@test ".1: retry-heuristic detected (.retry / retries:)" {
  local f="$TEST_TMP/r.test.ts"
  printf 'it("flaky", { retries: 3 }, () => { expect(1).toBe(1); });\n' > "$f"
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_json_check_status "$output" "failed"
  assert_json_finding_rule "$output" "retry-heuristic"
  assert_json_finding_category "$output" "flakiness"
}

@test ".2: time-dependent assertion detected" {
  local f="$TEST_TMP/t.test.ts"
  printf 'it("times", () => {\n  const start = Date.now();\n  doWork();\n  expect(Date.now() - start).toBeLessThan(100);\n});\n' > "$f"
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_json_check_status "$output" "failed"
  assert_json_finding_rule "$output" "time-dependent-assertion"
}

@test ".3: shared-state mutation in beforeAll without teardown" {
  local f="$TEST_TMP/s.test.ts"
  cat > "$f" <<'EOF'
let userStore = [];
beforeAll(() => {
  userStore.push({ id: 1 });
});
it("uses store", () => {
  expect(userStore.length).toBe(1);
});
EOF
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_json_check_status "$output" "failed"
  assert_json_finding_rule "$output" "shared-state-mutation"
}

@test ".4: clean test file produces empty findings + status passed" {
  local f="$TEST_TMP/clean.test.ts"
  printf 'it("clean", () => { expect(1).toBe(1); });\n' > "$f"
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_json_check_status "$output" "passed"
  printf '%s\n' "$output" | grep -F '"findings":[]' >/dev/null
}

@test ".5: pytest @pytest.mark.flaky detected" {
  local f="$TEST_TMP/test_p.py"
  printf 'import pytest\n@pytest.mark.flaky\ndef test_a():\n    assert True\n' > "$f"
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_json_finding_rule "$output" "retry-heuristic"
}

@test ".6: JUnit @RepeatedTest detected" {
  local f="$TEST_TMP/MyTest.java"
  printf '@RepeatedTest(5)\nvoid foo() {}\n' > "$f"
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_json_finding_rule "$output" "retry-heuristic"
}

@test ".7: time-API not flagged when far from any assertion" {
  local f="$TEST_TMP/notime.test.ts"
  cat > "$f" <<'EOF'
const start = Date.now();
function helper() { return Date.now(); }
// many lines later...
function unrelated() {
  return 1;
}
function other() {
  return 2;
}
function more() {
  return 3;
}
function evenMore() {
  return 4;
}
it("clean", () => { expect(1).toBe(1); });
EOF
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  # No time-dependent-assertion finding
  ! printf '%s\n' "$output" | grep -F '"rule":"time-dependent-assertion"' >/dev/null
}

@test ".8: script uses set -euo pipefail and LC_ALL=C" {
  grep -Fq "set -euo pipefail" "$SCRIPT"
  grep -Fq "LC_ALL=C" "$SCRIPT"
}

@test ".9: script does not invoke jq as a runtime command" {
  ! grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -E '(^|[[:space:]\|;])jq([[:space:]]|$)' >/dev/null
}

@test ".10: --help exits 0" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
}

@test ".11: unknown flag exits 1" {
  run "$SCRIPT" --bogus
  [ "$status" -eq 1 ]
}

# --- awk stand-ins ---

# Put an awk of our own first on the PATH.
install_awk() {
  mkdir -p "$TEST_TMP/bin"
  printf '#!/bin/sh\n%s\n' "$1" > "$TEST_TMP/bin/awk"
  chmod +x "$TEST_TMP/bin/awk"
  PATH="$TEST_TMP/bin:$PATH"
}

# mawk is the default awk of Debian and Ubuntu. macOS has its own system awk,
# and the tests run with that one there. On Linux a missing mawk is a failure.
use_mawk() {
  [ "$(uname -s)" != Darwin ] || return 0
  local mawk
  mawk="$(command -v mawk)" || { echo "mawk is not installed"; return 1; }
  install_awk "exec '$mawk' \"\$@\""
}

# An awk that fails for each program with <text> in its arguments.
break_awk_for() {
  local real
  real="$(command -v awk)"
  install_awk "for a in \"\$@\"; do case \"\$a\" in *'$1'*) echo 'awk: cannot run' >&2; exit 3;; esac; done
exec '$real' \"\$@\""
}

# One whole JSON document, whatever else is wrong.
assert_one_check() {
  printf '%s\n' "$1" | jq -e -s 'length == 1 and (.[0].name | type) == "string"' >/dev/null
}
reason() { printf '%s\n' "$1" | jq -r '.error_reason // ""'; }
rules() { printf '%s\n' "$1" | jq -r '[.findings[].rule] | join(" ")'; }

scan() { run bash -c '"$@" 2>/dev/null' _ "$SCRIPT" "$@"; echo "exit=$status $output"; }

setup_write() {
  printf '%s\n' 'let userStore = [];' 'beforeAll(() => {' '  userStore.push({ id: 1 });' '});' > s.test.ts
}

@test "awk: a write in beforeAll is found with mawk" {
  use_mawk
  setup_write
  scan s.test.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | [.line, .rule, .message]]')" \
    = '[[3,"shared-state-mutation","setup block writes to userStore without reset in teardown"]]' ]
}

@test "awk: the end of a block is found at up to four blanks" {
  use_mawk
  local end
  # The write behind the block belongs to no setup; the reset counts.
  for end in '}' '})' '    })' '  }  '; do
    printf '%s\n' 'beforeEach(() => {' '  one = 1;' "$end" '  two = 2;' > s.test.ts
    scan s.test.ts
    [ "$(printf '%s\n' "$output" | jq -c '[.findings[].line]')" = '[2]' ]
  done
  printf '%s\n' 'beforeEach(() => {' '  one = 1;' '     })' '  two = 2;' > s.test.ts
  scan s.test.ts
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[].line]')" = '[2,4]' ]
  printf '%s\n' 'beforeEach(() => {' '  one = 1;' '})' 'afterEach(() => {' '  one = 0;' '})' > s.test.ts
  scan s.test.ts
  assert_json_check_status "$output" passed
}

@test "fail closed: an awk that fails or prints nothing gives an errored check that names the rules" {
  setup_write
  local how rule
  for how in 'exit 2' 'exit 0'; do
    ( install_awk "$how"
      scan s.test.ts
      [ "$status" -eq 2 ]
      assert_one_check "$output"
      assert_json_check_status "$output" errored
      for rule in retry-heuristic time-dependent-assertion shared-state-mutation; do
        [[ "$(reason "$output")" == *"$rule"* ]] || { echo "not named: $rule"; exit 1; }
      done )
  done
}

@test "fail closed: one broken rule is named and the findings of the others stay" {
  local rule want
  for rule in retry-heuristic time-dependent-assertion shared-state-mutation; do
    ( break_awk_for "$rule"
      printf '%s\n' 'it("x", { retries: 3 })' 'sleep(1); expect(1)' > s.test.ts
      scan s.test.ts
      [ "$status" -eq 2 ]
      assert_one_check "$output"
      assert_json_check_status "$output" errored
      [[ "$(reason "$output")" == *"$rule"* ]] || { echo "not named: $rule"; exit 1; }
      case "$rule" in retry-heuristic) want=time-dependent-assertion ;; *) want=retry-heuristic ;; esac
      [[ " $(rules "$output") " == *" $want "* ]] || { echo "lost: $want"; exit 1; } )
  done
}

@test "fail closed: a test file that cannot be read gives an errored check" {
  [ "$(id -u)" -ne 0 ] || skip "root can read every file"  # lint-pack:allow skip-in-red-test — file modes do not stop root
  setup_write
  chmod 000 s.test.ts
  scan s.test.ts
  [ "$status" -eq 2 ]
  assert_json_check_status "$output" errored
  [[ "$(reason "$output")" == *"s.test.ts"* ]]
}
