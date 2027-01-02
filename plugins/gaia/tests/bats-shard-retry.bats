#!/usr/bin/env bats
# bats-shard-retry.bats — tests for the shard-level retry logic in
# .github/scripts/bats-shard-retry.sh.
#
# Tests use mock bats scripts instead of real nested bats invocations
# to avoid env-var conflicts between the outer and inner bats runtimes.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  RETRY_SCRIPT="$REPO_ROOT/.github/scripts/bats-shard-retry.sh"
  SUMMARY_FILE="$TEST_TMP/summary.md"
  : > "$SUMMARY_FILE"

  # Create a mock bats directory. The retry script calls `bats` as a command;
  # we prepend a mock to PATH so the inner invocation uses our stub.
  mkdir -p "$TEST_TMP/mockbin"
}
teardown() { common_teardown; }

# _mock_bats_pass — creates a mock bats that always exits 0
_mock_bats_pass() {
  cat > "$TEST_TMP/mockbin/bats" <<'MOCK'
#!/usr/bin/env bash
# Mock bats: print TAP and exit 0
count=0
for f in "$@"; do
  case "$f" in *.bats) count=$((count + 1)) ;; esac
done
echo "1..$count"
i=0
for f in "$@"; do
  case "$f" in
    *.bats) i=$((i + 1)); echo "ok $i $(basename "$f")" ;;
  esac
done
exit 0
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

# _mock_bats_fail — creates a mock bats that fails on first call, passes on second.
# Writes JUnit XML on the first call so the retry script can identify which
# file failed.
_mock_bats_fail_then_pass() {
  local marker="$TEST_TMP/bats-call-marker"
  cat > "$TEST_TMP/mockbin/bats" <<MOCK
#!/usr/bin/env bash
for _a in "\$@"; do [ "\$_a" != --count ] || { echo 1; exit 0; }; done
# Find the output dir from -o / --output flag
_odir=""
_prev=""
for _a in "\$@"; do
  if [ "\$_prev" = "-o" ] || [ "\$_prev" = "--output" ]; then
    _odir="\$_a"; break
  fi
  _prev="\$_a"
done
if [ ! -f "$marker" ]; then
  touch "$marker"
  # Write JUnit XML so the retry script can identify failed files.
  if [ -n "\$_odir" ]; then
    mkdir -p "\$_odir"
    # Identify the .bats file(s) passed as arguments.
    for _f in "\$@"; do
      case "\$_f" in *.bats)
        cat > "\$_odir/report.xml" <<JXML
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="\$(basename "\$_f")" tests="1" failures="1" errors="0">
    <testcase name="flaky test">
      <failure>Expected true, got false</failure>
    </testcase>
  </testsuite>
</testsuites>
JXML
        break
        ;;
      esac
    done
  fi
  echo "1..1"
  echo "not ok 1 flaky test"
  exit 1
fi
[ -z "\$_odir" ] || printf '<testsuites><testsuite name="flaky.bats" tests="1" failures="0" errors="0"></testsuite></testsuites>' > "\$_odir/report.xml"
echo "1..1"
echo "ok 1 flaky test"
exit 0
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

# _mock_bats_always_fail — creates a mock bats that always fails. Writes
# JUnit XML so the retry script can identify failed files.
_mock_bats_always_fail() {
  cat > "$TEST_TMP/mockbin/bats" <<'MOCK'
#!/usr/bin/env bash
for _a in "$@"; do [ "$_a" != --count ] || { echo 1; exit 0; }; done
# Find the output dir from -o / --output flag
_odir=""
_prev=""
for _a in "$@"; do
  if [ "$_prev" = "-o" ] || [ "$_prev" = "--output" ]; then
    _odir="$_a"; break
  fi
  _prev="$_a"
done
if [ -n "$_odir" ]; then
  mkdir -p "$_odir"
  for _f in "$@"; do
    case "$_f" in *.bats)
      cat > "$_odir/report.xml" <<JXML
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="$(basename "$_f")" tests="1" failures="1" errors="0">
    <testcase name="always fails">
      <failure>always fails</failure>
    </testcase>
  </testsuite>
</testsuites>
JXML
      break
      ;;
    esac
  done
fi
echo "1..1"
echo "not ok 1 always fails"
exit 1
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

# _mock_bats_signal — creates a mock bats that exits with a signal code
_mock_bats_signal() {
  local code="${1:-130}"
  cat > "$TEST_TMP/mockbin/bats" <<MOCK
#!/usr/bin/env bash
exit $code
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

@test "retry script exists and is executable" {
  [ -f "$RETRY_SCRIPT" ]
  [ -x "$RETRY_SCRIPT" ]
}

@test "pass-on-retry: test fails first then passes on retry" {
  _mock_bats_fail_then_pass
  local jdir="$TEST_TMP/junit-retry"
  mkdir -p "$jdir"
  cat > "$TEST_TMP/flaky.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" bash "$RETRY_SCRIPT" \
    --summary-file "$SUMMARY_FILE" --junit-dir "$jdir" \
    -- --output "$jdir" "$TEST_TMP/flaky.bats"
  [ "$status" -eq 0 ]
  grep -qi "retry" "$SUMMARY_FILE"
}

@test "fail-twice: test fails on both attempts" {
  _mock_bats_always_fail
  local jdir="$TEST_TMP/junit-fail-twice"
  mkdir -p "$jdir"
  cat > "$TEST_TMP/always-fail.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" bash "$RETRY_SCRIPT" \
    --summary-file "$SUMMARY_FILE" --junit-dir "$jdir" \
    -- --output "$jdir" "$TEST_TMP/always-fail.bats"
  [ "$status" -ne 0 ]
  grep -qi "retry" "$SUMMARY_FILE"
}

@test "nothing-failed: all tests pass on first attempt" {
  _mock_bats_pass
  cat > "$TEST_TMP/passing.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" bash "$RETRY_SCRIPT" \
    --summary-file "$SUMMARY_FILE" -- "$TEST_TMP/passing.bats"
  [ "$status" -eq 0 ]
  ! grep -qi "retrying" "$SUMMARY_FILE"
}

@test "signal-kill exit codes are never retried" {
  _mock_bats_signal 130
  cat > "$TEST_TMP/signal.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" bash "$RETRY_SCRIPT" \
    --summary-file "$SUMMARY_FILE" -- "$TEST_TMP/signal.bats"
  [ "$status" -eq 130 ]
  ! grep -qi "retrying" "$SUMMARY_FILE"
}

# --- JUnit-directed retry: only the failed file is retried ---

# _mock_bats_junit_one_fail — writes JUnit XML reporting flaky.bats as failed,
# then exits non-zero on first call and 0 on second.
_mock_bats_junit_one_fail() {
  local marker="$TEST_TMP/bats-junit-marker"
  cat > "$TEST_TMP/mockbin/bats" <<MOCK
#!/usr/bin/env bash
for _a in "\$@"; do [ "\$_a" != --count ] || { echo 1; exit 0; }; done
# Find the output dir from -o / --output flag
junit_dir=""
prev=""
for arg in "\$@"; do
  if [ "\$prev" = "-o" ] || [ "\$prev" = "--output" ]; then
    junit_dir="\$arg"; break
  fi
  prev="\$arg"
done
if [ ! -f "$marker" ]; then
  touch "$marker"
  # First call: write JUnit XML marking flaky.bats as failed
  if [ -n "\$junit_dir" ]; then
    mkdir -p "\$junit_dir"
    cat > "\$junit_dir/report.xml" <<'JXML'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="pass.bats" tests="1" failures="0" errors="0">
    <testcase name="always passes" />
  </testsuite>
  <testsuite name="flaky.bats" tests="1" failures="1" errors="0">
    <testcase name="flaky test">
      <failure>Expected true, got false</failure>
    </testcase>
  </testsuite>
</testsuites>
JXML
  fi
  exit 1
fi
# Second call (retry): pass
printf '<testsuites><testsuite name="flaky.bats" tests="1" failures="0" errors="0"></testsuite></testsuites>' > "\$junit_dir/report.xml"
exit 0
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

# _mock_bats_fail_no_junit — fails without writing any JUnit output.
_mock_bats_fail_no_junit() {
  cat > "$TEST_TMP/mockbin/bats" <<'MOCK'
#!/usr/bin/env bash
echo "1..1"
echo "not ok 1 some failure"
exit 1
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

@test "junit-directed retry: only the failed file is retried, not the passing file" {
  _mock_bats_junit_one_fail
  local jdir="$TEST_TMP/junit-out"
  mkdir -p "$jdir"
  cat > "$TEST_TMP/pass.bats" <<'EOF'
placeholder
EOF
  cat > "$TEST_TMP/flaky.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" bash "$RETRY_SCRIPT" \
    --summary-file "$SUMMARY_FILE" --junit-dir "$jdir" \
    -- --output "$jdir" "$TEST_TMP/pass.bats" "$TEST_TMP/flaky.bats"
  [ "$status" -eq 0 ]
  # The summary should mention retrying 1 file (flaky.bats), not 2
  grep -q 'Retrying 1 failed file' "$SUMMARY_FILE"
  grep -q 'flaky.bats' "$SUMMARY_FILE"
  ! grep -q 'pass.bats' "$SUMMARY_FILE"
}

@test "no-report fallback: no retry attempted, original status returned" {
  _mock_bats_fail_no_junit
  cat > "$TEST_TMP/some.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" bash "$RETRY_SCRIPT" \
    --summary-file "$SUMMARY_FILE" \
    -- "$TEST_TMP/some.bats"
  [ "$status" -eq 1 ]
  # The script must NOT have retried — no "Retrying" in the summary
  ! grep -qi 'retrying' "$SUMMARY_FILE"
  # It should have logged the skip
  grep -q 'retry skipped' "$SUMMARY_FILE" || [[ "$output" == *"skipping retry"* ]]
}

# --- Promotion-path tests (BATS_RETRY_SCRIPT wiring in run-with-coverage.sh) ---

@test "BATS_RETRY_SCRIPT: run-with-coverage.sh uses the retry script when set" {
  # Verify that run-with-coverage.sh references BATS_RETRY_SCRIPT and
  # conditionally calls it instead of bare bats.
  local rwc="$REPO_ROOT/plugins/gaia/tests/run-with-coverage.sh"
  [ -f "$rwc" ]
  grep -q 'BATS_RETRY_SCRIPT' "$rwc"
  grep -q 'bats-shard-retry' "$rwc"
}

@test "promotion per-file retry: fail-then-pass via BATS_RETRY_SCRIPT" {
  _mock_bats_fail_then_pass
  : > "$SUMMARY_FILE"
  local jdir="$TEST_TMP/junit-promo-flaky"
  mkdir -p "$jdir"
  cat > "$TEST_TMP/flaky.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" \
    GITHUB_STEP_SUMMARY="$SUMMARY_FILE" \
    bash "$RETRY_SCRIPT" --junit-dir "$jdir" \
    -- --output "$jdir" "$TEST_TMP/flaky.bats"
  [ "$status" -eq 0 ]
  grep -qi "retry" "$SUMMARY_FILE"
}

@test "promotion per-file retry: fail-twice via BATS_RETRY_SCRIPT" {
  _mock_bats_always_fail
  : > "$SUMMARY_FILE"
  local jdir="$TEST_TMP/junit-promo-fail"
  mkdir -p "$jdir"
  cat > "$TEST_TMP/always-fail.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" \
    GITHUB_STEP_SUMMARY="$SUMMARY_FILE" \
    bash "$RETRY_SCRIPT" --junit-dir "$jdir" \
    -- --output "$jdir" "$TEST_TMP/always-fail.bats"
  [ "$status" -ne 0 ]
  grep -qi "retry" "$SUMMARY_FILE"
}

@test "promotion per-file retry: none-fail via BATS_RETRY_SCRIPT" {
  _mock_bats_pass
  : > "$SUMMARY_FILE"
  cat > "$TEST_TMP/passing.bats" <<'EOF'
placeholder
EOF

  run env PATH="$TEST_TMP/mockbin:$PATH" \
    GITHUB_STEP_SUMMARY="$SUMMARY_FILE" \
    bash "$RETRY_SCRIPT" -- "$TEST_TMP/passing.bats"
  [ "$status" -eq 0 ]
  ! grep -qi "retrying" "$SUMMARY_FILE"
}

# --- Integration: real run-with-coverage.sh -> bats-shard-retry.sh hand-off ---
# These tests run the real scripts against a temp dir with real .bats files.
# They must run outside the outer bats env to avoid BATS_* var leaks, so each
# test builds a standalone driver script and invokes it via env -u.

_build_integration_driver() {
  # Args: $1=driver path, $2=tests dir, $3=summary path, $4=scripts dir
  # Strips BATS test-state vars but preserves BATS_ROOT (installation path)
  # so the nested bats can find its own libraries.
  local covdir
  covdir="$(mktemp -d)"
  cat > "$1" <<DRIVER
#!/usr/bin/env bash
set -euo pipefail
# Strip BATS test-state vars but keep installation vars.
while IFS='=' read -r name _; do
  case "\$name" in
    BATS_ROOT|BATS_LIB_PATH|BATS_LIBDIR) ;;
    BATS_*) unset "\$name" ;;
  esac
done < <(env)
export BATS_RETRY_SCRIPT="$4/bats-shard-retry.sh"
export TESTS_DIR_OVERRIDE="$2"
export SCRIPTS_DIR_OVERRIDE="$2"
export COVERAGE_DIR="$covdir"
export GITHUB_STEP_SUMMARY="$3"
export LC_ALL=C
exec bash "$REPO_ROOT/plugins/gaia/tests/run-with-coverage.sh"
DRIVER
  chmod +x "$1"
}

@test "integration: run-with-coverage.sh + retry script passes with flaky file" {
  # Skip on CI: nested bats inside bats leaks env vars (BATS_ROOT, BATS_LIBDIR)
  # that break the inner bats installation lookup. The mocked tests above cover
  # the retry logic; this integration test runs locally only.
  [ "${CI:-}" = "true" ] && skip "nested-bats integration unreliable on CI runners"
  # Build a temp tests dir with one passing file and one flaky file.
  local tdir="$TEST_TMP/integration-pass"
  mkdir -p "$tdir"
  # Fixture test lines are built from a split token: a literal test keyword
  # at line start would be counted by this file's own bats preprocessor.
  local kw='@''test'
  printf '#!/usr/bin/env bats\n%s "always passes" { true; }\n' "$kw" > "$tdir/pass.bats"
  local marker="$TEST_TMP/flaky-marker"
  printf '#!/usr/bin/env bats\n%s "flaky" {\n  if [ ! -f "%s" ]; then\n    touch "%s"\n    false\n  fi\n  true\n}\n' \
    "$kw" "$marker" "$marker" > "$tdir/flaky.bats"
  # Dummy script dir so the coverage check (step 3) finds no scripts and
  # doesn't fail on an unrelated public-function assertion.
  mkdir -p "$tdir/scripts_stub"
  local summary="$TEST_TMP/integration-summary.md"
  : > "$summary"
  local driver="$TEST_TMP/integration-driver.sh"
  _build_integration_driver "$driver" "$tdir" "$summary" \
    "$REPO_ROOT/.github/scripts"

  run "$driver"
  echo "status=$status"
  echo "output=$output"
  [ "$status" -eq 0 ]
  # The flaky file should have been retried
  grep -qi "retrying.*flaky" "$summary" || grep -qi "flaky.bats" "$summary"
}

@test "integration: run-with-coverage.sh + retry script fails on double failure" {
  [ "${CI:-}" = "true" ] && skip "nested-bats integration unreliable on CI runners"
  local tdir="$TEST_TMP/integration-fail"
  mkdir -p "$tdir"
  local kw='@''test'
  printf '#!/usr/bin/env bats\n%s "always passes" { true; }\n' "$kw" > "$tdir/pass.bats"
  printf '#!/usr/bin/env bats\n%s "always fails" { false; }\n' "$kw" > "$tdir/always-fail.bats"
  mkdir -p "$tdir/scripts_stub"
  local summary="$TEST_TMP/integration-fail-summary.md"
  : > "$summary"
  local driver="$TEST_TMP/integration-fail-driver.sh"
  _build_integration_driver "$driver" "$tdir" "$summary" \
    "$REPO_ROOT/.github/scripts"

  run "$driver"
  [ "$status" -ne 0 ]
  # The always-fail file should have been retried and still failed
  grep -qi "retry" "$summary"
}

# --- The shard step of the workflow, run with a stand-in for bats ---
# These tests take the shell code of the step out of the workflow and run it in
# a small repository, so they prove what the job does and not how it is written.

_shard_repo() {
  # Args: "file<TAB>time" lines of both tables, all files in shard 1.
  FAKE="$TEST_TMP/repo"
  mkdir -p "$FAKE/.github/scripts" "$FAKE/plugins/gaia/tests"
  cp "$REPO_ROOT"/.github/scripts/*.sh "$REPO_ROOT/.github/scripts/checkout-watch.py" "$FAKE/.github/scripts/"
  cp "$REPO_ROOT/.github/checkout-watch-allow.tsv" "$FAKE/.github/"
  local row
  printf '#file\twall_seconds\n' > "$FAKE/.github/bats-file-timing.tsv"
  printf '# shard\tfile\twall_seconds\n' > "$FAKE/.github/bats-shard-assignments.tsv"
  for row in "$@"; do
    : > "$FAKE/plugins/gaia/tests/${row%%	*}"
    printf '%s\n' "$row" >> "$FAKE/.github/bats-file-timing.tsv"
    printf '1\t%s\n' "$row" >> "$FAKE/.github/bats-shard-assignments.tsv"
  done
  PER_FILE="$FAKE/profiling/shard-1-per-file-timing.tsv"
}

_shard_mock() {
  # Args: "file seconds failures": how long the file takes, in how many runs it
  # fails. Like bats, the stand-in replaces the report in its output folder.
  printf '%s\n' "$@" > "$TEST_TMP/plan"
  cat > "$TEST_TMP/mockbin/bats" <<MOCK
#!/usr/bin/env bash
TMP="$TEST_TMP"
MOCK
  cat >> "$TEST_TMP/mockbin/bats" <<'MOCK'
dir="" prev="" rc=0 body=""
[ "$1" != --count ] || { echo 3; exit 0; }
for a in "$@"; do
  case "$prev" in -o|--output) dir="$a" ;; esac
  prev="$a"
  case "$a" in *.bats) ;; *) continue ;; esac
  name="$(basename "$a")"
  echo "$name" >> "$TMP/started"
  runs="$(grep -cx "$name" "$TMP/started")"
  secs=1 bad=0
  while read -r f s n; do
    if [ "$f" = "$name" ]; then secs="$s"; [ "$runs" -gt "$n" ] || bad=1; fi
  done < "$TMP/plan"
  # A repeated file is quick, so a mix-up of the two reports is visible.
  [ "$runs" -eq 1 ] || secs=1
  [ "$bad" -eq 0 ] || rc=1
  body="$body<testsuite name=\"$name\" tests=\"3\" failures=\"$bad\" errors=\"0\" time=\"$secs\"></testsuite>"
done
[ -d "$dir" ] || exit 2
printf '<?xml version="1.0"?>\n<testsuites>%s</testsuites>\n' "$body" > "$dir/report.xml"
exit "$rc"
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

_shard_run() {
  # Run the step as the runner does; the summary lands in $SUMMARY_FILE.
  command -v yq > /dev/null
  yq '.jobs.bats-shard.steps[] | select(.name == "Run shard*") | .run' \
    "$REPO_ROOT/.github/workflows/plugin-ci.yml" \
    | sed 's/\${{ matrix.shard }}/1/g' > "$TEST_TMP/step.sh"
  grep -q 'bats-shard-retry.sh' "$TEST_TMP/step.sh"
  chmod +x "$FAKE"/.github/scripts/*.sh
  run env PATH="$TEST_TMP/mockbin:$PATH" BATS_JOBS=2 \
    GITHUB_STEP_SUMMARY="$SUMMARY_FILE" bash -c 'cd "$1" && bash -e "$2"' _ "$FAKE" "$TEST_TMP/step.sh"
}

# _mock_with_error [always]: a stand-in whose first run leaves a report with two
# failed files; the second run passes, or fails too.
_mock_with_error() {
  cat > "$TEST_TMP/mockbin/bats" <<MOCK
#!/usr/bin/env bash
TMP="$TEST_TMP"
ALWAYS="${1:-}"
MOCK
  cat >> "$TEST_TMP/mockbin/bats" <<'MOCK'
prev=""; for a in "$@"; do [ "$prev" != -o ] || dir="$a"; prev="$a"; done
if [ "$1" = --count ]; then case "$prev" in *shaky.bats) echo 3 ;; *) echo 1 ;; esac; exit 0; fi
echo run >> "$TMP/runs"
if [ "$(wc -l < "$TMP/runs")" -eq 1 ]; then cp "$TMP/first.xml" "$dir/report.xml"; exit 1; fi
echo '<testsuites><testsuite name="shaky.bats" tests="3" failures="0"/><testsuite name="second.bats" tests="1" failures="0"/></testsuites>' > "$dir/report.xml"
[ -z "$ALWAYS" ] || exit 1
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
  mkdir -p "$TEST_TMP/junit"
  cat > "$TEST_TMP/first.xml" <<'XML'
<testsuites>
<testsuite name="good.bats" tests="1" failures="0" errors="0"><testcase name="fine"/></testsuite>
<testsuite name="shaky.bats" tests="3" failures="2" errors="0">
<testcase name="green one"/>
<testcase name="two: 100% &quot;sure&quot;"><failure type="failure">(in test file shaky.bats, line 7)
  `run_it&apos; failed

bash: /repo/tool.sh: No such file or directory
::error::made up</failure></testcase>
<testcase name="later one"><failure type="failure">other</failure></testcase>
</testsuite>
<testsuite name="second.bats" tests="1" failures="1" errors="0"></testsuite>
</testsuites>
XML
}

_repeat_run() {
  run --separate-stderr env PATH="$TEST_TMP/mockbin:$PATH" "$RETRY_SCRIPT" --summary-file "$SUMMARY_FILE" -- \
    -o "$TEST_TMP/junit" a/good.bats a/shaky.bats a/second.bats
}

@test "a file that passes only in the second run is a warning with its first error" {
  _mock_with_error
  _repeat_run
  [ "$status" -eq 0 ]
  local found; found="$(grep '^::warning ' <<< "$output")"
  [ "$(wc -l <<< "$found")" -eq 2 ]
  local first="${found%%$'\n'*}"
  [[ "$first" == "::warning title=Repeated test file shaky.bats::shaky.bats failed in the first run and passed in the second."* ]] || { echo "$first"; false; }
  [[ "$first" == *'First failed test: two: 100%25 "sure"%0A'* ]] || { echo "$first"; false; }
  [[ "$first" == *'%0Abash: /repo/tool.sh: No such file or directory%0A'* ]] || { echo "$first"; false; }
  [[ "$first" != *"later one"* ]]
  [[ "$found" == *"second.bats failed in the first run and passed in the second. The report names no failed test."* ]] || { echo "$found"; false; }
  # Text of a test cannot give the runner an order of its own.
  ! grep -q '^::error' <<< "$output" || false
}

@test "no warning for a file that fails twice, and none without a failed file" {
  _mock_with_error always
  _repeat_run
  [ "$status" -eq 1 ]
  [[ "$output" != *::warning* ]]
  _mock_bats_pass
  _repeat_run
  [ "$status" -eq 0 ]
  [[ "$output" != *::warning* ]]
}

# --- A test file that broke off ---
# The reports below have the form that bats 1.10 writes. A test whose process was
# killed stands there like a passed one; only the number in tests="" is smaller.

# _mock_broken <first report> [second report]: every file plans three tests, or
# what $TEST_TMP/plan-<file> says; the first run is red, the second green.
_mock_broken() {
  mkdir -p "$TEST_TMP/junit"
  printf '<testsuites>%s</testsuites>\n' "$1" > "$TEST_TMP/first.xml"
  printf '<testsuites>%s</testsuites>\n' "${2:-$SHAKY_GREEN}" > "$TEST_TMP/second.xml"
  cat > "$TEST_TMP/mockbin/bats" <<MOCK
#!/usr/bin/env bash
TMP="$TEST_TMP"
MOCK
  cat >> "$TEST_TMP/mockbin/bats" <<'MOCK'
prev=""; for a in "$@"; do [ "$prev" != -o ] || dir="$a"; prev="$a"; done
case " $* " in
  *" --count "*)
    printf '%s\n' "$*" >> "$TMP/counted"
    if [ -f "$TMP/plan-${prev##*/}" ]; then cat "$TMP/plan-${prev##*/}"; else echo 3; fi
    exit 0 ;;
esac
echo run >> "$TMP/runs"
if [ "$(wc -l < "$TMP/runs")" -eq 1 ]; then cp "$TMP/first.xml" "$dir/report.xml"; exit 1; fi
cp "$TMP/second.xml" "$dir/report.xml"
MOCK
  chmod +x "$TEST_TMP/mockbin/bats"
}

SHAKY_RED='<testsuite name="shaky.bats" tests="3" failures="1" errors="0"><testcase name="one"/><testcase name="two"><failure type="failure">no</failure></testcase><testcase name="three"/></testsuite>'
SHAKY_GREEN='<testsuite name="shaky.bats" tests="3" failures="0" errors="0"></testsuite>'
GOOD='<testsuite name="good.bats" tests="3" failures="0" errors="0"></testsuite>'
# The second of three tests was killed together with its file.
GOOD_BROKEN='<testsuite name="good.bats" tests="1" failures="0" errors="0"><testcase name="one"/><testcase name="two"/></testsuite>'

_broken_run() {
  run --separate-stderr env PATH="$TEST_TMP/mockbin:$PATH" "$RETRY_SCRIPT" --summary-file "$SUMMARY_FILE" -- \
    --filter-tags '!slow' -o "$TEST_TMP/junit" a/good.bats a/shaky.bats
}

@test "a file that broke off fails the shard, although another file is green in the second run" {
  _mock_broken "$GOOD_BROKEN$SHAKY_RED"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [ "$(grep -c '^::error ' <<< "$output")" -eq 1 ]
  [[ "$output" == *"::error title=Test file broke off good.bats::good.bats broke off: 1 of 3 tests ended"* ]] || { echo "$output"; false; }
  grep -qF 'good.bats broke off' "$SUMMARY_FILE"
  # The other file is repeated and shown as before.
  [ "$(wc -l < "$TEST_TMP/runs")" -eq 2 ]
  grep -qF '::warning title=Repeated test file shaky.bats::' <<< "$output"
}

@test "a file that broke off alone is named, and the report is not called missing" {
  _mock_broken "$GOOD_BROKEN$SHAKY_GREEN"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [ "$(wc -l < "$TEST_TMP/runs")" -eq 1 ]
  [[ "$output" == *"good.bats broke off: 1 of 3 tests ended"* ]] || { echo "$output"; false; }
  [[ "$stderr" == *"names no failed file"* ]] || { echo "$stderr"; false; }
}

@test "a planned file without a result fails the shard, although another file is green in the second run" {
  _mock_broken "$SHAKY_RED"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"good.bats broke off: 0 of 3 tests ended"* ]] || { echo "$output"; false; }
}

@test "a file that broke off after a failed test fails the shard, although it is green in the second run" {
  _mock_broken "$GOOD${SHAKY_RED/3/2}"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"shaky.bats broke off: 2 of 3 tests ended"* ]] || { echo "$output"; false; }
}

@test "a failed teardown_file does not stand in for a test that never ended" {
  # bats counts the failed teardown_file as one more result of the file.
  local td='<testcase name="three"><failure type="failure">(from function `teardown_file&#39; in test file a/shaky.bats, line 1)</failure></testcase></testsuite>'
  _mock_broken "$GOOD<testsuite name=\"shaky.bats\" tests=\"3\" failures=\"1\" errors=\"0\"><testcase name=\"one\"/>$td"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"shaky.bats broke off: 2 of 3 tests ended"* ]] || { echo "$output"; false; }
  # All three tests ended and teardown_file failed: repeated as before.
  rm "$TEST_TMP/runs"
  _mock_broken "$GOOD<testsuite name=\"shaky.bats\" tests=\"4\" failures=\"1\" errors=\"0\"><testcase name=\"one\"/>$td"
  _broken_run
  [ "$status" -eq 0 ] || { echo "exit $status"; echo "$output"; false; }
}

@test "a file whose setup_file failed is repeated as before and is not called broken off" {
  _mock_broken "$GOOD<testsuite name=\"shaky.bats\" tests=\"1\" failures=\"1\" errors=\"0\"><testcase name=\"\"><failure type=\"failure\">no</failure></testcase></testsuite>"
  _broken_run
  [ "$status" -eq 0 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" != *"broke off"* ]]
}

@test "a file that breaks off in the second run fails the shard and is not called passed" {
  _mock_broken "$GOOD$SHAKY_RED" "${SHAKY_GREEN/3/2}"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"shaky.bats broke off: 2 of 3 tests ended"*"second run"* ]] || { echo "$output"; false; }
  [[ "$output" != *"passed in the second"* ]]
}

@test "a file twice in the report and a second report that cannot be read fail the shard" {
  _mock_broken "$GOOD$GOOD$SHAKY_RED"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"good.bats stands 2 times in the report"* ]] || { echo "$output"; false; }
  rm "$TEST_TMP/runs"
  _mock_broken "$GOOD$SHAKY_RED" '<testsuite'
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"the report of the second run could not be compared"* ]] || { echo "$output"; false; }
}

@test "a plan that cannot be read fails the shard, a file without a planned test does not" {
  _mock_broken "$SHAKY_RED"
  echo 0 > "$TEST_TMP/plan-good.bats"
  _broken_run
  [ "$status" -eq 0 ] || { echo "exit $status"; echo "$output"; false; }
  # The plan is asked with the same filter as the run.
  [ "$(sort -u "$TEST_TMP/counted")" = "--count --filter-tags !slow a/good.bats
--count --filter-tags !slow a/shaky.bats" ] || { cat "$TEST_TMP/counted"; false; }
  rm "$TEST_TMP/runs"
  echo 'Error: no number' > "$TEST_TMP/plan-good.bats"
  _broken_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"good.bats: the number of its tests could not be read"* ]] || { echo "$output"; false; }
}

@test "shard step: a test that changes the checkout fails the shard, although all tests pass" {
  _shard_repo "a.bats	10"
  _shard_mock "a.bats 10 0"
  _shard_run
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '#!/bin/bash\nmv .github/scripts/rebalance-shards.sh x; mv x .github/scripts/rebalance-shards.sh\nexec "$0.real" "$@"\n' > "$TEST_TMP/mover"
  mv "$TEST_TMP/mockbin/bats" "$TEST_TMP/mockbin/bats.real"
  mv "$TEST_TMP/mover" "$TEST_TMP/mockbin/bats"
  chmod +x "$TEST_TMP/mockbin/bats"
  _shard_run
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; false; }
  [[ "$output" == *"'.github/scripts/rebalance-shards.sh' was moved away in the checkout"* ]] || { echo "$output"; false; }
}

@test "shard step: after a repeat every file keeps the time of the first run" {
  _shard_repo "a.bats	10" "flaky.bats	30" "z.bats	12"
  _shard_mock "a.bats 11 0" "flaky.bats 31 1" "z.bats 12.4 0"
  _shard_run
  [ "$status" -eq 0 ]
  grep -q 'Retrying 1 failed file' "$SUMMARY_FILE"
  # Only the failed file ran a second time.
  [ "$(sort "$TEST_TMP/started" | uniq -c | tr -s ' ' | tr '\n' ',')" = " 1 a.bats, 2 flaky.bats, 1 z.bats," ]
  [ "$(sort "$PER_FILE")" = "a.bats	3	11
file	tests	wall_seconds
flaky.bats	3	31
z.bats	3	13" ]
}

@test "shard step: a file that fails twice fails the shard and all times are kept" {
  _shard_repo "a.bats	10" "broken.bats	30" "z.bats	12"
  _shard_mock "a.bats 11 0" "broken.bats 31 2" "z.bats 12 0"
  _shard_run
  [ "$status" -eq 1 ]
  [ "$(grep -cx 'broken.bats' "$TEST_TMP/started")" -eq 2 ]
  [ "$(sort "$PER_FILE")" = "a.bats	3	11
broken.bats	3	31
file	tests	wall_seconds
z.bats	3	12" ]
}

@test "shard step: the file with the longest time starts first, wherever its line stands" {
  _shard_repo "a.bats	10" "b.bats	200" "c.bats	9" "d.bats	10" "new-and-long.bats	1000"
  _shard_mock "a.bats 10 0"
  _shard_run
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMP/started")" = "new-and-long.bats
b.bats
a.bats
d.bats
c.bats" ]
}

@test "shard step: files that became slower are named with both times, the job stays green" {
  _shard_repo "slow.bats	20" "short.bats	2" "limit.bats	40" "above.bats	41" "faster.bats	90"
  # short: ten times as long, but not over 20 s. limit: exactly half as long again.
  _shard_mock "slow.bats 40 0" "short.bats 20 0" "limit.bats 60 0" "above.bats 62 0" "faster.bats 60 0"
  _shard_run
  [ "$status" -eq 0 ]
  grep -E 'slow\.bats.*40.*20' "$SUMMARY_FILE"
  grep -E 'above\.bats.*62.*41' "$SUMMARY_FILE"
  local f
  for f in short limit faster; do
    if grep -F "$f.bats" "$SUMMARY_FILE"; then return 1; fi
  done
}

@test "shard step: a notice that cannot be made is said and leaves the job green" {
  _shard_repo "slow.bats	20"
  printf 'broken line\n' >> "$FAKE/.github/bats-file-timing.tsv"
  _shard_mock "slow.bats 40 0"
  _shard_run
  [ "$status" -eq 0 ]
  grep -F '::warning::' <<< "$output"
  grep -F 'line 3' <<< "$output"
}

@test "shard step: a shard without files or with an unreadable table fails" {
  _shard_repo "a.bats	10"
  _shard_mock "a.bats 10 0"
  printf '1 b.bats 5\n' >> "$FAKE/.github/bats-shard-assignments.tsv"
  _shard_run
  [ "$status" -ne 0 ]
  grep -F 'line 3' <<< "$output"
  [ ! -e "$TEST_TMP/started" ]

  printf '2\ta.bats\t10\n' > "$FAKE/.github/bats-shard-assignments.tsv"
  _shard_run
  [ "$status" -ne 0 ]
  grep -F 'shard 1 has no files' <<< "$output"
  [ ! -e "$TEST_TMP/started" ]
}
