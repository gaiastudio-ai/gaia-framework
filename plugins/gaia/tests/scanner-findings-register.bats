#!/usr/bin/env bats
# scanner-findings-register.bats — every scanner finding has its own entry in
# the findings register. No network and no real scanner.

bats_require_minimum_version 1.5.0
load 'test_helper.bash'

setup() {
  common_setup
  PLUGIN_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  REGISTER="$PLUGIN_DIR/scripts/review-common/security/scanner-findings-register.sh"
  WRITE="$PLUGIN_DIR/scripts/review-common/register-write.sh"
  KEY="E$((900))-S$((1))"
  STORY_DIR="$TEST_TMP/.gaia/artifacts/implementation-artifacts/epic-E$((900))-x/$KEY-demo"
  EV="$TEST_TMP/evidence"
  REG="$STORY_DIR/reviews/findings-register-$KEY.yaml"
  mkdir -p "$STORY_DIR/reviews" "$EV"
  printf -- '---\nkey: "%s"\ntitle: "demo"\nstatus: review\n---\n# Story: demo\n' "$KEY" > "$STORY_DIR/story.md"
  export PROJECT_ROOT="$TEST_TMP" CLAUDE_PROJECT_ROOT="$TEST_TMP" PROJECT_PATH="$TEST_TMP"
  export CLAUDE_PLUGIN_ROOT="$PLUGIN_DIR" GAIA_NO_PROJECT_WALKUP=1
  unset IMPLEMENTATION_ARTIFACTS
  # A missing script fails every test here; nothing is skipped.
  [ -x "$REGISTER" ] && [ -x "$WRITE" ]
}
teardown() { common_teardown; }

# _sha FILE — sha256 of a file.
_sha() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | awk '{print $1}'; }

# _evidence RUN COMMIT TOOL FINDINGS [TOOL FINDINGS]... — a complete manifest.
_evidence() {
  local run="$1" commit="$2" list='[]'; shift 2
  while [ "$#" -gt 0 ]; do
    jq -nc --arg n "$1" --argjson f "$2" --arg raw "${RAW:-}" '{name:$n,status:"passed",findings:$f,raw:$raw}' > "$EV/$1.json"
    list="$(jq -c --arg n "$1" --arg h "$(_sha "$EV/$1.json")" \
      '. + [{name:$n,state:"available",fragment:($n+".json"),sha256:$h}]' <<< "$list")"
    shift 2
  done
  jq -nc --arg s "$KEY" --arg r "$run" --arg c "$commit" --argjson a "$list" \
    '{version:1,story:$s,run_id:$r,head_sha:$c,enabled:true,complete:true,adapters:$a}' > "$EV/evidence-manifest.json"
}

# _register — register the evidence.
_register() {
  run "$REGISTER" --story "$KEY" --manifest "$EV/evidence-manifest.json"
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
}

# _counts NEW THERE — both numbers of the last message.
_counts() {
  [[ "$output" == *"added $1 finding(s) to register for $KEY, $2 already there"* ]] \
    || { echo "expected $1 new, $2 there: $output"; return 1; }
}

_entries() { yq '.entries | length' "$REG"; }
_has() { yq -o=json '.entries' "$REG" | jq -e --arg t "$1" 'any(.[]; .defect | contains($t))' >/dev/null || { echo "no entry names: $1"; yq '.entries[].defect' "$REG"; return 1; }; }
_is_text() { yq -o=json '.entries' "$REG" | jq -e --arg t "$1" 'any(.[]; .defect == $t)' >/dev/null || { echo "no entry reads: $1"; yq '.entries[].defect' "$REG"; return 1; }; }
_id_of() { yq -o=json '.entries' "$REG" | jq -r --arg t "$1" '[.[] | select(.defect | contains($t)) | .id] | first'; }
_state() { ID="$1" yq '.entries[] | select(.id == strenv(ID)) | .disposition' "$REG"; }
_resolve() { "$WRITE" set-disposition --story "$KEY" --id "$1" --disposition resolved --reason "$2"; }

# _sg FILE LINE [TEXT] — one semgrep finding of rule r1.
_sg() {
  jq -nc --arg f "$1" --argjson l "$2" --arg t "${3:-bad}" \
    '{id:"r1",severity:"high",message:("r1: "+$t+" at "+$f+":"+($l|tostring)),path:$f,line:$l,end_line:$l,source:"semgrep",in_diff:true}'
}

_verdict() {
  printf '%s\n' '{"schema_version":"1.0","story_key":"'"$KEY"'","skill":"gaia-review-security","model":"m","model_temperature":0,"checks":[{"name":"pii-detector","scope":"file","status":"failed","findings":[{"file":"a","line":1,"severity":"critical","rule":"credit-card","message":"m","blocking":false,"category":"privacy-pii"}]}]}' > "$TEST_TMP/analysis.json"
  bash "$PLUGIN_DIR/scripts/verdict-resolver.sh" --skill gaia-review-security --gate security-review \
    --register "$REG" --analysis-results "$TEST_TMP/analysis.json" 2>/dev/null | tail -n 1
}

@test "findings of one rule in other lines, files and with other texts have their own entries" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130),$(_sg a.py 358),$(_sg b.py 130),$(_sg a.py 130 worse)]"
  _register
  local message="$output"
  [ "$(_entries)" -eq 4 ]
  # The place is there once, not added to a text that ends with it.
  _is_text "r1: bad at a.py:130"; _is_text "r1: bad at a.py:358"; _is_text "r1: bad at b.py:130"; _is_text "r1: worse at a.py:130"
  output="$message"
  _counts 4 0
}

@test "one advisory in two packages has two entries and each names its package" {
  _evidence run-1 c1 osv-scanner '[{"id":"GHSA-1","package":"alpha","severity":"high","message":"bad"},{"id":"GHSA-1","package":"beta","severity":"high","message":"bad"}]'
  _register
  [ "$(_entries)" -eq 2 ]
  _has "alpha"; _has "beta"
}

@test "resolving one finding leaves the other open and the verdict stays" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130),$(_sg a.py 358)]"
  _register
  [ "$(_verdict)" = "REQUEST_CHANGES" ]
  _resolve "$(_id_of a.py:130)" "a test value"
  [ "$(_state "$(_id_of a.py:358)")" = "open" ]
  [ "$(_verdict)" = "REQUEST_CHANGES" ]
  _resolve "$(_id_of a.py:358)" "a test value too"
  [ "$(_verdict)" = "APPROVE" ]
}

@test "findings without an id are told apart, name their file and are not called unknown" {
  _evidence run-1 c1 owasp-dependency-check '[{"severity":"error","file":"a.jar","line":0,"rule":"CVE-1","message":"first"},{"severity":"error","file":"b.jar","line":0,"rule":"CVE-2","message":"second"},{"severity":"error","message":"only a text"},{"id":"unknown","severity":"error","message":"id is no name"}]'
  _register
  [ "$(_entries)" -eq 4 ]
  # Line 0 is no line.
  _is_text "first at a.jar"; _is_text "second at b.jar"; _is_text "only a text"
  run grep -c unknown "$REG"
  [ "$output" = "0" ]
  grep -q 'finding CVE-1' "$REG"
}

@test "the same evidence again adds nothing and keeps a resolved finding resolved with its reason" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130),$(_sg a.py 358)]"
  _register
  local id; id="$(_id_of a.py:130)"
  _resolve "$id" "a test value"
  cp "$REG" "$TEST_TMP/before.yaml"
  _register
  cmp "$REG" "$TEST_TMP/before.yaml"
  _counts 0 2
  # The commit is scanned again; only the raw report differs, as with a
  # scanner that writes the name of a temporary folder.
  RAW="other folder" _evidence run-1 c1 semgrep "[$(_sg a.py 130),$(_sg a.py 358)]"
  _register
  cmp "$REG" "$TEST_TMP/before.yaml"
  _counts 0 2
  # The mark for changed lines comes from the merge base, not from the finding.
  _evidence run-1 c1 semgrep "[$(_sg a.py 130 | jq -c 'del(.in_diff)'),$(_sg a.py 358 | jq -c 'del(.in_diff)')]"
  _register
  cmp "$REG" "$TEST_TMP/before.yaml"
  [ "$(_state "$id")" = "resolved" ]
}

@test "a resolved finding that is still there in a new commit or run is open again as a new entry" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130)]"
  _register
  _resolve RF-1 "repaired"
  _evidence run-1 c2 semgrep "[$(_sg a.py 130)]"
  _register
  [ "$(_state RF-2)" = "open" ]
  _evidence run-2 c2 semgrep "[$(_sg a.py 130)]"
  _register
  [ "$(_state RF-3)" = "open" ]
  [ "$(_state RF-1)" = "resolved" ]
  [ "$(_verdict)" = "REQUEST_CHANGES" ]
}

@test "an entry of an older version counts for the finding it names, the others get their own" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130),$(_sg a.py 358)]"
  # Older versions gave all findings of one rule in one result file one entry.
  "$WRITE" add --story "$KEY" --defect "r1: bad at a.py:130" --type security --severity high --gate security-review \
    --evidence "scanner-first evidence: semgrep finding r1" --dedup-key "scanner:run-1:$(_sha "$EV/semgrep.json"):r1"
  _resolve RF-1 "a test value"
  _register
  [ "$(_entries)" -eq 2 ]
  [ "$(_state RF-1)" = "resolved" ]
  [ "$(_state "$(_id_of a.py:358)")" = "open" ]
  _register
  [ "$(_entries)" -eq 2 ]
  _counts 0 2
}

@test "a finding with only a text of several lines is registered once" {
  _evidence run-1 c1 other-tool '[{"severity":"high","message":"first line\nsecond: \"line\""}]'
  _register
  _register
  _counts 0 1
  [ "$(_entries)" -eq 1 ]
  _is_text $'first line\nsecond: "line"'
}

@test "two equal findings of one scan share one entry and are counted so" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130),$(_sg a.py 130)]"
  _register
  _counts 1 1
  [ "$(_entries)" -eq 1 ]
}

@test "two findings are one only when tool, rule, file, line and commit are all equal" {
  local rule file line commit all n=0
  # Every rule, file and line in one report; the text says nothing of them.
  all="$(for rule in r1 r2; do for file in a.py b.py; do for line in 1 12; do
    jq -nc --arg r "$rule" --arg f "$file" --argjson l "$line" '{id:$r,severity:"low",message:"same text",path:$f,line:$l}'
  done; done; done | jq -sc .)"
  for commit in c1 c2; do
    _evidence run-1 "$commit" semgrep "$all" other-tool "$all"
    n=$((n + 16))
    _register
    [ "$(_entries)" -eq "$n" ] || { echo "$commit: $(_entries) entries, not $n"; return 1; }
    _register
    [ "$(_entries)" -eq "$n" ] || { echo "$commit again: $(_entries) entries, not $n"; return 1; }
    _counts 0 16
  done
  [ "$n" -eq 32 ]
  [ "$(yq '.entries[].defect' "$REG" | sort -u | tr '\n' ',')" = "same text at a.py:1,same text at a.py:12,same text at b.py:1,same text at b.py:12," ]
}

@test "a repeated advisory and a finding outside the story change are left out" {
  _evidence run-1 c1 osv-scanner '[{"id":"GHSA-1","package":"alpha","severity":"high","message":"bad"}]' \
    dep-audit '[{"id":"GHSA-1","package":"alpha","severity":"high","message":"again"},{"id":"GHSA-1","package":"beta","severity":"high","message":"other package"}]' \
    semgrep "[$(_sg a.py 5 | jq -c '.in_diff = false')]"
  _register
  [[ "$output" == *"skipped 1 pre-existing finding(s)"* ]] || false
  [ "$(_entries)" -eq 2 ]
  _has "alpha"; _has "other package"
}

@test "a register that cannot be read stops the step" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130)]"
  printf 'entries: [\n' > "$REG"
  run "$REGISTER" --story "$KEY" --manifest "$EV/evidence-manifest.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot be read"* ]] || false
  [ "$(cat "$REG")" = "entries: [" ]
}

# _adapter NAME REPORT EXIT — run an adapter with a stand-in tool that leaves
# this report, and print the findings.
_adapter() {
  mkdir -p "$TEST_TMP/bin" "$TEST_TMP/code"
  printf 'x\n' > "$TEST_TMP/code/conf.py"
  printf '%s' "$2" > "$TEST_TMP/report.json"
  cat > "$TEST_TMP/bin/$1" <<STUB
#!/usr/bin/env bash
out=""
while [ "\$#" -gt 0 ]; do case "\$1" in --report-path) out="\$2"; shift ;; --source) src="\$2"; shift ;; esac; shift; done
if [ -n "\$out" ]; then sed "s#SCAN_DIR#\$src#g" "$TEST_TMP/report.json" > "\$out"; else cat "$TEST_TMP/report.json"; fi
exit $3
STUB
  chmod +x "$TEST_TMP/bin/$1"
  printf 'conf.py\n' > "$TEST_TMP/list"
  (cd "$TEST_TMP/code" && PATH="$TEST_TMP/bin:$PATH" bash "$PLUGIN_DIR/scripts/adapters/$1/run.sh" --input "$TEST_TMP/list" --output "$TEST_TMP/out.json") >/dev/null 2>&1
  jq -c '.findings' "$TEST_TMP/out.json"
}

@test "gitleaks findings name file and line, hold no secret and no temporary folder" {
  local first second secret="top""secret""value"
  local leak='{"RuleID":"pat","Description":"d","Match":"'$secret'","Secret":"'$secret'"'
  local report="[$leak,\"File\":\"SCAN_DIR/conf.py\",\"SymlinkFile\":\"\",\"StartLine\":2},$leak,\"File\":\"/real/conf.py\",\"SymlinkFile\":\"SCAN_DIR/conf.py\",\"StartLine\":14}]"
  first="$(_adapter gitleaks "$report" 1)"
  second="$(_adapter gitleaks "$report" 1)"
  [ "$(jq -r '.[].message' <<< "$first")" = $'pat in conf.py:2 (redacted)\npat in conf.py:14 (redacted)' ] || { echo "$first"; return 1; }
  [ "$first" = "$second" ]
  [ "$(jq -c '[.[] | has("path") or has("line")]' <<< "$first")" = "[false,false]" ]
  _evidence run-1 c1 gitleaks "$first"
  _register
  _has "conf.py:2 "; _has "conf.py:14 "
  run grep -c "$secret" "$REG"
  [ "$output" = "0" ]
}

@test "checkov findings name file and line" {
  local check='{"check_id":"CKV_1","name":"open port","file_path":"/main.tf"' found
  found="$(_adapter checkov "{\"check_type\":\"terraform\",\"results\":{\"failed_checks\":[$check,\"file_line_range\":[3,9]},$check,\"file_line_range\":[20,28]},$check}]},\"summary\":{\"failed\":3}}" 0)"
  [ "$(jq -r '.[].message' <<< "$found")" = $'CKV_1: open port in /main.tf:3\nCKV_1: open port in /main.tf:20\nCKV_1: open port in /main.tf' ] || { echo "$found"; return 1; }
  [ "$(jq -c '[.[] | has("path") or has("line")] | unique' <<< "$found")" = "[false]" ]
  _evidence run-1 c1 checkov "$found"
  _register
  [ "$(_entries)" -eq 3 ]
}
