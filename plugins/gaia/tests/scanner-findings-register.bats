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
  # A value of the caller must not reach the scripts.
  unset FIRST RAW IMPLEMENTATION_ARTIFACTS ODC_PROJECT_ROOT ODC_DATA_DIR CONFIG GAIA_SCANNER_RECORD_OUT GAIA_SCANNER_REPORT_LIB GAIA_DEP_AUDIT_FINDINGS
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
  # The first finding has an entry of its own too, as a run that was cut off
  # could leave it; the old one is not free for beta.
  _evidence run-1 c1 osv-scanner "[$a]"
  _register
  _resolve RF-1 "not shipped"
  key="$(yq '.entries[0].dedup_key' "$REG")"
  _evidence run-1 c1 osv-scanner "[$a,$b]"
  _old_entry osv-scanner GHSA-1 bad
  _resolve RF-2 "not shipped"
  _register
  _counts 1 1
  [ "$(yq '.entries[0].dedup_key' "$REG")" = "$key" ]
  [ "$(_state "$(_id_of beta)")" = "open" ]
  # The old one counts for one of two equal findings.
  rm -f "$REG"
  _evidence run-1 c1 osv-scanner "[$a,$a]"
  _old_entry osv-scanner GHSA-1 bad
  _resolve RF-1 "not shipped"
  _register
  _counts 1 1
  [ "$(_verdict)" = "REQUEST_CHANGES" ]
}

@test "an entry of an older version does not count when the run has gone on to another commit" {
  _evidence run-1 c2 semgrep "[$(_sg a.py 130)]"
  _old_entry semgrep r1 "r1: bad at a.py:130"
  _resolve RF-1 "repaired"
  jq -c '.older_entries = true' "$EV/evidence-manifest.json" > "$EV/m" && cp "$EV/m" "$EV/evidence-manifest.json"
  _register
  _counts 0 1
  jq -c '.older_entries = false' "$EV/m" > "$EV/evidence-manifest.json"
  _register
  _counts 1 0
  [ "$(_state RF-2)" = "open" ]
  [ "$(_verdict)" = "REQUEST_CHANGES" ]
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

@test "two equal findings of one scan have two entries, and the second names its number" {
  # A tool can write two files in the same way, and then nobody has looked at
  # the second one.
  _evidence run-1 c1 semgrep "[$(_sg a.py 130),$(_sg b.py 1),$(_sg a.py 130 | jq -c 'to_entries | reverse | from_entries')]"
  _register
  _counts 3 0
  _is_text "r1: bad at a.py:130"; _is_text "r1: bad at a.py:130 (number 2 of equal findings)"
  _resolve "$(_id_of a.py:130)" "looked at"; _resolve "$(_id_of b.py:1)" "looked at"
  cp "$REG" "$TEST_TMP/before.yaml"
  [ "$(_verdict)" = "REQUEST_CHANGES" ]
  _register
  _counts 0 3
  cmp "$REG" "$TEST_TMP/before.yaml"
  # One outside the story change is not counted.
  rm -f "$REG"
  _evidence run-1 c1 semgrep "[$(_sg a.py 130 | jq -c '.in_diff = false'),$(_sg a.py 130)]"
  _register
  _counts 1 0
  _is_text "r1: bad at a.py:130"
}

@test "only adapters that ran are registered, and nothing when the scanners are turned off" {
  _evidence run-1 c1 semgrep "[$(_sg a.py 130)]" other-tool "[$(_sg b.py 1)]"
  cp "$EV/evidence-manifest.json" "$EV/good"
  jq -c '.adapters[0].state = "ran_and_errored"' "$EV/good" > "$EV/evidence-manifest.json"
  _register
  _counts 1 0
  _is_text "r1: bad at b.py:1"
  rm -f "$REG"
  jq -c '.enabled = false' "$EV/good" > "$EV/evidence-manifest.json"
  _register
  [ ! -e "$REG" ]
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
# "container" a stand-in for docker starts the tool. The file named in GONE is
# listed but not there; cppcheck prints SAYS.
_adapter() {
  local name="$1" report="$2" code="$3" profile="${4:-subprocess}" file rc=0
  [ "$#" -lt 4 ] || shift
  shift 3
  [ "$#" -gt 0 ] || { [ "$name" = cppcheck ] && set -- a.c || set -- conf.py; }
  mkdir -p "$TEST_TMP/bin" "$TEST_TMP/code"
  rm -f "$TEST_TMP/out.json"
  : > "$TEST_TMP/list"
  for file in "$@"; do
    printf '%s\n' "$file" >> "$TEST_TMP/list"
    file="${file#"$TEST_TMP/code/"}"
    mkdir -p "$(dirname "$TEST_TMP/code/$file")"
    # A lock file without packages, so none is missing in the report.
    case "$file" in
      *package-lock.json) printf '{"lockfileVersion":3,"packages":{}}\n' ;;
      *) printf 'x\n' ;;
    esac > "$TEST_TMP/code/$file"
    [ "$file" != "${GONE:-}" ] || rm "$TEST_TMP/code/$file"
  done
  printf '%s' "$report" > "$TEST_TMP/report.json"
  cat > "$TEST_TMP/bin/$name" <<STUB
#!/usr/bin/env bash
out=""
printf '%s\n' "\$@" > "$TEST_TMP/asked"
if [ $name = cppcheck ]; then
  # What the real tool refuses, what it passes over without a message, and where
  # it leaves its report. A std.cfg in the folder it is started in is used.
  case " \$* " in *" -- "*) echo 'cppcheck: error: unrecognized command line option: "--".'; exit 1 ;; esac
  case " \$* " in *" --xml "*) ;; *) echo "plain text" >&2; exit 0 ;; esac
  [ ! -e std.cfg ] || { echo '<results version="2"><errors></errors></results>' >&2; exit 0; }
  for a in "\$@"; do
    f="\$a"; case "\$a" in -*) continue ;; /workspace/*) f="$TEST_TMP/code/\${a#/workspace/}" ;; esac
    case "\$f" in *'\\'*) ;; *) [ ! -f "\$f" ] || { echo "Checking \$a ..."; echo "Checking \$a: X=1..."; echo "1/1 files checked 100% done"; } ;; esac
  done
  ${SAYS:+echo "$SAYS"}
  cat "$TEST_TMP/report.json" >&2; exit $code
fi
while [ "\$#" -gt 0 ]; do case "\$1" in --report-path) out="\$2"; shift ;; --source) src="\$(cd "\$2" 2>/dev/null && pwd || echo "\$2")"; shift ;; esac; shift; done
if [ -n "\$out" ]; then sed "s#SCAN_DIR#\$src#g" "$TEST_TMP/report.json" > "\$out"; else cat "$TEST_TMP/report.json"; fi
exit $code
STUB
  # docker: the folder mounted on /out takes the report; the tool is started
  # with its own arguments. The dependency check writes its report there itself.
  cat > "$TEST_TMP/bin/docker" <<STUB
#!/usr/bin/env bash
out=""
# The image starts a tool in the folder of the project.
cd "$TEST_TMP/code"
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    -w) cd "\$2"; shift ;;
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

# _cpp LOCATION... — a cppcheck report: for each text an error nullPointer with
# these location tags, behind the errors in FIRST.
_cpp() {
  local place
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<results version="2">\n    <cppcheck version="2.13.0"/>\n    <errors>\n%s' "${FIRST:-}"
  for place in "$@"; do
    printf '        <error id="nullPointer" severity="error" msg="Null pointer dereference: p" verbose="long" cwe="476" file0="x.c">\n%s\n            <symbol>p</symbol>\n        </error>\n' "$place"
  done
  printf '    </errors>\n</results>\n'
}
_at() { printf '<location file="%s" line="%s" column="4" info="Null pointer"/>' "$1" "$2"; }
_messages() { jq -r '.[].message' <<< "$1"; }

@test "two findings that differ only in place, version or package have two entries, with every adapter that gives findings" {
  local cve='"vulnerabilities":[{"name":"r1","description":"bad"}]' osv='"vulnerabilities":[{"id":"r1","summary":"bad"}]' sg='"check_id":"r1","extra":{"severity":"ERROR","message":"bad"}'
  local files name code report profile found n=0
  while IFS='|' read -r name code report; do
    [ -n "$name" ] || continue
    case "$name" in cppcheck) report="$(eval "$report")" ;; esac
    for profile in subprocess container; do
      rm -f "$REG"
      # In the container semgrep needs a rule file.
      files=(package-lock.json)
      [ "$name" != cppcheck ] || files=(src/a.c)
      [[ "$report" != *web/* ]] || files+=(web/package-lock.json)
      found="$(CONFIG="$([ "$name" != semgrep ] || echo rules.yml)" _adapter "$name" "$report" "$code" "$profile" "${files[@]}")" || return 1
      _evidence run-1 c1 "$name" "$found"
      _register
      [ "$(_entries)" -eq 2 ] || { echo "$name $profile: $(_entries) entries: $found"; return 1; }
      [ "$(yq '.entries[].defect' "$REG" | sort -u | wc -l)" -eq 2 ] || { echo "$name $profile: the texts are equal: $found"; return 1; }
      # A number would mean that the adapter lost what tells them apart.
      ! grep -q 'of equal findings' "$REG" || { echo "$name $profile: the findings are equal: $found"; return 1; }
      _resolve RF-1 "looked at"
      _register
      [ "$(_state RF-2)" = "open" ]
      n=$((n + 1))
    done
  done <<REPORTS
cppcheck|0|_cpp "\$(_at src/a.c 3)" "\$(_at src/b.c 3)"
cppcheck|0|_cpp "\$(_at src/a.c 3)" "\$(_at src/a.c 70)"
osv-scanner|1|{"results":[{"source":{"path":"package-lock.json"},"packages":[{"package":{"name":"lodash","version":"4.17.1"},$osv},{"package":{"name":"lodash","version":"4.17.20"},$osv}]}]}
osv-scanner|1|{"results":[{"source":{"path":"package-lock.json"},"packages":[{"package":{"name":"lodash","version":"4.17.1"},$osv}]},{"source":{"path":"web/package-lock.json"},"packages":[{"package":{"name":"lodash","version":"4.17.1"},$osv}]}]}
osv-scanner|1|{"results":[{"source":{"path":"package-lock.json"},"packages":[{"package":{"name":"","commit":"abc1"},$osv},{"package":{"name":"","commit":"abc2"},$osv}]}]}
owasp-dependency-check|0|{"dependencies":[{"fileName":"x","filePath":"/src/p","packages":[{"id":"pkg:npm/x@1"}],$cve},{"fileName":"x","filePath":"/src/p","packages":[{"id":"pkg:npm/x@2"}],$cve}]}
owasp-dependency-check|0|{"dependencies":[{"fileName":"x","filePath":"/src/a/x",$cve},{"fileName":"x","filePath":"/src/b/x",$cve}]}
semgrep|0|{"results":[{$sg,"path":"a.py","start":{"line":3}},{$sg,"path":"a.py","start":{"line":9}}],"errors":[]}
gitleaks|1|[{"RuleID":"r1","File":"a.py","StartLine":3},{"RuleID":"r1","File":"b.py","StartLine":3}]
REPORTS
  [ "$n" -eq 18 ]
}

@test "a cppcheck finding names the first place, with the signs as they are, and keeps its severity" {
  local found report
  report="$(FIRST='<error id="r2" severity="warning" msg="&apos;x&apos; &lt;y&gt; &quot;\s&quot; &amp;lt; end"/><error id="r3" severity="style" msg="run > all"></error>' \
    _cpp "$(_at 'src/a &amp; b.c' 3)
            $(_at src/cause.c 2)" "$(_at src/whole.c 0)" "")"
  found="$(_adapter cppcheck "$report" 0)"
  [ "$(_messages "$found")" = $'\'x\' <y> "\\s" &lt; end\nrun > all\nNull pointer dereference: p at src/a & b.c:3\nNull pointer dereference: p at src/whole.c\nNull pointer dereference: p' ] || { echo "$found"; return 1; }
  [ "$(jq -c '[.[].severity]' <<< "$found")" = '["medium","low","high","high","high"]' ]
  # Without these fields a finding counts also on a line the story did not change.
  [ "$(jq -c '[.[] | has("path") or has("line")] | unique' <<< "$found")" = "[false]" ]
}

@test "cppcheck cuts off /workspace only when it ran in the container, and a note of docker does no harm" {
  local found report
  report="WARNING: image <none> is for another platform
$(_cpp "$(_at /workspace/a.c 3)" "$(_at /workspace/workspace/a.c 3)" "$(_at /opt/workspace/a.h 3)")"
  report="${report/<results/note \"<b\" </error> <results}"
  found="$(_adapter cppcheck "$report" 0)"
  [ "$(_messages "$found")" = $'Null pointer dereference: p at /workspace/a.c:3\nNull pointer dereference: p at /workspace/workspace/a.c:3\nNull pointer dereference: p at /opt/workspace/a.h:3' ] || { echo "$found"; return 1; }
  found="$(_adapter cppcheck "$report" 0 container a.c ./-b.c)"
  [ "$(_messages "$found")" = $'Null pointer dereference: p at a.c:3\nNull pointer dereference: p at workspace/a.c:3\nNull pointer dereference: p at /opt/workspace/a.h:3' ] || { echo "$found"; return 1; }
  grep -qx '/workspace/-b.c' "$TEST_TMP/asked"
}

@test "cppcheck gets a name that starts with a dash as a file, and bytes that are no UTF-8 stay apart" {
  local found
  found="$(_adapter cppcheck "$(_cpp "$(_at "$(printf 'b\377.c')" 1)" "$(_at "$(printf 'b\376.c')" 1)")" 0 subprocess -dash.c)"
  grep -qxF -- "$TEST_TMP/code/-dash.c" "$TEST_TMP/asked"
  [ "$(_messages "$found")" = $'Null pointer dereference: p at b\\377.c:1\nNull pointer dereference: p at b\\376.c:1' ] || { echo "$found"; return 1; }
  found="$(_adapter cppcheck "$(_cpp "$(_at "$(printf '\303\244.c')" 1)")" 0)"
  [ "$(_messages "$found")" = $'Null pointer dereference: p at \303\244.c:1' ] || { echo "$found"; return 1; }
}

@test "a cppcheck report that cannot be read is a failed scan, never a clean one" {
  local good bad n=0
  good="$(_cpp "$(_at a.c 3)")"
  _adapter cppcheck "$(_cpp)" 0
  for bad in "" "no xml" "${good%</results>*}" "${good%</error>*}" "${good/id=\"nullPointer\"/id=\"\"}" "${good/ msg=/ text=}" \
    "${good/ severity=\"error\"/}" "${good/<\/error>/}" "${good/ line=\"3\"/ line=3}" "${good/<errors>/<errors></error>}" \
    "${good/<errors>/<errors><error id=\"r\" severity=\"error\" msg=\"open\">}" \
    "${good/<errors>/<errors><location file=\"b.c\" line=\"1\"/>}"; do
    run _adapter cppcheck "$bad" 0
    [ "$status" -ne 0 ] || { echo "passed: $bad"; return 1; }
    [ "$(jq -r '.status' "$TEST_TMP/out.json")" = "errored" ]
    [[ "$output" == *"no valid report"* ]] || { echo "$output"; return 1; }
    n=$((n + 1))
  done
  [ "$n" -eq 12 ]
  # A failed run stays failed, also with a good report, and names the exit code.
  run _adapter cppcheck "$good" 3
  [ "$status" -ne 0 ]
  [[ "$output" == *"cppcheck: exit 3"* ]] || false
  [ "$(jq -r '.findings | length' "$TEST_TMP/out.json")" = "1" ]
}

@test "cppcheck gets only C and C++ files, and no library file of the project" {
  local found profile root more
  for profile in subprocess container; do
    root="$TEST_TMP/code"; more="$root/d.cpp"; [ "$profile" = subprocess ] || { root=/workspace; more=d.cpp; }
    found="$(_adapter cppcheck "$(_cpp "$(_at "$root/src/a.c" 3)")" 0 "$profile" README.md std.cfg src/a.c run.sh b.hh c.yaml x.C "$more" notc)"
    # With the std.cfg of the project the stand-in finds nothing.
    [ "$(_messages "$found")" = "Null pointer dereference: p at src/a.c:3" ] || { echo "$profile: $found"; return 1; }
    [ "$(grep -v '^-' "$TEST_TMP/asked" | tr '\n' ' ')" = "$root/src/a.c $root/b.hh $root/x.C $root/d.cpp " ] || { cat "$TEST_TMP/asked"; return 1; }
    rm -f "$TEST_TMP/asked"
    [ "$(_adapter cppcheck "$(_cpp)" 0 "$profile" README.md run.sh)" = "[]" ]
    [ "$(jq -r .status "$TEST_TMP/out.json")" = "not_applicable" ]
    [ ! -e "$TEST_TMP/asked" ]
  done
}

@test "a C file that cppcheck did not open makes the scan a failed one and is named" {
  local profile
  for profile in subprocess container; do
    run _adapter cppcheck "$(_cpp)" 0 "$profile" a.c 'sub/back\slash.c'
    [ "$status" -ne 0 ]
    [[ "$output" == *'files not scanned: 1 (sub/back\slash.c)'* ]] || { echo "$output"; return 1; }
    [ "$(jq -r .status "$TEST_TMP/out.json")" = "errored" ]
    GONE=gone.c run _adapter cppcheck "$(_cpp)" 0 "$profile" a.c gone.c
    [ "$status" -ne 0 ]
    [[ "$output" == *'files not scanned: 1 (gone.c)'* ]] || { echo "$output"; return 1; }
  done
}

@test "cppcheck: last line without an end, a missing tool, and the reason in the evidence" {
  local record="$TEST_TMP/record"
  _adapter cppcheck "$(_cpp)" 0 subprocess a.c b.c
  printf 'a.c\nb.c' > "$TEST_TMP/list"
  (cd "$TEST_TMP/code" && PATH="$TEST_TMP/bin:$PATH" bash "$PLUGIN_DIR/scripts/adapters/cppcheck/run.sh" --input "$TEST_TMP/list" --output "$TEST_TMP/out.json")
  grep -qx "$TEST_TMP/code/b.c" "$TEST_TMP/asked"
  [ "$(jq -r .raw "$TEST_TMP/out.json")" = "$(_cpp)" ]
  export GAIA_SCANNER_RECORD_OUT="$record"
  SAYS="cppcheck: error: no such option" run _adapter cppcheck "" 1
  [[ "$output" == *"no such option"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"Checking "* ]] || { echo "$output"; return 1; }
  [[ "$(jq -r .error.detail "$record")" == *"no such option"* ]] || { cat "$record"; return 1; }
  # Only the folders without the tool stay on the PATH.
  local p="" d rc=0
  while IFS= read -r d; do [ -x "$d/cppcheck" ] || p="${p:+$p:}$d"; done < <(printf '%s\n' "$PATH" | tr ':' '\n')
  (cd "$TEST_TMP/code" && PATH="$p" bash "$PLUGIN_DIR/scripts/adapters/cppcheck/run.sh" --input "$TEST_TMP/list" --output "$TEST_TMP/out.json") || rc=$?
  [ "$rc" -eq 127 ]
}

@test "a long cppcheck report is read to its end" {
  local found i report
  report="$(_cpp | sed '/<\/errors>/,$d'; for i in $(seq 1 3000); do printf '<error id="r" severity="error" msg="bad text number %s">\n<location file="src/a.c" line="%s"/>\n</error>\n' "$((i % 7))" "$i"; done; printf '</errors>\n</results>\n')"
  found="$(_adapter cppcheck "$report" 0)"
  [ "$(jq 'length, (map(.message) | unique | length)' <<< "$found" | tr '\n' ' ')" = "3000 3000 " ]
}

@test "an osv-scanner finding names version and lock file, as the list has it" {
  local found dir vuln='"vulnerabilities":[{"id":"GHSA-1","summary":"bad"}]'
  for dir in "$TEST_TMP/code/" /workspace/; do
    found="$(_adapter osv-scanner "{\"results\":[{\"source\":{\"path\":\"${dir}package-lock.json\"},\"packages\":[{\"package\":{\"name\":\"lodash\",\"version\":\"4.17.1\"},$vuln}]},{\"source\":{\"path\":\"${dir}web/package-lock.json\"},\"packages\":[{\"package\":{\"name\":\"lodash\",\"version\":\"4.17.20\"},$vuln}]}]}" 1 \
      "$([ "$dir" = /workspace/ ] && echo container || echo subprocess)" package-lock.json web/package-lock.json)"
    [ "$(jq -r '.[] | [.package, .version, .lockfile, .message] | join("|")' <<< "$found")" = $'lodash|4.17.1|package-lock.json|bad in package-lock.json\nlodash|4.17.20|web/package-lock.json|bad in web/package-lock.json' ] || { echo "$found"; return 1; }
    [ "$(jq -c '[.[] | has("path") or has("line")] | unique' <<< "$found")" = "[false]" ]
  done
  _evidence run-1 c1 osv-scanner "$found"
  _register
  _is_text "bad in package-lock.json [package lodash 4.17.1]"; _is_text "bad in web/package-lock.json [package lodash 4.17.20]"
  # Evidence whose text does not name the lock file: the entry still does, and only its own.
  rm -f "$REG"
  _evidence run-1 c1 osv-scanner '[{"id":"GHSA-1","package":"a","message":"bad","lockfile":"one/go.mod"},{"id":"GHSA-1","package":"a","message":"bad","lockfile":"t\u202ewo/go.mod"},{"id":"GHSA-1","package":"a","message":"bad"}]'
  _register
  [ "$(yq -o=json '.entries' "$REG" | jq -r '.[] | .evidence | if type == "array" then .[] else . end' | grep 'osv-scanner finding')" = $'scanner-first evidence: osv-scanner finding GHSA-1 in one/go.mod\nscanner-first evidence: osv-scanner finding GHSA-1 in t?wo/go.mod\nscanner-first evidence: osv-scanner finding GHSA-1' ] || { cat "$REG"; return 1; }
}

@test "findings that differ only in severity or in the last line have their own entries" {
  _evidence run-1 c1 semgrep "$(_sg a.py 3 | jq -c '[., (.severity = "medium"), (.end_line = 9), (.cwe = "CWE-1")]')"
  _register
  _counts 4 0
  [ "$(_entries)" -eq 4 ]
}

@test "each severity of semgrep, osv-scanner and cppcheck becomes the one of ours" {
  local found
  found="$(_adapter semgrep "$(jq -nc '{errors:[],results:[("ERROR","WARNING","INFO") as $s | {check_id:"r",path:"a.py",start:{line:1},extra:{severity:$s,message:"m"}}]}')" 0)"
  [ "$(jq -r 'map(.severity) | join(" ")' <<< "$found")" = "high medium low" ] || { echo "$found"; return 1; }
  found="$(_adapter osv-scanner "$(jq -nc '{results:[{source:{path:"package-lock.json"},packages:[{package:{name:"p",version:"1"},vulnerabilities:[("CRITICAL","HIGH","MODERATE","LOW",null) as $s | {id:"G",summary:"s",database_specific:{severity:$s}}]}]}]}')" 1 subprocess package-lock.json)"
  [ "$(jq -r 'map(.severity) | join(" ")' <<< "$found")" = "critical high medium low medium" ] || { echo "$found"; return 1; }
  found="$(_adapter cppcheck "<results version=\"2\"><errors>$(for s in error warning style performance portability information; do printf '<error id="r" severity="%s" msg="m"/>' "$s"; done)</errors></results>" 0)"
  [ "$(jq -r 'map(.severity) | join(" ")' <<< "$found")" = "high medium low low low low" ] || { echo "$found"; return 1; }
}

@test "only a real copy of an osv-scanner finding is left out" {
  # The same advisory and package; a line break or a colon joins nothing, another
  # version is kept, and a finding without an id is no copy.
  local copies='[{"id":"GHSA-1","package":"alpha"},{"id":"GHSA-1","package":"alpha","version":"1"}]'
  local others='[{"id":"no\nGHSA-1","package":"x\nalpha"},{"id":"GHSA-1\nalpha:GHSA-1","package":"alpha"},{"id":"b:GHSA-3","package":"a"},{"id":"GHSA-1","package":"alpha","version":"2"},{"package":""},{"id":"unknown","package":""},{"id":"GHSA-3","package":"alpha","version":"1"}]'
  _evidence run-1 c1 osv-scanner '[{"id":"GHSA-1","package":"alpha","version":"1","message":"osv"},{"id":"GHSA-3","package":"a:b","version":"1","message":"osv"},{"id":"unknown","package":"","message":"osv"}]' \
    dep-audit "$(jq -c 'map(.message = "copy")' <<< "$copies")" other-tool "$(jq -c 'to_entries | map(.value + {message:"other \(.key)"})' <<< "$others")"
  _register
  _counts 10 0
  run grep -c copy "$REG"
  [ "$output" = "0" ]
  # The dependency sub-routine drops the same ones.
  mkdir "$TEST_TMP/project"
  printf '{}\n' > "$TEST_TMP/project/package.json"
  GAIA_DEP_AUDIT_FINDINGS="$(jq -nc --argjson a "$copies" --argjson b "$others" '$a + $b')" run "$PLUGIN_DIR/scripts/review-common/security/dep-audit-subroutine.sh" --target "$TEST_TMP/project" --evidence-dir "$EV"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.findings | length' <<< "$output")" = "6" ] || { echo "$output"; return 1; }
}

@test "a very long text is registered in short form and keeps its place" {
  local long; long="$(printf '%0200000d' 0)"
  jq -nc --rawfile t <(printf '%s' "$long") '[("a","b") as $x | {id:"r1",severity:"high",message:($t + $x + $t + " at a.py:3"),path:"a.py",line:3}]' > "$TEST_TMP/long.json"
  _evidence run-1 c1 other '[]'
  jq -c --slurpfile f "$TEST_TMP/long.json" '.findings = $f[0]' "$EV/other.json" > "$EV/o" && mv "$EV/o" "$EV/other.json"
  _register
  _counts 2 0
  _register
  _counts 0 2
  [ "$(yq -o=json '.entries' "$REG" | jq -c '[.[].defect | length < 25000 and endswith(" at a.py:3") and contains("shortened, 400011 characters")]')" = "[true,true]" ]
}

@test "an empty path does not hide the file of a finding" {
  _evidence run-1 c1 tool '[{"id":"r1","severity":"high","message":"m","path":"","file":"b"}]'
  _register
  _is_text "m at b"
}
