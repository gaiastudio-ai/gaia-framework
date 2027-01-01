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

# _old_entry TOOL ID TEXT — the entry an older version wrote: one for all
# findings with this id in the result file, with the text of the first.
_old_entry() {
  "$WRITE" add --story "$KEY" --defect "$3" --type security --severity high --gate security-review \
    --evidence "scanner-first evidence: $1 finding $2" --dedup-key "scanner:run-1:$(_sha "$EV/$1.json"):$2"
}

@test "an entry of an older version counts for one finding only, also when the texts are equal" {
  local pair found
  # The tool says the same of both; only the package, the file or the rule
  # differs. Behind the bar: the id in the key of the old entry.
  for pair in '[{"id":"GHSA-1","package":"alpha"},{"id":"GHSA-1","package":"beta"}]|GHSA-1' \
    '[{"file":"a.jar","line":0,"rule":"CVE-1"},{"file":"b.jar","line":0,"rule":"CVE-1"}]|unknown' \
    '[{"file":"a.jar","line":0,"rule":"CVE-1"},{"file":"a.jar","line":0,"rule":"CVE-2"}]|unknown'; do
    rm -f "$REG"
    found="${pair%|*}"
    found="$(printf '%s' "$found" | jq -c 'map(. + {severity:"high",message:"bad"})')"
    _evidence run-1 c1 tool "$found"
    _old_entry tool "${pair##*|}" bad
    _resolve RF-1 "the first is not shipped"
    _register
    _counts 1 1
    [ "$(_entries)" -eq 2 ]
    [ "$(_state RF-1)" = "resolved" ]
    [ "$(_state RF-2)" = "open" ]
    [ "$(_verdict)" = "REQUEST_CHANGES" ]
    _register
    _counts 0 2
    [ "$(_entries)" -eq 2 ]
  done
}

@test "an entry of an older version stays with the same finding after a run that was cut off" {
  local a='{"id":"GHSA-1","package":"alpha","severity":"high","message":"bad"}' b='{"id":"GHSA-1","package":"beta","severity":"high","message":"bad"}' key
  # Equal findings share the old entry. The first has an entry of its own too,
  # as a run that was cut off could leave it; the old one is not free for beta.
  _evidence run-1 c1 osv-scanner "[$a,$a]"
  _register
  _resolve RF-1 "not shipped"
  key="$(yq '.entries[0].dedup_key' "$REG")"
  _evidence run-1 c1 osv-scanner "[$a,$a,$b]"
  _old_entry osv-scanner GHSA-1 bad
  _resolve RF-2 "not shipped"
  _register
  _counts 1 2
  [ "$(yq '.entries[0].dedup_key' "$REG")" = "$key" ]
  [ "$(_state "$(_id_of beta)")" = "open" ]
  # Without that entry the old one counts for both equal findings.
  rm -f "$REG"
  _old_entry osv-scanner GHSA-1 bad
  _register
  _counts 1 2
}

@test "an entry of an older version does not pass to the next finding when its own is left out now" {
  local a='{"id":"GHSA-1","package":"alpha","severity":"high","message":"bad"}' b='{"id":"GHSA-1","package":"beta","severity":"high","message":"bad"}'
  _evidence run-1 c1 dep-audit "[$a,$b]" osv-scanner "[$a]"
  _old_entry dep-audit GHSA-1 bad
  _resolve RF-1 "alpha is not shipped"
  _register
  # alpha comes from osv-scanner now, and beta was never looked at.
  _has "[package alpha]"; _has "[package beta]"
  [ "$(_entries)" -eq 3 ]
  # The other way round: the entry was written for beta, because osv-scanner had
  # alpha. Without osv-scanner it does not count for alpha.
  rm -f "$REG"
  _evidence run-1 c1 dep-audit "[$a,${b/bad/worse}]"
  _old_entry dep-audit GHSA-1 worse
  _register
  _has "bad [package alpha]"
}

@test "an entry of an older version is not taken for a finding outside the story change" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130 | jq -c '.in_diff = false | .message = "bad"'),$(_sg a.py 358 | jq -c '.message = "bad"'),$(_sg b.py 1 | jq -c '.message = "bad"')]"
  _old_entry semgrep r1 bad
  _register
  _counts 1 1
  [[ "$output" == *"skipped 1 pre-existing finding(s)"* ]] || false
  _has "b.py:1"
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
  _counts 2 0
  [ "$(_entries)" -eq 2 ]
  _has "alpha"; _has "other package"
}

@test "the place is named unless the text ends by naming it" {
  _evidence run-1 c1 tool '[{"id":"r1","severity":"high","message":"bad at lib/a.py:1","path":"a.py","line":1},{"id":"r1","severity":"high","message":"bad at a.py:1","path":"a.py","line":1},{"id":"r1","severity":"high","message":"a.py:1","path":"a.py","line":1}]'
  _register
  [ "$(_entries)" -eq 3 ]
  _is_text "bad at lib/a.py:1 at a.py:1"; _is_text "bad at a.py:1"; _is_text "a.py:1"
}

@test "severities reach the register, an unknown one as low" {
  _evidence run-1 c1 tool '[{"id":"a","severity":"critical","message":"a"},{"id":"b","severity":"high","message":"b"},{"id":"c","severity":"medium","message":"c"},{"id":"d","severity":"info","message":"d"},{"id":"e","message":"e"}]'
  _register
  [ "$(yq '.entries[] | .defect + "=" + .severity' "$REG" | tr '\n' ',')" = "a=critical,b=high,c=medium,d=low,e=medium," ]
}

@test "without a commit the result file tells two scans apart" {
  _evidence run-1 "" semgrep "[$(_sg a.py 130)]"
  _register
  _register
  _counts 0 1
  RAW="other code" _evidence run-1 "" semgrep "[$(_sg a.py 130)]"
  _register
  _counts 1 0
  [ "$(_entries)" -eq 2 ]
}

@test "incomplete evidence is not registered and ends with 2" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130)]"
  jq -c '.complete = false' "$EV/evidence-manifest.json" > "$EV/m" && mv "$EV/m" "$EV/evidence-manifest.json"
  run "$REGISTER" --story "$KEY" --manifest "$EV/evidence-manifest.json"
  [ "$status" -eq 2 ]
  [ ! -e "$REG" ]
}

@test "findings that cannot be read stop the step" {
  _evidence run-1 c1 semgrep '["no finding"]'
  run "$REGISTER" --story "$KEY" --manifest "$EV/evidence-manifest.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the findings of semgrep cannot be read"* ]] || false
  [ ! -e "$REG" ]
}

@test "a failed write stops the step, and the writer does not read the findings" {
  local tree="$TEST_TMP/tree"
  mkdir -p "$tree/review-common/security"
  cp "$REGISTER" "$tree/review-common/security/"
  printf '#!/usr/bin/env bash\necho "%s"\n' "$REG" > "$tree/resolve-review-report-path.sh"
  # This writer reads its input and refuses the second finding.
  cat > "$tree/review-common/register-write.sh" <<STUB
#!/usr/bin/env bash
cat >> "$TEST_TMP/stdin"
echo call >> "$TEST_TMP/calls"
[ "\$(grep -c call "$TEST_TMP/calls")" -ne 2 ]
STUB
  chmod +x "$tree/resolve-review-report-path.sh" "$tree/review-common/register-write.sh"
  _evidence run-1 c1 semgrep "[$(_sg a.py 1),$(_sg a.py 2),$(_sg a.py 3)]"
  run "$tree/review-common/security/$(basename "$REGISTER")" --story "$KEY" --manifest "$EV/evidence-manifest.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed for semgrep finding r1"* ]] || false
  [ "$(grep -c call "$TEST_TMP/calls")" -eq 2 ]
  [ ! -s "$TEST_TMP/stdin" ]
}

@test "a register that cannot be read stops the step" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130)]"
  printf 'entries: [\n' > "$REG"
  run "$REGISTER" --story "$KEY" --manifest "$EV/evidence-manifest.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot be read"* ]] || false
  [ "$(cat "$REG")" = "entries: [" ]
}

# _adapter NAME REPORT EXIT [PROFILE [FILE]...] — run an adapter with a stand-in
# tool that leaves this report, and print the findings. SCAN_DIR in the report
# stands for the folder that gitleaks is told to scan. With the profile
# "container" a stand-in for docker starts the tool.
_adapter() {
  local name="$1" report="$2" code="$3" profile="${4:-subprocess}" file rc=0
  [ "$#" -lt 4 ] || shift
  shift 3
  [ "$#" -gt 0 ] || set -- conf.py
  mkdir -p "$TEST_TMP/bin" "$TEST_TMP/code"
  rm -f "$TEST_TMP/out.json"
  : > "$TEST_TMP/list"
  for file in "$@"; do
    mkdir -p "$(dirname "$TEST_TMP/code/$file")"
    printf 'x\n' > "$TEST_TMP/code/$file"
    printf '%s\n' "$file" >> "$TEST_TMP/list"
  done
  printf '%s' "$report" > "$TEST_TMP/report.json"
  cat > "$TEST_TMP/bin/$name" <<STUB
#!/usr/bin/env bash
out=""
while [ "\$#" -gt 0 ]; do case "\$1" in --report-path) out="\$2"; shift ;; --source) src="\$(cd "\$2" 2>/dev/null && pwd || echo "\$2")"; shift ;; esac; shift; done
if [ -n "\$out" ]; then sed "s#SCAN_DIR#\$src#g" "$TEST_TMP/report.json" > "\$out"; else cat "$TEST_TMP/report.json"; fi
exit $code
STUB
  # docker: the folder mounted on /out takes the report; the tool is started
  # with its own arguments. The dependency check writes its report there itself.
  cat > "$TEST_TMP/bin/docker" <<STUB
#!/usr/bin/env bash
out=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -v) case "\$2" in *:/out) out="\${2%:/out}" ;; esac; shift ;;
    $name) break ;;
    --scan) cp "$TEST_TMP/report.json" "\$out/dependency-check-report.json"; exit $code ;;
  esac
  shift
done
args=()
for a in "\$@"; do case "\$a" in /out/*) a="\$out/\${a#/out/}" ;; esac; args+=("\$a"); done
exec "\${args[@]}"
STUB
  chmod +x "$TEST_TMP/bin/$name" "$TEST_TMP/bin/docker"
  (cd "$TEST_TMP/code" && PATH="$TEST_TMP/bin:$PATH" bash "$PLUGIN_DIR/scripts/adapters/$name/run.sh" --input "$TEST_TMP/list" \
    --output "$TEST_TMP/out.json" --runtime-profile "$profile" ${CONFIG:+--config "$CONFIG"}) >"$TEST_TMP/adapter.log" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || { echo "$name ended with $rc: $(cat "$TEST_TMP/adapter.log")" >&2; return 1; }
  jq -ce '.findings' "$TEST_TMP/out.json"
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

@test "gitleaks cuts off the folder of this scan and no project folder" {
  local one found name
  # A project can have folders that are named like the scan folder or /workspace.
  one() { printf '{"RuleID":"pat","File":"%s","SymlinkFile":"%s","StartLine":2}' "$1" "$2"; }
  found="$(_adapter gitleaks "[$(one SCAN_DIR/conf.py ""),$(one /r/x SCAN_DIR/tests/gitleaks-scan-fixtures/conf.py),$(one /r/y SCAN_DIR/workspace/conf.py),$(one /workspace/conf.py "")]" 1 \
    subprocess conf.py tests/gitleaks-scan-fixtures/conf.py workspace/conf.py)"
  [ "$(jq -r '.[].message' <<< "$found")" = $'pat in conf.py:2 (redacted)\npat in tests/gitleaks-scan-fixtures/conf.py:2 (redacted)\npat in workspace/conf.py:2 (redacted)\npat in /workspace/conf.py:2 (redacted)' ] || { echo "$found"; return 1; }
  _evidence run-1 c1 gitleaks "$found"
  _register
  [ "$(_entries)" -eq 4 ]
  # In the container the project lies in /workspace.
  found="$(_adapter gitleaks "[$(one /workspace/conf.py ""),$(one /workspace/tests/gitleaks-scan-fixtures/conf.py ""),$(one /workspace/workspace/conf.py "")]" 1 container)"
  [ "$(jq -r '.[].message' <<< "$found")" = $'pat in conf.py:2 (redacted)\npat in tests/gitleaks-scan-fixtures/conf.py:2 (redacted)\npat in workspace/conf.py:2 (redacted)' ] || { echo "$found"; return 1; }
}

@test "gitleaks names the same file when TMPDIR is written in another way" {
  local found dir
  mkdir -p "$TEST_TMP/t m/real"; ln -s real "$TEST_TMP/t m/link"
  # The stand-in reports clean paths, as gitleaks does.
  for dir in "$TEST_TMP/t m/real" "$TEST_TMP/t m//real/" "$TEST_TMP/t m/./real" "$TEST_TMP/t m/link"; do
    found="$(export TMPDIR="$dir"; _adapter gitleaks '[{"RuleID":"pat","File":"SCAN_DIR/conf.py","StartLine":2}]' 1)"
    [ "$(jq -r '.[].message' <<< "$found")" = "pat in conf.py:2 (redacted)" ] || { echo "$dir: $found"; return 1; }
  done
}

@test "semgrep cuts off /workspace only when it ran in the container" {
  local found report
  report='{"results":[{"check_id":"r1","path":"/workspace/a.py","start":{"line":3},"end":{"line":3},"extra":{"severity":"ERROR","message":"bad"}}],"errors":[]}'
  found="$(_adapter semgrep "$report" 0)"
  [ "$(jq -r '.[] | .path, .message' <<< "$found")" = $'/workspace/a.py\nr1: bad at /workspace/a.py:3' ] || { echo "$found"; return 1; }
  found="$(CONFIG=rules.yml _adapter semgrep "$report" 0 container)"
  [ "$(jq -r '.[] | .path, .message' <<< "$found")" = $'a.py\nr1: bad at a.py:3' ] || { echo "$found"; return 1; }
}

@test "the dependency check names the folder of a file, so equal names have their own entries" {
  local cve='"vulnerabilities":[{"name":"CVE-1","description":"bad parser","cvssv3":{"baseSeverity":"HIGH"}}]' found
  found="$(_adapter owasp-dependency-check "{\"dependencies\":[{\"fileName\":\"lib.jar\",\"filePath\":\"/src/a/lib.jar\",$cve},{\"fileName\":\"lib.jar\",\"filePath\":\"/src/src/b/lib.jar\",$cve},{\"fileName\":\"app.war: x.jar\",\"filePath\":\"/src/app.war/x.jar\",$cve},{\"fileName\":\"old.jar\",$cve}]}" 0 container)"
  [ "$(jq -r '.[].file' <<< "$found")" = $'a/lib.jar\nsrc/b/lib.jar\napp.war/x.jar (app.war: x.jar)\nold.jar' ] || { echo "$found"; return 1; }
  _evidence run-1 c1 owasp-dependency-check "$found"
  _register
  [ "$(_entries)" -eq 4 ]
  _is_text "bad parser at a/lib.jar"; _is_text "bad parser at src/b/lib.jar"
}

@test "checkov names the whole path of a file when the report holds it" {
  local found check='"check_id":"CKV_1","name":"open port","file_path":"/main.tf","file_line_range":[3,9]'
  local report="{\"results\":{\"failed_checks\":[{$check,\"repo_file_path\":\"/infra/a/main.tf\"},{$check,\"repo_file_path\":\"/workspace/b/main.tf\"},{$check,\"repo_file_path\":null}]}}"
  found="$(_adapter checkov "$report" 0)"
  [ "$(jq -r '.[].message' <<< "$found")" = $'CKV_1: open port in /infra/a/main.tf:3\nCKV_1: open port in /workspace/b/main.tf:3\nCKV_1: open port in /main.tf:3' ] || { echo "$found"; return 1; }
  found="$(_adapter checkov "$report" 0 container)"
  [ "$(jq -r '.[1].message' <<< "$found")" = "CKV_1: open port in /b/main.tf:3" ] || { echo "$found"; return 1; }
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
