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

@test "run reports passed, failed and skipped tests from output.xml" {
  _fake_robot "$(_output_xml)" 1
  PATH="$FAKEBIN:$PATH" run --separate-stderr "$ADAPTER/run.sh" --input "$WORK/files.txt"
  [ "$status" -eq 2 ]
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
