#!/usr/bin/env bats
# regime-loading.bats — regime-aware pattern loading for security/pii-detector.sh (E67-S5)
# Covers AC4 and the GDPR rubric reference (rubrics/regimes/gdpr.json).

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/review-common/security/pii-detector.sh"
  GDPR_RUBRIC="$(cd "$BATS_TEST_DIRNAME/../rubrics/regimes" && pwd)/gdpr.json"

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

@test ".26: GDPR rubric file exists and contains privacy section" {
  [ -f "$GDPR_RUBRIC" ]
  grep -F '"privacy"' "$GDPR_RUBRIC" >/dev/null
  grep -F '"patterns"' "$GDPR_RUBRIC" >/dev/null
}

@test ".27: regime declared via env -> IBAN active" {
  local f="$TEST_TMP/src/iban.ts"
  mkfile "$f" 'const iban = "DE89370400440532013000";'
  GAIA_COMPLIANCE_REGIMES="gdpr" run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -F '"rule":"iban"' >/dev/null
}

@test ".28: no regime declared -> IBAN not active" {
  local f="$TEST_TMP/src/iban.ts"
  mkfile "$f" 'const iban = "DE89370400440532013000";'
  unset GAIA_COMPLIANCE_REGIMES
  run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  ! printf '%s\n' "$output" | grep -F '"rule":"iban"' >/dev/null
}

@test ".29: regime is additive — base patterns still run with regime" {
  local f="$TEST_TMP/src/multi.ts"
  mkfile "$f" 'const e = "alice@example.com"; const i = "DE89370400440532013000";'
  GAIA_COMPLIANCE_REGIMES="gdpr" run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -F '"rule":"email"' >/dev/null
  printf '%s\n' "$output" | grep -F '"rule":"iban"' >/dev/null
}

@test ".30: graceful degrade — missing rubric file does not fail script" {
  local f="$TEST_TMP/src/clean.ts"
  mkfile "$f" 'const x = 1;'
  GAIA_COMPLIANCE_REGIMES="nonexistent-regime" run "$SCRIPT" "$f"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -F '"name":"pii-detector"' >/dev/null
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
state() { printf '%s\n' "$1" | jq -r .status; }

# config <lines> - the configuration of the project.
config() {
  mkfile "$TEST_TMP/.gaia/config/project-config.yaml" "$@"
}

# A plugin copy whose regime files can be changed.
copy_plugin() {
  mkdir -p plugin/rubrics
  mkdir -p plugin/scripts/review-common/security plugin/scripts/lib
  cp "$SCRIPT" plugin/scripts/review-common/security/
  cp "$SCRIPTS_DIR"/lib/*.sh plugin/scripts/lib/
  cp -r "$(dirname "$GDPR_RUBRIC")" plugin/rubrics/
  SCRIPT="$TEST_TMP/plugin/scripts/review-common/security/pii-detector.sh"
  GDPR_RUBRIC="$TEST_TMP/plugin/rubrics/regimes/gdpr.json"
}

@test "regime: an IBAN is found with mawk" {
  use_mawk
  mkfile a.ts 'const iban = "DE89370400440532013000";'
  GAIA_COMPLIANCE_REGIMES=gdpr scan a.ts
  [ "$status" -eq 0 ]
  [[ " $(rules "$output") " == *" iban "* ]]
}

@test "regime: every pattern has an example that it finds" {
  local n
  n="$(jq '[.metadata.privacy.patterns[] | select((.example // "") == "")] | length' "$GDPR_RUBRIC")"
  [ "$n" -eq 0 ]
  # Each example, read from a file, gives a finding of its own pattern.
  local rule example
  while IFS=$'\t' read -r rule example; do
    printf '%s\n' "$example" > example.ts
    GAIA_COMPLIANCE_REGIMES=gdpr scan example.ts
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | jq -e --arg rule "$rule" '[.findings[].rule] | index($rule) != null' >/dev/null || { echo "no finding for $rule"; return 1; }
  done < <(jq -r '.metadata.privacy.patterns[] | [.rule, .example] | @tsv' "$GDPR_RUBRIC")
}

@test "regime: a loader that fails or finds nothing gives an errored check" {
  local how
  for how in 'exit 3' 'exit 0'; do
    local real; real="$(command -v awk)"
    ( install_awk "for a in \"\$@\"; do case \"\$a\" in *'\"patterns\"'*) $how;; esac; done
exec '$real' \"\$@\""
      mkfile a.ts 'a alice@example.com'
      GAIA_COMPLIANCE_REGIMES=gdpr scan a.ts
      [ "$status" -eq 2 ]
      [ "$(state "$output")" = errored ]
      # Said once: what an unproved loader reads is not looked at.
      [ "$(reason "$output" | grep -o 'regime patterns' | wc -l)" -eq 1 ]
      [ "$(rules "$output")" = email ] )
  done
}

@test "regime: a loader that stops before the end of the regime file is no clean result" {
  local real; real="$(command -v awk)"
  install_awk "t=\$(mktemp); cat > \"\$t\"
grep -q GDPR \"\$t\" || '$real' \"\$@\" < \"\$t\"; rm -f \"\$t\""
  mkfile a.ts 'a alice@example.com'
  GAIA_COMPLIANCE_REGIMES=gdpr scan a.ts
  [ "$status" -eq 2 ]
  [[ "$(reason "$output")" == *"gdpr"* ]]
}

@test "regime: a pattern that cannot run is named" {
  break_awk_for '[A-Z]{2}[0-9]{2}'
  mkfile a.ts 'a alice@example.com'
  GAIA_COMPLIANCE_REGIMES=gdpr scan a.ts
  [ "$status" -eq 2 ]
  [ "$(state "$output")" = errored ]
  [[ "$(reason "$output")" == *"iban"* ]]
  [ "$(rules "$output")" = email ]
}

@test "regime: a pattern without an example or with a wrong one gives an errored check" {
  copy_plugin
  mkfile a.ts 'a alice@example.com'
  local change
  for change in '/"example": "DE/d' 's/"example": "DE[^"]*"/"example": "nothing"/'; do
    sed "$change" "$BATS_TEST_DIRNAME/../rubrics/regimes/gdpr.json" > "$GDPR_RUBRIC"
    jq -e . "$GDPR_RUBRIC" >/dev/null
    GAIA_COMPLIANCE_REGIMES=gdpr scan a.ts
    [ "$status" -eq 2 ]
    [ "$(state "$output")" = errored ]
    [[ "$(reason "$output")" == *"gdpr"* || "$(reason "$output")" == *"iban"* ]]
  done
}

@test "regime: a pattern file in another layout gives an errored check" {
  copy_plugin
  mkfile a.ts 'a alice@example.com'
  local form
  for form in '{"metadata": {"privacy": {"patterns": [{"rule": "x", "regex": "y", "example": "y"}]}}}' \
    '{"metadata": {
 "privacy": {
  "patterns": [{"rule": "x", "regex": "y", "example": "y"}]
 }}}' \
    '{"metadata": {
 "privacy": {
  "patterns": [
   {"rule": "x", "regex": "y", "example": "y"}
  ]
 }}}' \
    '{"metadata": {
 "privacy": {
  "patterns": ['; do
    printf '%s\n' "$form" > "$GDPR_RUBRIC"
    GAIA_COMPLIANCE_REGIMES=gdpr scan a.ts
    [ "$status" -eq 2 ]
    [ "$(state "$output")" = errored ]
    [[ "$(reason "$output")" == *"gdpr"* ]]
  done
}

# --- a declared regime that was not used is named ---

# expect_not_used <regime> - one finding that names it, and no clean result.
expect_not_used() {
  [ "$status" -eq 0 ]
  [ "$(state "$output")" = failed ]
  printf '%s\n' "$output" | jq -e --arg r "$1" '[.findings[] | select(.rule == "regime-not-used")]
    | length == 1 and .[0].severity == "medium" and .[0].blocking == false and (.[0].message | contains($r))' >/dev/null
}

@test "regime not used: GDPR that only the configuration declares is named" {
  mkfile a.ts 'const iban = "DE89370400440532013000";'
  local form
  for form in '  regimes: [gdpr]' '  regimes: [soc2, "gdpr"]' $'  regimes:\n    - soc2\n    - "gdpr"   # note' \
    $'  regimes: [\n    gdpr\n  ]'; do
    echo "form: $form"
    config 'compliance:' "$form"
    scan a.ts
    expect_not_used gdpr
    [ "$(rules "$output")" = regime-not-used ]
  done
  config 'compliance: {regimes: [gdpr]}'
  scan a.ts
  expect_not_used gdpr
}

@test "regime not used: the configuration counts beside the variable" {
  mkfile a.ts 'const x = 1;'
  config 'compliance:' '  regimes: [gdpr]'
  GAIA_COMPLIANCE_REGIMES=soc2 scan a.ts
  expect_not_used gdpr
  GAIA_COMPLIANCE_REGIMES=gdpr scan a.ts
  [ "$status" -eq 0 ]
  [ "$(state "$output")" = passed ]
}

@test "regime not used: a regime without a regime file is named" {
  mkfile a.ts 'const x = 1;'
  GAIA_COMPLIANCE_REGIMES="soc2, lgpd" scan a.ts
  expect_not_used lgpd
  GAIA_COMPLIANCE_REGIMES="../regimes/gdpr" scan a.ts
  expect_not_used ../regimes/gdpr
  config 'compliance:' '  regimes: [lgpd]'
  scan a.ts
  expect_not_used lgpd
}

@test "regime not used: the setting of the local file wins over the shared one" {
  mkfile a.ts 'const x = 1;'
  config 'compliance:' '  regimes: [soc2]'
  mkfile .gaia/config/global.yaml 'compliance:' '  regimes: [gdpr]'
  scan a.ts
  expect_not_used gdpr
  config 'compliance:' '  regimes: [gdpr]'
  mkfile .gaia/config/global.yaml 'compliance:' '  regimes: [soc2]'
  scan a.ts
  [ "$(state "$output")" = passed ]
}

@test "regime not used: the configuration is found from a folder below the project" {
  mkfile a.ts 'const x = 1;'
  config 'compliance:' '  regimes: [gdpr]'
  mkdir -p deep/er
  cd deep/er
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_NO_PROJECT_WALKUP
  scan ../../a.ts
  expect_not_used gdpr
  CLAUDE_SKILL_DIR="$TEST_TMP/skill" scan ../../a.ts
  expect_not_used gdpr
}

@test "regime not used: nothing is said without a regime or without privacy patterns" {
  mkfile a.ts 'const x = 1;'
  scan a.ts
  [ "$status" -eq 0 ]; [ "$(state "$output")" = passed ]
  local form
  for form in 'x: 1' $'compliance:\n  ui_present: true' $'compliance:\n  regimes: []' $'compliance:\n  regimes:' \
    $'compliance:\n  regimes: [soc2]' $'compliance:\n  # regimes: [gdpr]\n  domain: x'; do
    echo "form: $form"
    config "$form"
    scan a.ts
    [ "$status" -eq 0 ]
    [ "$(state "$output")" = passed ]
    [ -z "$(rules "$output")" ]
  done
}

@test "regime not used: a configuration that cannot be read gives an errored check" {
  mkfile a.ts 'a alice@example.com'
  local form
  for form in $'compliance:\n  regimes: [gdpr' $'compliance:\n  regimes: gdpr' $'compliance:\n  regimes: {gdpr: yes}'; do
    echo "form: $form"
    config "$form"
    scan a.ts
    [ "$status" -eq 2 ]
    [ "$(state "$output")" = errored ]
    [[ "$(reason "$output")" == *"project-config.yaml"* ]]
    [ "$(rules "$output")" = email ]
  done
  GAIA_SHARED_CONFIG="$TEST_TMP/gone.yaml" scan a.ts
  [ "$(state "$output")" = errored ]
  if [ "$(id -u)" -ne 0 ]; then
    config 'compliance:' '  regimes: []'
    chmod 000 .gaia/config/project-config.yaml
    scan a.ts
    [ "$(state "$output")" = errored ]
  fi
}

@test "regime not used: a missing YAML reader gives an errored check only when it is needed" {
  mkfile a.ts 'const x = 1;'
  # Every tool of the PATH but yq.
  mkdir -p tools
  local dir tool oldifs="$IFS"
  IFS=:
  for dir in $PATH; do
    for tool in awk basename bash cat cmp dirname env find grep ln mkdir mktemp rm sh tr; do
      [ -e "tools/$tool" ] || [ ! -x "$dir/$tool" ] || ln -s "$dir/$tool" "tools/$tool"
    done
  done
  IFS="$oldifs"
  config 'compliance:' '  regimes: [gdpr]'
  PATH="$TEST_TMP/tools" run bash -c '"$@" 2>/dev/null' _ "$SCRIPT" a.ts
  [ "$status" -eq 2 ]
  [[ "$(reason "$output")" == *"yq"* ]]
  local form
  for form in '  # regimes: [gdpr]' '  regimes: []' '  regimes: []   # none' '  domain: x  # no regimes yet'; do
    echo "form: $form"
    config 'compliance:' "$form" '  ui_present: false'
    PATH="$TEST_TMP/tools" run bash -c '"$@" 2>/dev/null' _ "$SCRIPT" a.ts
    [ "$status" -eq 0 ]
  done
  for form in '  note: "a # b", regimes: [gdpr]' '  regimes: [gdpr] # all' '  regimes:  # below'; do
    echo "form: $form"
    config 'compliance:' "$form" '    - gdpr'
    PATH="$TEST_TMP/tools" run bash -c '"$@" 2>/dev/null' _ "$SCRIPT" a.ts
    [ "$status" -eq 2 ]
  done
}

@test "regime not used: a given configuration reader is asked, and its failure is no clean result" {
  mkfile a.ts 'const x = 1;'
  config 'compliance:' '  regimes: []'
  printf '#!/bin/sh\n[ "$*" = "--field compliance.regimes" ] && echo gdpr\n' > reader
  chmod +x reader
  GAIA_RESOLVE_CONFIG="$TEST_TMP/reader" scan a.ts
  expect_not_used gdpr
  # An empty answer does not hide what the file says.
  config 'compliance:' '  regimes: [gdpr]'
  printf '#!/bin/sh\nexit 0\n' > reader
  GAIA_RESOLVE_CONFIG="$TEST_TMP/reader" scan a.ts
  expect_not_used gdpr
  printf '#!/bin/sh\nexit 2\n' > reader
  GAIA_RESOLVE_CONFIG="$TEST_TMP/reader" scan a.ts
  [ "$status" -eq 2 ]
  [ "$(state "$output")" = errored ]
}

# --- where the configuration stands ---

@test "configuration: each place where it can stand is looked at" {
  mkfile a.ts 'const x = 1;'
  mkdir -p one two three
  local root folder
  for root in one two three; do
    for folder in .gaia/config config; do
      echo "place: $root/$folder"
      mkfile "$root/$folder/project-config.yaml" 'compliance:' '  regimes: [gdpr]'
      cd three
      PROJECT_ROOT="$TEST_TMP/one" CLAUDE_PROJECT_ROOT="$TEST_TMP/two" scan ../a.ts
      cd ..
      expect_not_used gdpr
      rm -r "${root:?}/${folder%%/*}"
    done
  done
  mkfile own.yaml 'compliance:' '  regimes: [gdpr]'
  GAIA_LOCAL_CONFIG="$TEST_TMP/own.yaml" scan a.ts
  expect_not_used gdpr
}

@test "configuration: a local file without regimes does not hide the shared one" {
  mkfile a.ts 'const x = 1;'
  config 'compliance:' '  regimes: [gdpr]'
  mkfile .gaia/config/global.yaml 'x: 1'
  scan a.ts
  expect_not_used gdpr
}

@test "configuration: a last line without a line end counts" {
  mkfile a.ts 'const x = 1;'
  mkdir -p .gaia/config
  printf 'compliance: {regimes: [gdpr]}' > .gaia/config/project-config.yaml
  scan a.ts
  expect_not_used gdpr
}

@test "configuration: a folder that may not be entered and a link that leads nowhere give an errored check" {
  mkfile a.ts 'const x = 1;'
  mkdir -p .gaia/config
  ln -s gone.yaml .gaia/config/project-config.yaml
  scan a.ts
  [ "$status" -eq 2 ]
  [[ "$(reason "$output")" == *"project-config.yaml"* ]]
  rm .gaia/config/project-config.yaml
  if [ "$(id -u)" -ne 0 ]; then
    config 'compliance:' '  regimes: [gdpr]'
    local folder
    for folder in .gaia .gaia/config; do
      chmod 000 "$folder"
      scan a.ts
      chmod 700 "$folder"
      [ "$status" -eq 2 ]
      [[ "$(reason "$output")" == *"/$folder "* ]]
    done
  fi
}
