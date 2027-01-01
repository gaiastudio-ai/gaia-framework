#!/usr/bin/env bats
# pii-detector.bats — unit tests for plugins/gaia/scripts/review-common/security/pii-detector.sh (E67-S5)
# Covers AC1, AC4, AC6, AC7, AC8 and TC-RSV2-PRIVACY-1.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/review-common/security/pii-detector.sh"

  # A project folder of its own, so that no configuration of the host is read.
  export PROJECT_ROOT="$TEST_TMP" CLAUDE_PROJECT_ROOT="$TEST_TMP" GAIA_NO_PROJECT_WALKUP=1
  unset GAIA_COMPLIANCE_REGIMES GAIA_RESOLVE_CONFIG GAIA_SHARED_CONFIG GAIA_LOCAL_CONFIG CLAUDE_SKILL_DIR
  cd "$TEST_TMP"
}
teardown() { cd "$BATS_TEST_DIRNAME"; common_teardown; }

mkfile() {
  local path="$1"; shift
  mkdir -p "$(dirname "$path")"
  printf '%s\n' "$@" > "$path"
}

assert_status() {
  printf '%s\n' "$1" | grep -F "\"status\":\"$2\"" >/dev/null
}

assert_rule() {
  printf '%s\n' "$1" | grep -F "\"rule\":\"$2\"" >/dev/null
}

assert_category() {
  printf '%s\n' "$1" | grep -F "\"category\":\"$2\"" >/dev/null
}

assert_severity() {
  printf '%s\n' "$1" | grep -F "\"severity\":\"$2\"" >/dev/null
}

# --- AC1 happy path: each PII type ---

@test ".1: email pattern detected" {
  local f="$TEST_TMP/src/user.ts"
  mkfile "$f" 'const email = "alice@example.com";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_status "$output" "failed"
  assert_rule "$output" "email"
  assert_category "$output" "privacy-pii"
}

@test ".2: SSN pattern detected" {
  local f="$TEST_TMP/src/user.ts"
  mkfile "$f" 'const ssn = "123-45-6789";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_status "$output" "failed"
  assert_rule "$output" "ssn"
}

@test ".3: credit-card pattern detected (Luhn-plausible)" {
  local f="$TEST_TMP/src/pay.ts"
  # 4111111111111111 is the canonical Luhn-valid Visa test number
  mkfile "$f" 'const card = "4111111111111111";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_status "$output" "failed"
  assert_rule "$output" "credit-card"
}

@test ".4: phone-number pattern detected (E.164)" {
  local f="$TEST_TMP/src/user.ts"
  mkfile "$f" 'const phone = "+14155551234";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_rule "$output" "phone"
}

@test ".5: IPv4 literal detected" {
  local f="$TEST_TMP/src/net.ts"
  mkfile "$f" 'const host = "192.168.1.42";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_rule "$output" "ip-address"
}

# --- AC8 severity differentiation ---

@test ".6: source file PII -> Critical severity" {
  local f="$TEST_TMP/src/user.ts"
  mkfile "$f" 'const email = "alice@example.com";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_severity "$output" "critical"
}

@test ".7: test file PII -> Medium severity" {
  local f="$TEST_TMP/src/__tests__/user.test.ts"
  mkfile "$f" 'const email = "alice@example.com";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_severity "$output" "medium"
}

@test ".8: .spec file PII -> Medium severity" {
  local f="$TEST_TMP/src/user.spec.ts"
  mkfile "$f" 'const email = "alice@example.com";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_severity "$output" "medium"
}

# --- AC1 clean pass ---

@test ".9: clean source file -> status passed" {
  local f="$TEST_TMP/src/clean.ts"
  mkfile "$f" 'const x = 1; const y = "hello";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_status "$output" "passed"
  printf '%s\n' "$output" | grep -F '"findings":[]' >/dev/null
}

# --- AC6 POSIX discipline ---

@test ".10: script uses set -euo pipefail and LC_ALL=C" {
  grep -Fq "set -euo pipefail" "$SCRIPT"
  grep -Fq "LC_ALL=C" "$SCRIPT"
}

@test ".11: script does not invoke jq" {
  [ -s "$SCRIPT" ]
  ! grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -E '(^|[[:space:]\|;])jq([[:space:]]|$)' >/dev/null
}

@test ".12: --help exits 0 and prints usage" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -F "Usage:" >/dev/null
}

# --- AC4 regime-aware loading ---

@test ".13: GDPR regime loads IBAN pattern" {
  local f="$TEST_TMP/src/iban.ts"
  mkfile "$f" 'const iban = "DE89370400440532013000";'
  # Without regime: no IBAN finding
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq '[.findings[] | select(.rule == "iban")] | length')" -eq 0 ]
  # With regime declared: IBAN finding present
  GAIA_COMPLIANCE_REGIMES="gdpr" run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_rule "$output" "iban"
  # In a source file it is critical, in a test file medium.
  [ "$(printf '%s\n' "$output" | jq -r '.findings[] | select(.rule == "iban") | .severity')" = critical ]
  mkfile "$TEST_TMP/src/iban.test.ts" 'const iban = "DE89370400440532013000";'
  GAIA_COMPLIANCE_REGIMES="gdpr" run "$SCRIPT" "$TEST_TMP/src/iban.test.ts"
  [ "$(printf '%s\n' "$output" | jq -r '.findings[] | select(.rule == "iban") | .severity')" = medium ]
}

@test ".14: graceful degradation when resolve-config.sh unavailable" {
  local f="$TEST_TMP/src/clean.ts"
  mkfile "$f" 'const x = 1;'
  # PATH stripped + GAIA_RESOLVE_CONFIG=/nonexistent -> base patterns only, exit 0
  GAIA_RESOLVE_CONFIG="/nonexistent" run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  assert_status "$output" "passed"
}

# --- AC7 schema-shape sanity ---

@test ".15: output emits required check fields" {
  local f="$TEST_TMP/src/user.ts"
  mkfile "$f" 'const email = "a@b.co";'
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -F '"name":"pii-detector"' >/dev/null
  printf '%s\n' "$output" | grep -F '"scope":' >/dev/null
  printf '%s\n' "$output" | grep -F '"findings":[' >/dev/null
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

# scan [args] - only the JSON of the detector; its exit code is in $status.
scan() { run bash -c '"$@" 2>/dev/null' _ "$SCRIPT" "$@"; echo "exit=$status $output"; }

# --- every common awk finds the same ---

@test "awk: addresses and a card number are found with mawk" {
  use_mawk
  mkfile src/a.ts 'const host = "192.168.1.42";' \
    'const six = "2001:0db8:85a3:0000:0000:8a2e:0370:7334";' 'const card = "4111111111111111";'
  scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | [.line, .rule]] | sort')" \
    = '[[1,"ip-address"],[2,"ip-address"],[3,"credit-card"]]' ]
}

@test "awk: card numbers of 13 to 19 digits are checked as a whole, longer runs are none" {
  use_mawk
  mkfile src/a.ts 'a 4222222222222' 'b 378282246310005' 'c 4111111111111111' 'd 6304000000000000000' \
    'e 41111111111111110000' 'f 41111111111111114111111111111111' 'g 411111111111' 'h 4111111111111112'
  scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | select(.rule == "credit-card") | .line]')" = '[1,2,3,4]' ]
}

@test "awk: a MAC address is no IPv6 address, five or more groups are" {
  use_mawk
  mkfile src/a.ts 'aa:bb:cc:dd:ee:ff' 'mac aa:bb:cc:dd:ee:ff: up' 'fe80:0:0:0:1:2:3:4' '1:2:3:4:5' '12:30:45' '1:2:3:4' \
    '123456:2:3:4:5' '1:2:3:4:123456' '1:2:3456789:4:5'
  scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | select(.rule == "ip-address") | .line]')" = '[3,4,7,8]' ]
}

@test "awk: an IPv4 address is four groups, wherever it stands on the line" {
  use_mawk
  mkfile src/a.ts '10.0.0.1' 'x 10.0.0.1' '10.0.0.1 x' 'at 1.2.3.4.5' 'v1.2.3' '1234.1.1.1' 'ip 1.2.3.1234'
  scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | select(.rule == "ip-address") | .line]')" = '[1,2,3,4]' ]
}

@test "awk: email, SSN and phone forms are found with mawk, near misses are not" {
  use_mawk
  mkfile src/a.ts 'a alice@example.com' 'b alice@example' '123-45-6789' 'x 123-45-6789 y' '1123-45-6789' \
    '123-45-67890' '+14155551234' '+14155' '(415) 555-1234' '415-555-12'
  scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | [.line, .rule]] | sort')" \
    = '[[1,"email"],[3,"ssn"],[4,"ssn"],[7,"phone"],[9,"phone"]]' ]
}

@test "awk: everything is found with busybox awk too" {
  command -v busybox >/dev/null || skip "busybox is not installed; mawk and the system awk are tested above"  # lint-pack:allow skip-in-red-test — optional third awk; runs in the Linux CI
  install_awk 'exec busybox awk "$@"'
  mkfile src/a.ts 'h 192.168.1.42' '2001:0db8:85a3:0000:0000:8a2e:0370:7334' '4111111111111111' 'aa:bb:cc:dd:ee:ff' \
    'DE89370400440532013000'
  GAIA_COMPLIANCE_REGIMES=gdpr scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | select(.rule != "eu-national-id-de") | [.line, .rule]] | sort')" \
    = '[[1,"ip-address"],[2,"ip-address"],[3,"credit-card"],[5,"iban"]]' ]
}

@test "awk: fingerprints and labelled MAC addresses are no IPv6 address, five pairs and capital letters are" {
  use_mawk
  mkfile src/a.ts 'mac:aa:bb:cc:dd:ee:ff' '00:25:96:ff:fe:12:34:56' \
    'AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01' '10:20:30:40:50' \
    '2001:0DB8:85A3:0000:0000:8A2E:0370:7334' 'aa:bb:cc:dd:ee:ff 1:22:33:44:55:66' '11:22:33:44:55:667' \
    '123:22:33:44:55' '11:2:33:44:55' '11:22:3:44:55' '11:22:33:4:55' '11:22:33:44:555'
  scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | select(.rule == "ip-address") | .line]')" = '[4,5,6,7,8,9,10,11,12]' ]
}

@test "awk: a card number is found wherever it stands on a long line" {
  use_mawk
  local blanks i
  blanks="$(printf '%2100s' '')"
  : > a.ts
  for ((i = 1960; i <= 2004; i++)); do
    printf '%sa4111111111111111b\n' "${blanks:0:i}" >> a.ts
    # 20 digits and more are none, wherever the line is cut.
    printf '%s41111111111111110000%s\n' "${blanks:0:i}" "${blanks// /1}" >> a.ts
  done
  scan a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | select(.rule == "credit-card") | .line] | [length, (map(select(. % 2 == 0)) | length)]')" = '[45,0]' ]
}

@test "awk: the time for a long line grows with its length, not with the square of it" {
  use_mawk
  # Two to four million characters each. Before, each line took minutes.
  { head -c 4000000 /dev/zero | tr '\000' a
    echo
    head -c 4000000 /dev/zero | tr '\000' 1
    echo
    awk 'BEGIN { for (i = 0; i < 200000; i++) printf "{\"id\":17%011d}", i * 7 + 1; print ""
      for (i = 0; i < 200000; i++) printf "a@b:cd1 1:2"; print "" }'
  } > a.ts
  SECONDS=0
  "$SCRIPT" a.ts > out.json
  echo "seconds: $SECONDS"
  jq -e '.status == "failed" and ([.findings[].rule] | unique) == ["credit-card"]' out.json >/dev/null
  [ "$SECONDS" -lt 30 ]
}

@test "awk: a finding behind a NUL is found" {
  mkdir -p src
  printf 'x\000 alice@example.com\n' > src/a.ts
  scan src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c '[.findings[] | [.line, .rule]]')" = '[[1,"email"]]' ]
}

# --- a rule that did not run is never "passed" ---

@test "fail closed: an awk that always fails gives an errored check" {
  install_awk 'exit 2'
  mkfile src/a.ts 'const x = 1;'
  scan src/a.ts
  [ "$status" -eq 2 ]
  assert_one_check "$output"
  assert_status "$output" errored
  local rule
  for rule in email ssn credit-card phone ip-address; do
    [[ "$(reason "$output")" == *"$rule"* ]] || { echo "not named: $rule"; return 1; }
  done
}

@test "fail closed: an awk that prints nothing and exits 0 gives an errored check" {
  install_awk 'exit 0'
  mkfile src/a.ts 'const x = 1;'
  scan src/a.ts
  [ "$status" -eq 2 ]
  assert_one_check "$output"
  assert_status "$output" errored
  [[ "$(reason "$output")" == *"ip-address"* ]]
}

@test "fail closed: one broken rule is named and the findings of the others stay" {
  local rule
  for rule in email ssn credit-card phone ip-address; do
    ( break_awk_for "$rule"
      mkfile src/a.ts 'a alice@example.com' 'b 123-45-6789'
      scan src/a.ts
      [ "$status" -eq 2 ]
      assert_one_check "$output"
      assert_status "$output" errored
      [[ "$(reason "$output")" == *"$rule"* ]] || { echo "not named: $rule"; exit 1; }
      case "$rule" in email) want=ssn ;; *) want=email ;; esac
      [[ " $(rules "$output") " == *" $want "* ]] || { echo "lost: $want"; exit 1; } )
  done
}

@test "fail closed: a rule that stops at one file is named with the file" {
  # Works on the built-in samples and fails on the file with the marker.
  local real; real="$(command -v awk)"
  install_awk "t=\$(mktemp); cat > \"\$t\"; for l do :; done
if grep -q STOPHERE \"\$t\" \"\$l\" 2>/dev/null; then rm -f \"\$t\"; exit 3; fi
'$real' \"\$@\" < \"\$t\"; r=\$?; rm -f \"\$t\"; exit \$r"
  mkfile src/a.ts 'a alice@example.com'
  mkfile src/b.ts '// STOPHERE'
  scan src/a.ts src/b.ts < /dev/null
  [ "$status" -eq 2 ]
  assert_status "$output" errored
  [[ "$(reason "$output")" == *"src/b.ts"* ]]
  [[ "$(reason "$output")" != *"src/a.ts"* ]]
  [ "$(rules "$output")" = email ]
}

@test "fail closed: the answer is valid JSON for a path with a quote and a backslash" {
  install_awk 'exit 2'
  mkfile 'src/a"b\c.ts' 'const x = 1;'
  scan 'src/a"b\c.ts' 'src/no"t\here.ts'
  [ "$status" -eq 2 ]
  assert_one_check "$output"
  [[ "$(reason "$output")" == *'src/no"t\here.ts'* ]]
}

@test "paths: a finding keeps a path with a quote, a backslash and an equals sign" {
  mkfile 'src/a"b\tc=d.ts' 'a alice@example.com'
  scan 'src/a"b\tc=d.ts'
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r '.findings[0].file')" = 'src/a"b\tc=d.ts' ]
  mkfile $'src/tab\there.ts' 'a alice@example.com'
  scan $'src/tab\there.ts'
  [ "$(printf '%s\n' "$output" | jq -r '.findings[0].file')" = $'src/tab\there.ts' ]
  mkfile 'v=1.ts' 'a alice@example.com'
  scan 'v=1.ts'
  [ "$(rules "$output")" = email ]
}

@test "fail closed: a detector that ends early still prints one errored check" {
  mkfile src/a.ts 'const x = 1;'
  install_awk 'kill -TERM "$PPID"; sleep 1; exit 1'
  scan src/a.ts
  [ "$status" -ne 0 ]
  assert_one_check "$output"
  assert_status "$output" errored
}

@test "fail closed: finding the sample is not enough when the program ends with an error" {
  local real; real="$(command -v awk)"
  install_awk "'$real' \"\$@\"; exit 3"
  mkdir -p empty
  scan empty
  [ "$status" -eq 2 ]
  assert_status "$output" errored
}

@test "fail closed: a rule that prints no line number for a file is named" {
  local real; real="$(command -v awk)"
  install_awk "t=\$(mktemp); cat > \"\$t\"
if grep -q STOPHERE \"\$t\"; then echo oops; else '$real' \"\$@\" < \"\$t\"; fi; rm -f \"\$t\""
  mkfile src/b.ts '// STOPHERE'
  scan src/b.ts
  [ "$status" -eq 2 ]
  assert_one_check "$output"
  [[ "$(reason "$output")" == *"src/b.ts"* ]]
}

@test "fail closed: a rule that does not read a file to its end is named with the file" {
  local real; real="$(command -v awk)"
  local how
  # Silent at the file with the marker, or done with it after the first line.
  for how in ':' "head -n 1 \"\$t\" | '$real' \"\$@\""; do
    ( install_awk "t=\$(mktemp); cat > \"\$t\"
if grep -q STOPHERE \"\$t\"; then $how; else '$real' \"\$@\" < \"\$t\"; fi; rm -f \"\$t\""
      mkfile src/b.ts 'const x = 1;' '// STOPHERE' 'a alice@example.com'
      scan src/b.ts
      [ "$status" -eq 2 ]
      assert_one_check "$output"
      [[ "$(reason "$output")" == *"did not read src/b.ts to its end"* ]] )
  done
}

@test "fail closed: find, cat, cmp and tr have to do their work" {
  mkfile src/a.ts 'a alice@example.com'
  mkdir -p bin
  local tool
  for tool in find cat cmp tr; do
    echo "tool: $tool"
    printf '#!/bin/sh\nexit 0\n' > "bin/$tool"
    chmod +x "bin/$tool"
    PATH="$TEST_TMP/bin:$PATH" run bash -c '"$@" 2>/dev/null' _ "$SCRIPT" src
    rm "bin/$tool"
    [ "$status" -eq 2 ]
    [ "$(printf '%s\n' "$output" | head -c 60)" = '{"name":"pii-detector","scope":"file","status":"errored","er' ]
  done
}

# --- a file that changes during the scan ---

# An awk that first runs <command>. The files are listed before the first awk
# starts and read after it.
meanwhile() {
  local real; real="$(command -v awk)"
  install_awk "$1
exec '$real' \"\$@\""
}

@test "during the scan: a file that goes away or loses its rights is named, never passed over" {
  local how
  for how in 'rm -f src/b.ts' 'rm -f src/b.ts; mkdir -p src/b.ts' 'chmod 000 src/b.ts'; do
    [ "$(id -u)" -ne 0 ] || [ "$how" != 'chmod 000 src/b.ts' ] || continue
    echo "case: $how"
    ( rm -rf src
      mkfile src/a.ts 'a alice@example.com'
      mkfile src/b.ts '4111111111111111'
      meanwhile "$how"
      scan src
      [ "$status" -eq 2 ]
      assert_one_check "$output"
      assert_status "$output" errored
      [[ "$(reason "$output")" == *"src/b.ts"* ]]
      [[ "$(reason "$output")" != *"src/a.ts"* ]]
      [ "$(rules "$output")" = email ] )
  done
}

@test "during the scan: a file that changes while it is read is named" {
  mkfile src/a.ts 'a alice@example.com'
  mkfile src/b.ts 'const x = 1;'
  # A cat that is overtaken by somebody who writes to the file.
  mkdir -p bin
  printf '#!/bin/sh\n%s "$@"\n[ ! -f src/b.ts ] || echo "// more" >> src/b.ts\n' "$(command -v cat)" > bin/cat
  chmod +x bin/cat
  PATH="$TEST_TMP/bin:$PATH" scan src
  [ "$status" -eq 2 ]
  [[ "$(reason "$output")" == *"src/b.ts changed while it was read"* ]]
  [[ "$(reason "$output")" != *"src/a.ts"* ]]
}

@test "during the scan: a file without rights is named once" {
  [ "$(id -u)" -eq 0 ] || {
    mkfile src/a.ts 'a alice@example.com'
    chmod 000 src/a.ts
    scan src src/a.ts
    [ "$status" -eq 2 ]
    [ "$(reason "$output")" = "file src/a.ts cannot be read" ]
  }
}

# --- paths that cannot be read ---

@test "paths: a path that is neither a file nor a folder is named" {
  mkfifo pipe
  scan pipe
  [ "$status" -eq 2 ]
  [[ "$(reason "$output")" == *"pipe"* ]]
}

@test "paths: many missing paths are counted" {
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23; do echo "gone-$i.ts"; done > list
  scan --file-list list
  [ "$status" -eq 2 ]
  [[ "$(reason "$output")" == *"gone-20.ts"*"and 3 more" ]]
  [[ "$(reason "$output")" != *"gone-21.ts"* ]]
}

@test "paths: a missing path is named and the other files are still scanned" {
  mkfile src/a.ts 'a alice@example.com'
  scan src/gone.ts src/a.ts
  [ "$status" -eq 2 ]
  assert_status "$output" errored
  [[ "$(reason "$output")" == *"src/gone.ts"* ]]
  [ "$(rules "$output")" = email ]
}

@test "paths: a missing line of a file list is named and the other files are still scanned" {
  mkfile src/a.ts 'a alice@example.com'
  printf 'src/gone.ts\nsrc/a.ts\n' > list
  scan --file-list list
  [ "$status" -eq 2 ]
  assert_status "$output" errored
  [[ "$(reason "$output")" == *"src/gone.ts"* ]]
  [ "$(rules "$output")" = email ]
}

@test "paths: an unreadable file and an unreadable folder are named" {
  [ "$(id -u)" -ne 0 ] || skip "root can read every file"  # lint-pack:allow skip-in-red-test — file modes do not stop root
  mkfile src/a.ts 'a alice@example.com'
  mkfile src/shut.ts 'b bob@example.com'
  mkfile src/closed/c.ts 'c carol@example.com'
  chmod 000 src/shut.ts src/closed
  scan src
  chmod 700 src/shut.ts src/closed
  [ "$status" -eq 2 ]
  assert_status "$output" errored
  [[ "$(reason "$output")" == *"src/shut.ts"* ]]
  [[ "$(reason "$output")" == *"src/closed"* ]]
  [ "$(rules "$output")" = email ]
}

@test "paths: a folder without source files stays passed" {
  mkdir -p empty
  scan empty
  [ "$status" -eq 0 ]
  assert_status "$output" passed
}

@test "paths: a folder in a file list is scanned" {
  mkfile src/a.ts 'a alice@example.com'
  printf 'src\n' > list
  scan --file-list list
  [ "$status" -eq 0 ]
  [ "$(rules "$output")" = email ]
}

@test "paths: a link to a folder is read, as a path and in a file list" {
  mkfile real/a.ts 'a alice@example.com'
  ln -s real link
  ln -s "$TEST_TMP/real" full
  local path
  for path in link full link/ ./link; do
    echo "path: $path"
    scan "$path"
    [ "$status" -eq 0 ]
    [ "$(rules "$output")" = email ]
  done
  printf 'link' > list
  scan --file-list list
  [ "$(printf '%s\n' "$output" | jq -r '.findings[].file')" = link/a.ts ]
}

@test "paths: a link in a folder is read, or named when it leads out of the folder or nowhere" {
  mkfile src/deep/a.ts 'const x = 1;'
  mkfile other/b.ts 'b bob@example.com'
  # These stay in the folder, or have no name of a source file.
  ln -s deep src/in
  ln -s .. src/deep/up
  ln -s ../other/readme src/readme
  scan src
  [ "$status" -eq 0 ]
  assert_status "$output" passed
  ln -s ../other/b.ts src/file.ts
  scan src
  [ "$(printf '%s\n' "$output" | jq -r '.findings[] | .file + " " + .rule')" = "src/file.ts email" ]
  rm src/file.ts
  ln -s ../other src/out
  ln -s ../gone src/gone.ts
  mkfifo src/pipe.ts
  ln -s pipe.ts src/topipe.ts
  scan src
  [ "$status" -eq 0 ]
  assert_status "$output" failed
  [ "$(printf '%s\n' "$output" | jq -r '[.findings[] | .file + " " + .rule + " " + .severity + " " + (.blocking | tostring)] | sort | join(",")')" \
    = "src/gone.ts not-scanned medium false,src/out not-scanned medium false,src/pipe.ts not-scanned medium false,src/topipe.ts not-scanned medium false" ]
}

@test "paths: a link to a folder that is another path is not named" {
  mkfile src/a.ts 'const x = 1;'
  mkfile other/deep/b.ts 'b bob@example.com'
  ln -s ../other/deep src/out
  local paths
  for paths in 'src other' 'other src'; do
    # shellcheck disable=SC2086  # two paths
    scan $paths
    [ "$(rules "$output")" = email ]
  done
  mkdir other-more
  ln -s ../other-more src/more
  scan src other
  [ "$(rules "$output")" = "not-scanned email" ]
}

@test "paths: a folder name that looks like an option of find is a name" {
  mkfile a.ts 'a alice@example.com'
  mkfile ./-daystart/in.ts 'const x = 1;'
  ln -s ./-daystart ./-depth
  printf '%s\n' -daystart -depth > list
  scan --file-list list
  [ "$status" -eq 0 ]
  assert_status "$output" passed
  scan -- -daystart -depth
  [ "$status" -eq 0 ]
  assert_status "$output" passed
  mkfile ./-daystart/in.ts '123-45-6789'
  scan -- -daystart
  [ "$(printf '%s\n' "$output" | jq -r '.findings[] | .file + " " + .rule')" = "-daystart/in.ts ssn" ]
}

@test "paths: a file name with a line break hides nothing" {
  # Both halves of the name are files of their own.
  mkfile src/c.ts 'const x = 1;'
  mkfile b.ts 'const x = 1;'
  mkfile $'src/c.ts\nb.ts' 'a alice@example.com'
  scan src
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r '.findings[].file')" = $'src/c.ts\nb.ts' ]
}

@test "paths: a file that is named twice is read once, a last line without a line end counts" {
  mkfile src/a.ts 'a alice@example.com'
  mkfile src/b.ts '123-45-6789'
  printf 'src\nsrc/a.ts\nsrc/b.ts' > list
  scan --file-list list src/a.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r '[.findings[].rule] | sort | join(" ")')" = "email ssn" ]
  printf 'src/b.ts' > list
  scan --file-list list
  [ "$(rules "$output")" = ssn ]
}

@test "paths: files whose names have the same hash are all read" {
  # Aa and BB give the same number in the list of the names seen.
  mkfile src/Aa.ts 'a alice@example.com'
  mkfile src/BB.ts '123-45-6789'
  scan src src/BB.ts
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r '[.findings[].rule] | sort | join(" ")')" = "email ssn" ]
}

@test "paths: a file list that cannot be read gives an errored check" {
  [ "$(id -u)" -eq 0 ] || {
    mkfile src/a.ts 'a alice@example.com'
    printf 'src/a.ts\n' > list
    chmod 000 list
    scan --file-list list
    [ "$status" -eq 2 ]
    [[ "$(reason "$output")" == *"file list list cannot be read"* ]]
  }
}

@test "paths: no temporary folder is left behind" {
  mkdir -p temp
  mkfile src/a.ts 'a alice@example.com'
  TMPDIR="$TEST_TMP/temp" scan src gone.ts
  [ "$status" -eq 2 ]
  TMPDIR="$TEST_TMP/temp" scan src
  [ "$status" -eq 0 ]
  [ -z "$(ls -A temp)" ]
}

@test "paths: a call without any path is refused" {
  run "$SCRIPT"
  [ "$status" -eq 1 ]
}

# --- the pattern form that some awks cannot run ---

@test "patterns: no awk program of the review scanners has a range" {
  # The ranges {n,m} and {n,} are missed or matched too short by mawk, and it
  # stops at a count behind a group.
  local found
  found="$(cd "$SCRIPTS_DIR" && find lib/detector-steps.sh review-common -name '*.sh' -exec \
    grep -nE '[])a-zA-Z0-9.]\{[0-9]+,[0-9]*\}|\)\{[0-9]+\}' /dev/null {} + \
    | grep -vE ':[0-9]+:[[:space:]]*#' | grep -vE 'grep -|=~' || true)"
  echo "$found"
  [ -z "$found" ]
}
