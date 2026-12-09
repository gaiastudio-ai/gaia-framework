#!/usr/bin/env bats
# robot-framework-adapter.bats — Robot Framework acceptance-test adapter.
#
# A fake `robot` binary on PATH writes a Robot Framework output.xml into the
# requested --outputdir so the adapter's result parsing is exercised without
# installing Robot Framework.

load 'test_helper.bash'
bats_require_minimum_version 1.5.0

setup() {
  common_setup
  PLUGIN_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  ADAPTER="$PLUGIN_ROOT/scripts/adapters/robot-framework"
  WORK="$BATS_TEST_TMPDIR/robot"
  FAKEBIN="$WORK/bin"
  mkdir -p "$FAKEBIN" "$WORK/suites"
  printf '*** Test Cases ***\nLogin works\n    No Operation\n' > "$WORK/suites/login.robot"
  printf '%s\n' "$WORK/suites/login.robot" "$WORK/suites/readme.md" > "$WORK/files.txt"
  ARGS_LOG="$WORK/robot-args.log"
  export ARGS_LOG
}

teardown() { common_teardown; }

# _fake_robot <output.xml body or NONE> <exit code>
_fake_robot() {
  local body="$1" rc="$2"
  if [ "$body" = "NONE" ]; then
    : > "$WORK/output-fixture.xml"
  else
    printf '%s' "$body" > "$WORK/output-fixture.xml"
  fi
  cat > "$FAKEBIN/robot" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" > "\$ARGS_LOG"
outdir=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --outputdir) outdir="\$2"; shift 2 ;;
    --version) echo "Robot Framework 7.1.1 (Python 3.12.3 on linux)"; exit 251 ;;
    *) shift ;;
  esac
done
if [ -s "$WORK/output-fixture.xml" ] && [ -n "\$outdir" ]; then
  cp "$WORK/output-fixture.xml" "\$outdir/output.xml"
fi
if [ -n "\${FAKE_ROBOT_SLEEP:-}" ]; then sleep "\$FAKE_ROBOT_SLEEP"; fi
if [ -n "\${FAKE_ROBOT_SIGNAL:-}" ]; then kill -"\$FAKE_ROBOT_SIGNAL" \$\$; fi
exit $rc
EOF
  chmod +x "$FAKEBIN/robot"
}

_output_xml() {
  cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<robot generator="Robot 7.1.1" rpa="false" schemaversion="5">
<suite id="s1" name="Login" source="$WORK/suites/login.robot">
<test id="s1-t1" name="Login works" line="2">
<kw name="No Operation"><status status="PASS" start="x" elapsed="0.001"/></kw>
<status status="PASS" start="x" elapsed="0.002"/>
</test>
<test id="s1-t2" name="Logout works" line="5">
<kw name="Fail"><status status="FAIL" start="x" elapsed="0.001">inner keyword</status></kw>
<status status="FAIL" start="x" elapsed="0.002">Expected page title Home</status>
</test>
<test id="s1-t3" name="Skipped case" line="9">
<status status="SKIP" start="x" elapsed="0.0">not ready</status>
</test>
<status status="FAIL" start="x" elapsed="0.01"/>
</suite>
</robot>
XML
}

_passing_xml() {
  cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<robot generator="Robot 7.1.1" rpa="false" schemaversion="5">
<suite id="s1" name="Login" source="$WORK/suites/login.robot">
<test id="s1-t1" name="Login works" line="2">
<status status="PASS" start="x" elapsed="0.002"/>
</test>
<status status="PASS" start="x" elapsed="0.01"/>
</suite>
</robot>
XML
}

@test "robot-framework adapter declares an e2e runner for .robot files" {
  [ -f "$ADAPTER/adapter.json" ]
  jq -e '.category == "e2e-runner" and .provider == "robot" and .scope == "project"
    and ."file-extensions" == []
    and ."runtime-profile" and ."default-timeout-seconds" and ."version-range"
    and .description' "$ADAPTER/adapter.json" >/dev/null
  [ -x "$ADAPTER/run.sh" ]
  [ -x "$ADAPTER/probe.sh" ]
  [ -x "$ADAPTER/normalize.sh" ]
  [ -f "$ADAPTER/test/contract.bats" ]
}

@test "robot-framework adapter is listed in the adapter registry" {
  run --separate-stderr env GAIA_LIST_TOOLS_SKIP_PROBE=1 \
    "$PLUGIN_ROOT/scripts/list-adapters.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"robot-framework"* ]]
}

@test "run reports failed tests as a failed check and exits 0" {
  _fake_robot "$(_output_xml)" 1
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/files.txt"
  # Failed tests are a successful collection: exit 0, status failed.
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.name == "robot-framework" and .status == "failed"
    and .counts == {passed: 1, failed: 1, skipped: 1}' >/dev/null
  echo "$output" | jq -e '.findings | length == 1' >/dev/null
  echo "$output" | jq -e --arg f "$WORK/suites/login.robot" '.findings[0]
    | .rule == "ROBOT-TEST-FAIL" and .severity == "error" and .blocking == true
      and .file == $f and .line == 5
      and (.message | contains("Logout works"))
      and (.message | contains("Expected page title Home"))' >/dev/null
}

@test "run passes only the .robot files from the input list to robot" {
  _fake_robot "$(_passing_xml)" 0
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/files.txt"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.status == "passed" and .counts.passed == 1' >/dev/null
  grep -qx "$WORK/suites/login.robot" "$ARGS_LOG"
  ! grep -q 'readme.md' "$ARGS_LOG"
}

@test "run forwards --target-url as BASE_URL and --config as an argument file" {
  _fake_robot "$(_passing_xml)" 0
  printf -- '--include smoke\n' > "$WORK/robot.args"
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/files.txt" \
    --target-url https://staging.example.test --config "$WORK/robot.args"
  [ "$status" -eq 0 ]
  grep -qx -- '--variable' "$ARGS_LOG"
  grep -qx 'BASE_URL:https://staging.example.test' "$ARGS_LOG"
  grep -qx -- '--argumentfile' "$ARGS_LOG"
  grep -qx "$WORK/robot.args" "$ARGS_LOG"
}

@test "run uses the project suite directory when the input names no .robot files" {
  _fake_robot "$(_passing_xml)" 0
  mkdir -p "$WORK/proj/tests/acceptance"
  printf 'e2e-suite\n' > "$WORK/e2e-list.txt"
  cd "$WORK/proj"
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/e2e-list.txt"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.status == "passed" and .counts.passed == 1' >/dev/null
  grep -qx 'tests/acceptance' "$ARGS_LOG"
}

@test "run lets an argument file name the suites when the input names none" {
  _fake_robot "$(_passing_xml)" 0
  printf -- '%s\n' "$WORK/suites" > "$WORK/robot.args"
  printf 'e2e-suite\n' > "$WORK/e2e-list.txt"
  cd "$WORK"
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/e2e-list.txt" \
    --config "$WORK/robot.args"
  [ "$status" -eq 0 ]
  grep -qx -- '--argumentfile' "$ARGS_LOG"
}

@test "run reports an error when no Robot suites can be found" {
  _fake_robot "$(_passing_xml)" 0
  mkdir -p "$WORK/empty"
  printf 'e2e-suite\n' > "$WORK/e2e-list.txt"
  cd "$WORK/empty"
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/e2e-list.txt"
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
  [[ "$stderr" == *"no Robot Framework suites found"* ]]
  [ ! -f "$ARGS_LOG" ]
}

@test "run exits 127 when robot is not installed" {
  run -127 --separate-stderr env PATH="/usr/bin:/bin" "$ADAPTER/run.sh" --input "$WORK/files.txt"
  [ "$status" -eq 127 ]
  [[ "$stderr" == *"robot not found on PATH"* ]]
}

@test "run reports an adapter error when robot writes no results" {
  _fake_robot NONE 252
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/files.txt"
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
}

@test "probe reports the installed Robot Framework version" {
  _fake_robot NONE 0
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/probe.sh"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.available == true and .version == "7.1.1" and .failure_kind == null' >/dev/null
}

@test "normalize projects failures to canonical findings rows" {
  _fake_robot "$(_output_xml)" 1
  local frag
  frag="$(PATH="$FAKEBIN:$PATH" "$ADAPTER/run.sh" --input "$WORK/files.txt" || true)"
  run --separate-stderr bash -c 'printf "%s" "$1" | "$2/normalize.sh"' _ "$frag" "$ADAPTER"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e 'length == 1 and .[0].rule == "ROBOT-TEST-FAIL" and .[0].line == 5
    and (.[0] | has("blocking") | not)' >/dev/null
}

@test "the e2e skill can select the robot-framework adapter" {
  run --separate-stderr "$PLUGIN_ROOT/skills/gaia-test-e2e/scripts/select-adapter.sh" \
    --adapter robot-framework
  [ "$status" -eq 0 ]
  [[ "$output" == *"/adapters/robot-framework" ]]
}

@test "robot framework is documented for strategy and e2e users" {
  [ -f "$PLUGIN_ROOT/skills/gaia-test-strategy/knowledge/robot-framework.md" ]
  grep -q 'Robot Framework' "$PLUGIN_ROOT/skills/gaia-test-strategy/SKILL.md"
  grep -q 'robot-framework' "$PLUGIN_ROOT/skills/gaia-test-e2e/SKILL.md"
}

# ── Outcomes that must never pass ─────────────────────────────────────

_xml_tests() {
  # _xml_tests <status>... — one test per status value
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<robot generator="Robot 7.1.1">\n'
  printf '<suite id="s1" name="S" source="%s/suites/login.robot">\n' "$WORK"
  local n=0 st
  for st in "$@"; do
    n=$((n + 1))
    printf '<test id="s1-t%d" name="T%d" line="%d">' "$n" "$n" "$n"
    printf '<status status="%s" start="x" elapsed="0.1">msg %d</status></test>\n' "$st" "$n"
  done
  printf '<status status="PASS" start="x" elapsed="0.1"/>\n</suite>\n</robot>\n'
}

_run_adapter() {
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/files.txt" "$@"
}

@test "a document that is not Robot output is an adapter error" {
  _fake_robot '<html><body>not robot</body></html>' 0
  _run_adapter
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
}

@test "Robot output with no tests is an adapter error" {
  _fake_robot '<robot generator="Robot 7.1.1"><suite id="s1" name="S"/></robot>' 0
  _run_adapter
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
  [[ "$stderr" == *"no tests"* ]]
}

@test "a run where every test was skipped is not a pass" {
  _fake_robot "$(_xml_tests SKIP SKIP)" 0
  _run_adapter
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.status == "failed" and .counts.skipped == 2' >/dev/null
  echo "$output" | jq -e '.findings | any(.rule == "ROBOT-NO-TESTS-RUN" and .blocking == true)' >/dev/null
}

@test "an interrupted run is an adapter error even with passing results" {
  _fake_robot "$(_xml_tests PASS)" 253
  _run_adapter
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
}

@test "Robot data or option errors are adapter errors even with results" {
  _fake_robot "$(_xml_tests PASS)" 252
  _run_adapter
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
}

@test "a zero exit code with failed tests in the results is an adapter error" {
  _fake_robot "$(_xml_tests PASS FAIL)" 0
  _run_adapter
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
  [[ "$stderr" == *"does not match"* ]]
}

@test "a failure count that differs from the results is an adapter error" {
  _fake_robot "$(_xml_tests PASS FAIL)" 3
  _run_adapter
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
}

@test "an unknown test status is an adapter error" {
  _fake_robot "$(_xml_tests PASS WEIRD)" 0
  _run_adapter
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
}

# ── Bounded execution and options ─────────────────────────────────────

@test "a Robot run that exceeds the timeout is stopped and reported as an error" {
  _fake_robot "$(_xml_tests PASS)" 0
  local start end
  start="$(date +%s)"
  FAKE_ROBOT_SLEEP=30 _run_adapter --timeout 1
  end="$(date +%s)"
  [ "$status" -ne 0 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
  [[ "$stderr" == *"timed out"* ]]
  [ $((end - start)) -lt 20 ]
}

@test "a timeout that is not a positive whole number is rejected" {
  _fake_robot "$(_xml_tests PASS)" 0
  _run_adapter --timeout soon
  [ "$status" -eq 1 ]
  [ ! -f "$ARGS_LOG" ]
}

@test "the run fails closed when no timeout mechanism is available" {
  _fake_robot "$(_xml_tests PASS)" 0
  # A PATH with robot, jq and python3 but no timeout, gtimeout or perl.
  local bin="$WORK/minbin"
  mkdir -p "$bin"
  local t
  for t in bash env jq python3 cat mktemp rm grep sed awk tr basename dirname head date; do
    ln -s "$(command -v "$t")" "$bin/$t"
  done
  ln -s "$FAKEBIN/robot" "$bin/robot"
  run --separate-stderr env PATH="$bin" "$ADAPTER/run.sh" --input "$WORK/files.txt"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"cannot enforce the timeout"* ]]
  [ ! -f "$ARGS_LOG" ]
}

@test "a Robot run killed by a signal after writing passing results is an error (perl fallback)" {
  command -v perl >/dev/null 2>&1 || skip "perl not installed"
  _fake_robot "$(_xml_tests PASS)" 0
  # No timeout, gtimeout or setsid: the shared helper uses its perl fallback.
  local bin="$WORK/perlbin"
  mkdir -p "$bin"
  local t
  for t in bash env jq python3 perl cat cp mktemp rm grep sed awk tr basename dirname head date kill; do
    if command -v "$t" >/dev/null 2>&1 && [ -x "$(command -v "$t")" ]; then
      ln -sf "$(command -v "$t")" "$bin/$t"
    fi
  done
  ln -s "$FAKEBIN/robot" "$bin/robot"
  run --separate-stderr env PATH="$bin" FAKE_ROBOT_SIGNAL=TERM \
    "$ADAPTER/run.sh" --input "$WORK/files.txt"
  [ "$status" -eq 1 ]
  echo "$output" | jq -e '.status == "errored"' >/dev/null
  grep -qx -- '--outputdir' "$ARGS_LOG"
}

@test "container and network runtime profiles are rejected" {
  _fake_robot "$(_xml_tests PASS)" 0
  _run_adapter --runtime-profile container
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"runtime profile"* ]]
  _run_adapter --runtime-profile network
  [ "$status" -eq 1 ]
}

@test "an argument file may not move the adapter's output files" {
  _fake_robot "$(_xml_tests PASS)" 0
  local opt
  for opt in '--outputdir /tmp/elsewhere' '--outputd /tmp/elsewhere' '-d /tmp/elsewhere' \
             '--output=/tmp/x.xml' '-o x.xml' '--log log.html' '--report r.html'; do
    rm -f "$ARGS_LOG"
    printf '%s\n' "$opt" > "$WORK/robot.args"
    _run_adapter --config "$WORK/robot.args"
    [ "$status" -eq 1 ] || { echo "accepted: $opt"; return 1; }
    [ ! -f "$ARGS_LOG" ] || { echo "robot ran with: $opt"; return 1; }
  done
}

@test "argument-file options such as --loglevel and --reporttitle are allowed" {
  _fake_robot "$(_xml_tests PASS)" 0
  printf -- '--loglevel DEBUG\n--reporttitle Acceptance\n--include smoke\n' > "$WORK/robot.args"
  _run_adapter --config "$WORK/robot.args"
  [ "$status" -eq 0 ]
}

# ── Through the probe, collector and verdict ──────────────────────────

_collect() {
  local out="$WORK/p3a"
  mkdir -p "$out" "$WORK/proj/tests/acceptance"
  printf '{"findings": []}\n' > "$WORK/llm.json"
  cd "$WORK/proj"
  PATH="$FAKEBIN:$PATH" run --separate-stderr \
    "$PLUGIN_ROOT/skills/gaia-test-e2e/scripts/phase3a-collect.sh" \
    --adapter-dir "$ADAPTER" --output-dir "$out"
  [ "$status" -eq 0 ]
  run --separate-stderr "$PLUGIN_ROOT/scripts/review-common/verdict-resolver.sh" \
    --skill gaia-test-e2e --analysis-results "$out/analysis-results.json" \
    --llm-findings "$WORK/llm.json"
}

@test "failed Robot tests reach the e2e verdict as REQUEST_CHANGES" {
  _fake_robot "$(_xml_tests PASS FAIL)" 1
  _collect
  [ "$status" -eq 0 ]
  [[ "$output" == *"REQUEST_CHANGES"* ]]
  jq -e '.checks[0].status == "failed" and (.checks[0].findings | length == 1)' \
    "$WORK/p3a/analysis-results.json" >/dev/null
}

@test "a crashed Robot run reaches the e2e verdict as BLOCKED" {
  _fake_robot "$(_xml_tests PASS)" 255
  _collect
  [ "$status" -eq 0 ]
  [[ "$output" == *"BLOCKED"* ]]
}

@test "a passing Robot run reaches the e2e verdict as APPROVE" {
  _fake_robot "$(_xml_tests PASS PASS)" 0
  _collect
  [ "$status" -eq 0 ]
  [[ "$output" == *"APPROVE"* ]]
}
