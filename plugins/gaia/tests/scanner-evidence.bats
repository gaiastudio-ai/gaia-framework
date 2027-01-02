#!/usr/bin/env bats
# scanner-evidence.bats — scanner-first evidence collection tests.
#
# Tests the scanner-evidence.sh interface: manifest layout, fields, exit
# codes, set resolution, reuse, off switch, completeness, and error cases.

bats_require_minimum_version 1.5.0
load 'test_helper.bash'

# Shared repo template: built once per file, cloned per test via cp -r.
# This avoids the expensive git-init + git-clone + git-push per test.
setup_file() {
  _litter_snapshot_before
  export BATS_FILE_TMPDIR="${BATS_FILE_TMPDIR:-${BATS_TMPDIR:-/tmp}/scanner-ev-file-$$}"
  mkdir -p "$BATS_FILE_TMPDIR"
  _TMPL="$BATS_FILE_TMPDIR/template"
  mkdir -p "$_TMPL"

  # Template repo with origin/main.
  local bare_dir="$_TMPL/bare.git"
  git init --bare -q "$bare_dir"
  git clone -q "$bare_dir" "$_TMPL/repo"
  cd "$_TMPL/repo"
  mkdir -p src
  printf 'import os\n' > src/app.py
  git add -A && git -c user.email=a@b -c user.name=a commit -qm init
  git push -q origin HEAD:main 2>/dev/null
  git checkout -b feat-test -q
  printf 'import sys\n' >> src/app.py
  git add -A && git -c user.email=a@b -c user.name=a commit -qm "story change"
  cd - >/dev/null
}

teardown_file() {
  rm -rf "$BATS_FILE_TMPDIR" 2>/dev/null || true
  _litter_check_after
}

setup() {
  unset GAIA_CUSTOM_DIR GAIA_SCANNER_RECORD_OUT
  WORK_TMP="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/scanner-ev-$$-$BATS_TEST_NUMBER"
  mkdir -p "$WORK_TMP"

  BATS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  PLUGIN_DIR="$(cd "$BATS_DIR/.." && pwd)"
  SCANNER_EVIDENCE="$PLUGIN_DIR/scripts/review-common/security/scanner-evidence.sh"

  # Build a minimal story directory.
  STORY_DIR="$WORK_TMP/.gaia/artifacts/implementation-artifacts/epic-test/E999-S1-test-story"
  mkdir -p "$STORY_DIR"
  cat > "$STORY_DIR/story.md" <<'MD'
---
key: "E999-S1"
title: "test story"
status: in-progress
---
# test story
MD

  # Clone the template repo (filesystem copy, no git network ops).
  REPO_DIR="$WORK_TMP/repo"
  cp -r "$BATS_FILE_TMPDIR/template/repo" "$REPO_DIR"
  cp -r "$BATS_FILE_TMPDIR/template/bare.git" "$WORK_TMP/bare.git"
  # Fix the remote to point at the local copy.
  git -C "$REPO_DIR" remote set-url origin "$WORK_TMP/bare.git"

  # Config directory.
  CONFIG_DIR="$WORK_TMP/.gaia/config"
  mkdir -p "$CONFIG_DIR"
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
project_kind: web-app
ci_cd:
  promotion_chain:
    - id: main
      branch: main
YAML

  # Create stub adapter directory with adapters that exit 0.
  STUB_ADAPTERS="$WORK_TMP/adapters"
  _make_stub() {
    local name="$1" category="$2"
    local dir="$STUB_ADAPTERS/$name"
    mkdir -p "$dir"
    printf '{"provider":"%s","category":"%s","runtime-profile":"subprocess","default-timeout-seconds":10,"file-extensions":[],"scope":"project","description":"stub"}\n' \
      "$name" "$category" > "$dir/adapter.json"
    cat > "$dir/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
# The result names the scanner it stands in for, as a real one does.
frag="{\"name\":\"$(basename "$(dirname "$0")")\",\"status\":\"passed\",\"findings\":[]}"
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
exit 0
SH
    chmod +x "$dir/run.sh"
    # Fake binary.
    mkdir -p "$WORK_TMP/fakebin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_TMP/fakebin/$name"
    chmod +x "$WORK_TMP/fakebin/$name"
  }

  _make_stub semgrep sast
  _make_stub osv-scanner dep-audit

  export PROJECT_ROOT="$WORK_TMP"
  export PROJECT_PATH="$WORK_TMP"
  export CLAUDE_PROJECT_ROOT="$WORK_TMP"
  export PROJECT_CONFIG="$CONFIG_DIR/project-config.yaml"
  export BUILTIN_ADAPTERS_DIR="$STUB_ADAPTERS"
}

teardown() {
  rm -rf "$WORK_TMP" 2>/dev/null || true
}

# --- Evidence interface tests ---

@test "scanner evidence: manifest written with all required fields" {
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id r1 --repo "$REPO_DIR"

  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  [ -f "$manifest_path" ]

  jq -e '.version == 2' "$manifest_path"
  jq -e '.story == "E999-S1"' "$manifest_path"
  jq -e '.run_id == "r1"' "$manifest_path"
  jq -e '.enabled == true' "$manifest_path"
  jq -e '.complete == true' "$manifest_path"
  jq -e '.adapters | length > 0' "$manifest_path"
  jq -e '.adapters[0] | has("name", "category", "state", "failure_kind", "skip_reason", "fragment", "sha256")' "$manifest_path"
}

@test "scanner evidence: fragment file present and hash matches" {
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id r2 --repo "$REPO_DIR"

  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  local evidence_dir; evidence_dir="$(dirname "$manifest_path")"

  local frag_name frag_sha256
  while IFS=$'\t' read -r frag_name frag_sha256; do
    [ -n "$frag_name" ] || continue
    [ -f "$evidence_dir/$frag_name" ]
    local actual_sha; actual_sha="$(shasum -a 256 "$evidence_dir/$frag_name" | awk '{print $1}')"
    [ "$actual_sha" = "$frag_sha256" ]
  done < <(jq -r '.adapters[] | select(.fragment != null) | [.fragment, .sha256] | @tsv' "$manifest_path")
}

@test "scanner evidence: exit 0 on complete evidence" {
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id r3 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
}

# --- Off switch ---

@test "scanner evidence: off switch writes disabled manifest" {
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
review:
  scanner_first_enabled: false
YAML

  run "$SCANNER_EVIDENCE" --story E999-S1 --run-id off1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  [ -f "$manifest_path" ]
  jq -e '.enabled == false' "$manifest_path"
  jq -e '.complete == true' "$manifest_path"
  jq -e '.adapters | length == 0' "$manifest_path"
}

@test "scanner evidence: absent key means scanner-first is on" {
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
YAML

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id on1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  jq -e '.enabled == true' "$manifest_path"
}

@test "scanner evidence: string false does NOT turn scanner-first off" {
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
review:
  scanner_first_enabled: "false"
YAML

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id sf1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  jq -e '.enabled == true' "$manifest_path"
}

# --- Reuse ---

@test "scanner evidence: reuses complete evidence with matching head" {
  # Use a counter file to detect how many times the adapter runs.
  local counter="$WORK_TMP/call_count"
  printf '0\n' > "$counter"
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; *) shift ;; esac
done
c=\$(cat "$counter"); c=\$((c + 1)); printf '%s\n' "\$c" > "$counter"
frag='{"name":"semgrep","status":"passed","findings":[]}'
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
exit 0
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"
  cat > "$STUB_ADAPTERS/osv-scanner/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; *) shift ;; esac
done
c=\$(cat "$counter"); c=\$((c + 1)); printf '%s\n' "\$c" > "$counter"
frag='{"name":"osv-scanner","status":"passed","findings":[]}'
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
# Like the real adapter, it says what was scanned.
printf '{"error":null,"scan":{"lockfiles_scanned":["go.mod"],"lockfiles_not_counted":[]}}\n' > "\$GAIA_SCANNER_RECORD_OUT"
exit 0
SH
  chmod +x "$STUB_ADAPTERS/osv-scanner/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id reuse1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local count_after_first; count_after_first="$(cat "$counter")"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id reuse1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local count_after_second; count_after_second="$(cat "$counter")"

  # The second call should not have run the adapters again.
  [ "$count_after_first" = "$count_after_second" ]
}

# --- Caller errors ---

@test "scanner evidence: exit 1 on missing --story" {
  run "$SCANNER_EVIDENCE" --run-id x --repo "$REPO_DIR"
  [ "$status" -eq 1 ]
}

@test "scanner evidence: exit 1 on invalid run-id with path separator" {
  run "$SCANNER_EVIDENCE" --story E999-S1 --run-id "a/b" --repo "$REPO_DIR"
  [ "$status" -eq 1 ]
}

@test "scanner evidence: exit 1 on run-id with dot-dot" {
  run "$SCANNER_EVIDENCE" --story E999-S1 --run-id "a..b" --repo "$REPO_DIR"
  [ "$status" -eq 1 ]
}

# --- Provider validation ---

@test "scanner evidence: exit 1 on provider with path separator in config" {
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
tools:
  sast:
    provider: "../x"
YAML

  run "$SCANNER_EVIDENCE" --story E999-S1 --run-id bad1 --repo "$REPO_DIR"
  [ "$status" -eq 1 ]
}

@test "scanner evidence: exit 1 on provider containing slash" {
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
tools:
  sast:
    provider: semgrep/test
YAML

  run "$SCANNER_EVIDENCE" --story E999-S1 --run-id bad2 --repo "$REPO_DIR"
  [ "$status" -eq 1 ]
}

@test "scanner evidence: non-scanner provider does not drop default set" {
  # A linter (non-scanner category) should not suppress the default scanners.
  mkdir -p "$STUB_ADAPTERS/radon"
  printf '{"provider":"radon","category":"complexity","runtime-profile":"subprocess","default-timeout-seconds":10,"file-extensions":[".py"],"scope":"file","description":"linter"}\n' \
    > "$STUB_ADAPTERS/radon/adapter.json"

  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
tools:
  lint:
    provider: radon
YAML

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id set1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  # Should still have the default set (semgrep + osv-scanner), not empty.
  local adapter_count; adapter_count="$(jq '.adapters | length' "$manifest_path")"
  [ "$adapter_count" -eq 2 ]
}

# --- HALT on errored adapter ---

@test "scanner evidence: exit 2 when adapter errors" {
  # Make semgrep adapter exit 2 (errored).
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<'SH'
#!/usr/bin/env bash
echo "fatal error" >&2
exit 2
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id halt1 --repo "$REPO_DIR"
  [ "$status" -eq 2 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  jq -e '.complete == false' "$manifest_path"
}

# --- Fragment validation ---

@test "scanner evidence: available adapter with no fragment is incomplete" {
  # Adapter runs but writes no output file.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<'SH'
#!/usr/bin/env bash
# Intentionally writes nothing
exit 0
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id nofrag1 --repo "$REPO_DIR"
  [ "$status" -eq 2 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  jq -e '.complete == false' "$manifest_path"
}

# --- Concurrency ---

@test "scanner evidence: concurrent same-run-id calls do not clobber" {
  # Run 4 concurrent calls; none should exit 1 due to mv collision.
  local rc_file="$WORK_TMP/rc_results"
  : > "$rc_file"
  for j in 1 2 3 4; do
    (PATH="$WORK_TMP/fakebin:$PATH" \
      "$SCANNER_EVIDENCE" --story E999-S1 --run-id concurrent1 --repo "$REPO_DIR" >/dev/null 2>&1; echo $? >> "$rc_file") &
  done
  wait

  # All should succeed (exit 0), not fail due to temp file collision.
  local fail_count; fail_count="$(grep -c '^1$' "$rc_file" || true)"
  [ "$fail_count" -eq 0 ]
}

# --- Scanner findings register ---

@test "scanner evidence: findings from adapter fragment reach the register" {
  # Create a stub adapter that produces one high finding.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"semgrep","status":"passed","findings":[{"id":"test-rule-1","severity":"high","message":"hardcoded secret at src/app.py:10","source":"semgrep"}]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
exit 0
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id reg1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]

  # Check the register has an entry.
  local reg_path="$STORY_DIR/reviews/findings-register-E999-S1.yaml"
  [ -f "$reg_path" ]
  local entry_count; entry_count="$(yq '.entries | length' "$reg_path" 2>/dev/null)"
  [ "$entry_count" -ge 1 ]
  # The entry should reference the scanner finding.
  yq -e '.entries[0].defect | test("hardcoded secret")' "$reg_path"
  yq -e '.entries[0].severity == "high"' "$reg_path"
}

@test "scanner evidence: re-run with same evidence does not duplicate register entries" {
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"semgrep","status":"passed","findings":[{"id":"dup-rule","severity":"medium","message":"potential issue","source":"semgrep"}]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
exit 0
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  # First run.
  PATH="$WORK_TMP/fakebin:$PATH" \
    "$SCANNER_EVIDENCE" --story E999-S1 --run-id dup1 --repo "$REPO_DIR" >/dev/null 2>&1

  local reg_path="$STORY_DIR/reviews/findings-register-E999-S1.yaml"
  local count1; count1="$(yq '.entries | length' "$reg_path" 2>/dev/null)"

  # Force a re-collection by removing the manifest (simulating new head).
  rm -f "$STORY_DIR/scanner-evidence/dup1/evidence-manifest.json"

  # Second run with same evidence.
  PATH="$WORK_TMP/fakebin:$PATH" \
    "$SCANNER_EVIDENCE" --story E999-S1 --run-id dup1 --repo "$REPO_DIR" >/dev/null 2>&1

  local count2; count2="$(yq '.entries | length' "$reg_path" 2>/dev/null)"
  # Entry count should not increase (dedup by run_id + sha + finding_id).
  [ "$count1" -eq "$count2" ]
}

@test "scanner evidence: clean scan adds no register entries" {
  # Default stubs produce zero findings.
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id clean1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]

  # Register should not exist or have zero entries.
  local reg_path="$STORY_DIR/reviews/findings-register-E999-S1.yaml"
  if [ -f "$reg_path" ]; then
    local count; count="$(yq '.entries | length' "$reg_path" 2>/dev/null)"
    [ "$count" -eq 0 ]
  fi
}

# --- Findings on lines the story did not change ---

# _fake_semgrep_results <json>: a fake semgrep binary that prints the given
# semgrep --json results, so the real semgrep adapter maps them.
_fake_semgrep_results() {
  cp "$PLUGIN_DIR/scripts/adapters/semgrep/run.sh" "$STUB_ADAPTERS/semgrep/run.sh"
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"
  printf '%s' "$1" > "$WORK_TMP/semgrep-results.json"
  cat > "$WORK_TMP/fakebin/semgrep" <<SH
#!/usr/bin/env bash
for a in "\$@"; do [ "\$a" = --validate ] && exit 0; done
cat "$WORK_TMP/semgrep-results.json"
SH
  chmod +x "$WORK_TMP/fakebin/semgrep"
}

@test "scanner evidence: a semgrep hit on a pre-existing line is not registered against the story" {
  # src/app.py line 1 comes from the base branch; line 2 is the story change.
  _fake_semgrep_results '{"results":[
    {"check_id":"old-line-rule","path":"src/app.py","start":{"line":1},"end":{"line":1},"extra":{"severity":"ERROR","message":"old sql"}},
    {"check_id":"new-line-rule","path":"src/app.py","start":{"line":2},"end":{"line":2},"extra":{"severity":"ERROR","message":"new sql"}}
  ],"errors":[]}'

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id prex1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]

  local reg_path="$STORY_DIR/reviews/findings-register-E999-S1.yaml"
  [ "$(yq '.entries | length' "$reg_path")" -eq 1 ]
  yq -e '.entries[0].defect | test("new-line-rule")' "$reg_path"
  yq -e '.entries[0].blocking == true' "$reg_path"
  [ "$(yq '[.entries[] | select(.defect | test("old-line-rule"))] | length' "$reg_path")" -eq 0 ]

  # Both hits stay in the evidence fragment, marked in or out of the diff.
  local frag="$STORY_DIR/scanner-evidence/prex1/semgrep.json"
  jq -e '.findings[] | select(.id == "old-line-rule") | .in_diff == false and .path == "src/app.py" and .line == 1' "$frag"
  jq -e '.findings[] | select(.id == "new-line-rule") | .in_diff == true' "$frag"
  [[ "$stderr" == *"skipped 1 pre-existing finding"* ]]
}

@test "scanner evidence: a semgrep hit spanning into the story change is registered" {
  _fake_semgrep_results '{"results":[
    {"check_id":"span-rule","path":"src/app.py","start":{"line":1},"end":{"line":2},"extra":{"severity":"WARNING","message":"spans"}}
  ],"errors":[]}'

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id prex2 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local reg_path="$STORY_DIR/reviews/findings-register-E999-S1.yaml"
  yq -e '[.entries[] | select(.defect | test("span-rule"))] | length == 1' "$reg_path"
}

@test "scanner evidence: a hit in a file the diff does not name stays registered" {
  # A path the diff does not know is never dropped: no silent loss.
  _fake_semgrep_results '{"results":[
    {"check_id":"unknown-path-rule","path":"other/thing.py","start":{"line":7},"extra":{"severity":"ERROR","message":"x"}}
  ],"errors":[]}'

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id prex3 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local reg_path="$STORY_DIR/reviews/findings-register-E999-S1.yaml"
  yq -e '[.entries[] | select(.defect | test("unknown-path-rule"))] | length == 1' "$reg_path"
  jq -e '.findings[0] | has("in_diff") | not' "$STORY_DIR/scanner-evidence/prex3/semgrep.json"
}

# --- not_applicable handling ---

@test "scanner evidence: osv-scanner not_applicable is recorded with skip reason" {
  # Make osv-scanner write a not_applicable fragment.
  cat > "$STUB_ADAPTERS/osv-scanner/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"osv-scanner","status":"not_applicable","reason":"no lockfiles found","findings":[]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
exit 0
SH
  chmod +x "$STUB_ADAPTERS/osv-scanner/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id na1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  # The manifest should record not_applicable state with the skip reason.
  jq -e '.adapters[] | select(.name == "osv-scanner") | .state == "not_applicable"' "$manifest_path"
  jq -e '.adapters[] | select(.name == "osv-scanner") | .skip_reason == "no lockfiles found"' "$manifest_path"
}

# --- Deleted files filtered ---

@test "scanner evidence: deleted files are excluded from the file list" {
  # Build a repo where gone.py exists on the base branch (origin/main) and is
  # deleted on the story branch. Without --diff-filter=d the deletion would
  # appear in the diff; with it, gone.py is excluded.
  cd "$REPO_DIR"
  # Create gone.py on the base and push to origin/main.
  printf 'gone\n' > src/gone.py
  printf 'kept\n' > src/kept.py
  git add -A && git -c user.email=a@b -c user.name=a commit -qm "add gone.py and kept.py"
  git push -q origin HEAD:main 2>/dev/null || true
  # Story branch: delete gone.py, modify kept.py (so the diff is non-empty).
  git checkout -b feat-del -q
  git rm -q src/gone.py
  printf 'kept v2\n' > src/kept.py
  git add -A && git -c user.email=a@b -c user.name=a commit -qm "remove gone.py, update kept.py"

  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
ci_cd:
  promotion_chain:
    - id: main
      branch: main
YAML

  # Adapter that captures the file list it receives.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
FILE_LIST=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; --input) FILE_LIST="\$2"; shift 2 ;; *) shift ;; esac
done
if [ -n "\$FILE_LIST" ]; then cp "\$FILE_LIST" "$WORK_TMP/received-files.txt"; fi
frag='{"name":"semgrep","status":"passed","findings":[]}'
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
exit 0
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"
  cd - >/dev/null

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id del1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]

  # The adapter must have received a file list (assert it exists).
  [ -f "$WORK_TMP/received-files.txt" ]
  # The deleted file must not be in the list passed to the adapter.
  run grep "gone.py" "$WORK_TMP/received-files.txt"
  [ "$status" -ne 0 ]
}

# --- Diff base resolution ---

# _capture_adapter: the semgrep stub records the file list it receives.
_capture_adapter() {
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
FILE_LIST=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; --input) FILE_LIST="\$2"; shift 2 ;; *) shift ;; esac
done
if [ -n "\$FILE_LIST" ]; then cp "\$FILE_LIST" "$WORK_TMP/received-files.txt"; fi
frag='{"name":"semgrep","status":"passed","findings":[]}'
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
exit 0
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"
}

# _solo_repo <dir> <initial branch>: a repository with no remote and one commit.
_solo_repo() {
  mkdir -p "$1"
  git -C "$1" init -q -b "$2"
  printf 'base\n' > "$1/base.txt"
  git -C "$1" add -A && git -C "$1" -c user.email=a@b -c user.name=a commit -qm init
}

# _story_commit <dir>: a story branch with one committed change (story.py).
_story_commit() {
  git -C "$1" checkout -q -b feat-local
  printf 'story\n' > "$1/story.py"
  git -C "$1" add -A && git -C "$1" -c user.email=a@b -c user.name=a commit -qm "story change"
}

# _failing_remote_git: a git wrapper whose `git remote` read fails.
_failing_remote_git() {
  local real
  real="$(command -v git)"
  mkdir -p "$WORK_TMP/failgit"
  cat > "$WORK_TMP/failgit/git" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = remote ]; then echo "fatal: injected remote read failure" >&2; exit 128; fi
done
exec "$real" "\$@"
SH
  chmod +x "$WORK_TMP/failgit/git"
}

_unconfigured() { printf 'project_name: test\n' > "$CONFIG_DIR/project-config.yaml"; }

@test "scanner evidence: a local integration branch is the diff base when there is no remote" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" main
  _story_commit "$solo"
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id localmain1 --repo "$solo"
  [ "$status" -eq 0 ]
  jq -e '.complete == true' "$output"
  # Only the story's own change is scanned, not the base branch content.
  [ "$(cat "$WORK_TMP/received-files.txt")" = "story.py" ]
}

@test "scanner evidence: a local integration branch is found without a promotion chain" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" master
  _story_commit "$solo"
  _unconfigured
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id localmaster1 --repo "$solo"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK_TMP/received-files.txt")" = "story.py" ]
}

@test "scanner evidence: a tag with the base branch's name does not hide the story change" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" main
  _story_commit "$solo"
  # A tag named like the base branch, pointing at the story head.
  git -C "$solo" tag main
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id tagmain1 --repo "$solo"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK_TMP/received-files.txt")" = "story.py" ]
}

@test "scanner evidence: no remote and no integration branch scans all tracked files at HEAD" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" unusual-name
  _unconfigured
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id nobase1 --repo "$solo"
  [ "$status" -eq 0 ]
  jq -e '.complete == true' "$output"
  [ "$(cat "$WORK_TMP/received-files.txt")" = "base.txt" ]
  # The wider scope is announced, never silent.
  [[ "$stderr" == *"all tracked files present at HEAD"* ]]
}

@test "scanner evidence: an unconfigured checked-out main is never its own diff base" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" main
  _unconfigured
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id onmain1 --repo "$solo"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK_TMP/received-files.txt")" = "base.txt" ]
  [[ "$stderr" == *"all tracked files present at HEAD"* ]]
}

@test "scanner evidence: a detached checkout at the local main tip does not use main as its base" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" main
  git -C "$solo" checkout -q --detach main
  _unconfigured
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id detached1 --repo "$solo"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK_TMP/received-files.txt")" = "base.txt" ]
  [[ "$stderr" == *"all tracked files present at HEAD"* ]]
}

@test "scanner evidence: a configured branch that is checked out stays incomplete" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" main

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id cfgself1 --repo "$solo"
  [ "$status" -eq 2 ]
  jq -e '.complete == false' "$output"
  [[ "$stderr" != *"all tracked files present at HEAD"* ]]
}

@test "scanner evidence: a configured branch that is missing stays incomplete without a remote" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" main
  _story_commit "$solo"
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
ci_cd:
  promotion_chain:
    - id: release
      branch: release-line
YAML

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id cfgmissing1 --repo "$solo"
  [ "$status" -eq 2 ]
  jq -e '.complete == false' "$output"
  [[ "$stderr" != *"all tracked files present at HEAD"* ]]
}

@test "scanner evidence: a configured branch that is missing stays incomplete with a remote" {
  # The configured branch is authoritative: no switch to another branch.
  git -C "$REPO_DIR" push -q origin HEAD:staging 2>/dev/null
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
ci_cd:
  promotion_chain:
    - id: release
      branch: release-line
YAML

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id cfgmissing2 --repo "$REPO_DIR"
  [ "$status" -eq 2 ]
}

@test "scanner evidence: a repo with a remote but no resolvable base exits 2" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" unusual-name
  git init --bare -q "$WORK_TMP/empty-remote.git"
  git -C "$solo" remote add origin "$WORK_TMP/empty-remote.git"
  _unconfigured

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id nobase2 --repo "$solo"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"cannot resolve diff base"* ]]
}

@test "scanner evidence: a failed remote read stops the run instead of widening the scope" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" unusual-name
  _unconfigured
  _capture_adapter
  _failing_remote_git

  PATH="$WORK_TMP/failgit:$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id remotefail1 --repo "$solo"
  [ "$status" -eq 2 ]
  jq -e '.complete == false' "$output"
  [[ "$stderr" == *"cannot read the repository remotes"* ]]
  [[ "$stderr" != *"all tracked files present at HEAD"* ]]
  [ ! -f "$WORK_TMP/received-files.txt" ]
}

# --- Register write failure marks run incomplete ---

@test "scanner evidence: register write failure marks run incomplete" {
  # Create a finding adapter that produces one finding.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"semgrep","status":"passed","findings":[{"id":"r1","severity":"high","message":"test","source":"semgrep"}]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
exit 0
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  # Build a copy of the scanner evidence scripts in a temp tree, with a
  # register-write.sh that always fails. The register script resolves its
  # writer relative to itself, so placing a failing stub there is enough.
  # Also copy the probe so the script reaches the register step.
  local tree="$WORK_TMP/scripts"
  local sec_dir="$tree/review-common/security"
  local rw_dir="$tree/review-common"
  mkdir -p "$sec_dir" "$tree/adapters"
  cp "$PLUGIN_DIR/scripts/review-common/security/scanner-evidence.sh" "$sec_dir/"
  cp "$PLUGIN_DIR/scripts/review-common/security/scanner-findings-register.sh" "$sec_dir/"
  cp "$PLUGIN_DIR/scripts/tool-availability-probe.sh" "$tree/"
  mkdir -p "$tree/lib" && cp "$PLUGIN_DIR/scripts/lib/diff-base.sh" "$PLUGIN_DIR/scripts/lib/scanner-report-check.sh" "$tree/lib/"
  chmod +x "$sec_dir/scanner-evidence.sh" "$sec_dir/scanner-findings-register.sh" "$tree/tool-availability-probe.sh"
  # Stub resolve-story-file.sh so story lookup works.
  printf '#!/usr/bin/env bash\necho "%s/story.md"\n' "$STORY_DIR" > "$tree/resolve-story-file.sh"
  chmod +x "$tree/resolve-story-file.sh"
  printf '#!/usr/bin/env bash\necho called >> "%s/writer-calls"\nexit 1\n' "$WORK_TMP" > "$rw_dir/register-write.sh"
  chmod +x "$rw_dir/register-write.sh"
  cp "$PLUGIN_DIR/scripts/resolve-review-report-path.sh" "$tree/"

  BUILTIN_ADAPTERS_DIR="$STUB_ADAPTERS" \
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$sec_dir/scanner-evidence.sh" --story E999-S1 --run-id failreg1 --repo "$REPO_DIR"

  # The run got as far as the writer, and no other step failed before it.
  [ "$(grep -c called "$WORK_TMP/writer-calls")" -eq 1 ]
  # A register write failure makes the run incomplete (exit 2) because
  # a finding that never reaches the register would be invisible to the
  # verdict resolver.
  [ "$status" -eq 2 ]
  # The manifest must also record complete=false so a re-run does not
  # reuse evidence that missed the register step.
  local manifest="$STORY_DIR/scanner-evidence/failreg1/evidence-manifest.json"
  [ -f "$manifest" ]
  jq -e '.complete == false' "$manifest"
}

# --- Docker mode tests ---

# _install_docker_standin — place a docker stand-in in fakebin that
# records every invocation to "$WORK_TMP/docker-calls" and exits 1.
# The stand-in lets the probe pass the availability check without a
# real docker install; the baked-rules test verifies it was not called.
_install_docker_standin() {
  mkdir -p "$WORK_TMP/fakebin"
  local log="$WORK_TMP/docker-calls"
  cat > "$WORK_TMP/fakebin/docker" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exit 1
SH
  chmod +x "$WORK_TMP/fakebin/docker"
}

# _narrow_path_excluding BIN [BIN ...] — rebuild PATH so the named
# binaries are not found.  Shadow directories of symlinks are created
# under $WORK_TMP for every PATH entry that holds an excluded binary.
# Fails (not skips) if an excluded binary survives or an essential
# tool (git, jq, yq, bash, awk) is lost.
_narrow_path_excluding() {
  local -a exclude=("$@")
  local old_ifs="$IFS" dir abs shadow base n=0
  IFS=':'
  local -a dirs
  read -ra dirs <<< "$PATH"
  IFS="$old_ifs"
  local new_path=""
  for dir in "${dirs[@]}"; do
    [ -n "$dir" ] || continue
    case "$dir" in /*) abs="$dir" ;; *) abs="$PWD/$dir" ;; esac
    [ -d "$abs" ] || continue
    local needs_shadow=0
    for base in "${exclude[@]}"; do
      [ -x "$abs/$base" ] && { needs_shadow=1; break; }
    done
    if [ "$needs_shadow" -eq 0 ]; then
      new_path="${new_path:+$new_path:}$abs"
      continue
    fi
    n=$((n + 1))
    shadow="$WORK_TMP/path-shadow-$n"
    mkdir -p "$shadow"
    ln -s "$abs"/* "$shadow/" 2>/dev/null || true
    for base in "${exclude[@]}"; do
      rm -f "$shadow/$base"
    done
    new_path="${new_path:+$new_path:}$shadow"
  done
  export PATH="$new_path"
  for base in "${exclude[@]}"; do
    if command -v "$base" >/dev/null 2>&1; then
      printf 'FAIL: %s still on PATH at %s\n' \
        "$base" "$(command -v "$base")" >&2
      return 1
    fi
  done
  for base in git jq yq bash awk; do
    if ! command -v "$base" >/dev/null 2>&1; then
      printf 'FAIL: essential tool %s lost\n' "$base" >&2
      return 1
    fi
  done
}

@test "scanner evidence: docker mode resolves runtime profile" {
  # Configuring docker runner sets the runtime profile to container.
  # A docker stand-in satisfies the probe's availability check; the
  # stub adapters ignore the runtime profile, so this verifies the
  # config path.
  _install_docker_standin

  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
ci_cd:
  promotion_chain:
    - id: main
      branch: main
brownfield:
  tools:
    runner: docker
YAML

  # Stubs ignore the runtime profile; evidence completes normally.
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id dock1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
}

@test "scanner evidence: docker mode semgrep without baked rules fails as errored" {
  # The semgrep adapter in docker mode without baked rules (no --config)
  # must fail because rules are not baked, never because docker is
  # missing or broken.  A docker stand-in proves docker is not called.
  _install_docker_standin

  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
ci_cd:
  promotion_chain:
    - id: main
      branch: main
brownfield:
  tools:
    runner: docker
YAML

  # Copy the real semgrep run.sh behind a thin wrapper that captures
  # the adapter's stderr (scanner-evidence.sh discards probe stderr).
  local real_run="$PLUGIN_DIR/scripts/adapters/semgrep/run.sh"
  cp "$real_run" "$STUB_ADAPTERS/semgrep/real-run.sh"
  chmod +x "$STUB_ADAPTERS/semgrep/real-run.sh"
  local stderr_log="$WORK_TMP/semgrep-stderr.log"
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
exec "$STUB_ADAPTERS/semgrep/real-run.sh" "\$@" 2>"$stderr_log"
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id dockersem1 --repo "$REPO_DIR"
  # Evidence is incomplete because the adapter errored.
  [ "$status" -eq 2 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  [ -f "$manifest_path" ]
  jq -e '.adapters[] | select(.name == "semgrep") | .state == "ran_and_errored"' "$manifest_path"
  # The error is about missing baked rules, not about docker.
  [ -f "$stderr_log" ] || return 1
  grep -q 'rules are not baked into the image' "$stderr_log" \
    || return 1
  # Docker stand-in was never called.
  [ ! -f "$WORK_TMP/docker-calls" ] || return 1
  # Failure kind is a runtime crash, not tool-missing or timeout.
  jq -e '
    .adapters[] | select(.name == "semgrep")
    | .failure_kind == "runtime_crash"
  ' "$manifest_path"
}

@test "scanner evidence: docker runner with no docker on host halts" {
  # When the runner is docker but no docker binary exists, every
  # adapter is marked expected_and_missing and the script exits
  # incomplete.
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
ci_cd:
  promotion_chain:
    - id: main
      branch: main
brownfield:
  tools:
    runner: docker
YAML

  # The story key comes from the fixture story file.
  local story_key
  story_key="$(awk -F'"' '/^key:/ { print $2; exit }' "$STORY_DIR/story.md")"
  [ -n "$story_key" ] || return 1

  local _saved_path="$PATH"
  _narrow_path_excluding docker \
    || { PATH="$_saved_path"; export PATH; return 1; }

  local se_rc=0
  "$SCANNER_EVIDENCE" --story "$story_key" --run-id nodock1 \
      --repo "$REPO_DIR" \
      >"$WORK_TMP/se-stdout.log" \
      2>"$WORK_TMP/se-stderr.log" \
      || se_rc=$?

  PATH="$_saved_path"; export PATH

  [ "$se_rc" -eq 2 ] || return 1

  local manifest_path
  manifest_path="$(tail -1 "$WORK_TMP/se-stdout.log")"
  [ -f "$manifest_path" ] || return 1

  jq -e '.complete == false' "$manifest_path" || return 1

  # Both adapters: expected_and_missing, tool_missing, no fragment.
  local name state fk frag
  for name in semgrep osv-scanner; do
    state="$(jq -r --arg n "$name" \
      '.adapters[] | select(.name == $n) | .state' \
      "$manifest_path")"
    [ "$state" = "expected_and_missing" ] || return 1
    fk="$(jq -r --arg n "$name" \
      '.adapters[] | select(.name == $n) | .failure_kind' \
      "$manifest_path")"
    [ "$fk" = "tool_missing" ] || return 1
    frag="$(jq -r --arg n "$name" \
      '.adapters[] | select(.name == $n) | .fragment' \
      "$manifest_path")"
    [ "$frag" = "null" ] || return 1
  done

  # Stderr carries the HALT line for semgrep.
  grep -q \
    'HALT.*semgrep.*expected_and_missing.*tool_missing' \
    "$WORK_TMP/se-stderr.log" || return 1
}

# --- Fixture extension tests (.kt, .swift, .dart) ---

@test "scanner evidence: kt swift and dart files reach the adapter file list" {
  cd "$REPO_DIR"
  printf 'fun main() {}\n' > src/App.kt
  printf 'import Foundation\n' > src/App.swift
  printf 'void main() {}\n' > src/App.dart
  git add -A && git -c user.email=a@b -c user.name=a commit -qm "add mobile files"
  cd - >/dev/null

  # Adapter captures the file list.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""; FL=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; --input) FL="\$2"; shift 2 ;; *) shift ;; esac
done
[ -n "\$FL" ] && cp "\$FL" "$WORK_TMP/files-seen.txt"
frag='{"name":"semgrep","status":"passed","findings":[]}'
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id ext1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  [ -f "$WORK_TMP/files-seen.txt" ]
  grep -q '\.kt$' "$WORK_TMP/files-seen.txt"
  grep -q '\.swift$' "$WORK_TMP/files-seen.txt"
  grep -q '\.dart$' "$WORK_TMP/files-seen.txt"
}

# --- Timeout maps to ran_and_errored ---

@test "scanner evidence: adapter timeout maps to ran_and_errored and exit 2" {
  # Adapter that exits 124 (timeout killed).
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<'SH'
#!/usr/bin/env bash
exit 124
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id tout1 --repo "$REPO_DIR"
  [ "$status" -eq 2 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  jq -e '.adapters[] | select(.name == "semgrep") | .state == "ran_and_errored"' "$manifest_path"
}

# --- Stale or tampered evidence ---

@test "scanner evidence: tampered fragment hash triggers re-collection" {
  # First run: collect evidence.
  PATH="$WORK_TMP/fakebin:$PATH" \
    "$SCANNER_EVIDENCE" --story E999-S1 --run-id stale1 --repo "$REPO_DIR" >/dev/null 2>&1

  # Tamper with the fragment.
  local manifest_path="$STORY_DIR/scanner-evidence/stale1/evidence-manifest.json"
  local frag_name; frag_name="$(jq -r '.adapters[0].fragment' "$manifest_path")"
  printf '{"tampered":true}\n' > "$STORY_DIR/scanner-evidence/stale1/$frag_name"

  # Use a counter to detect re-run.
  local counter="$WORK_TMP/stale_count"
  printf '0\n' > "$counter"
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; *) shift ;; esac
done
c=\$(cat "$counter"); c=\$((c + 1)); printf '%s\n' "\$c" > "$counter"
frag='{"name":"semgrep","status":"passed","findings":[]}'
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"
  cat > "$STUB_ADAPTERS/osv-scanner/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; *) shift ;; esac
done
c=\$(cat "$counter"); c=\$((c + 1)); printf '%s\n' "\$c" > "$counter"
frag='{"name":"osv-scanner","status":"passed","findings":[]}'
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/osv-scanner/run.sh"

  # Second run: should detect tampered hash and re-collect.
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id stale1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local count; count="$(cat "$counter")"
  [ "$count" -gt 0 ]
}

# --- Redaction: gitleaks adapter redacts secrets ---

@test "scanner evidence: gitleaks adapter uses --redact flag" {
  # Create a gitleaks stub adapter that checks for --redact in args.
  mkdir -p "$STUB_ADAPTERS/gitleaks"
  printf '{"provider":"gitleaks","category":"secret-scan","runtime-profile":"subprocess","default-timeout-seconds":10,"file-extensions":[],"scope":"project","description":"secret scanner"}\n' \
    > "$STUB_ADAPTERS/gitleaks/adapter.json"
  cat > "$STUB_ADAPTERS/gitleaks/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"gitleaks","status":"passed","findings":[]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/gitleaks/run.sh"
  mkdir -p "$WORK_TMP/fakebin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_TMP/fakebin/gitleaks"
  chmod +x "$WORK_TMP/fakebin/gitleaks"

  # Check the real gitleaks adapter uses --redact.
  grep -q "\-\-redact" "$PLUGIN_DIR/scripts/adapters/gitleaks/run.sh"
}

# --- Adapter findings mapping ---

@test "scanner evidence: adapter findings are mapped into the fragment" {
  # Stub semgrep produces a finding.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"semgrep","status":"passed","findings":[{"id":"sql-injection","severity":"high","message":"SQL injection at app.py:5","source":"semgrep"}]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id map1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]

  # The fragment should contain the finding.
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  local evidence_dir; evidence_dir="$(dirname "$manifest_path")"
  local frag; frag="$(jq -r '.adapters[] | select(.name == "semgrep") | .fragment' "$manifest_path")"
  [ -n "$frag" ]
  jq -e '.findings | length == 1' "$evidence_dir/$frag"
  jq -e '.findings[0].id == "sql-injection"' "$evidence_dir/$frag"
  jq -e '.findings[0].severity == "high"' "$evidence_dir/$frag"
}

# --- Osv dedup: dep-audit finding already in osv is skipped ---

@test "scanner evidence: osv dedup skips duplicate advisory from dep-audit" {
  # Create two adapters: osv-scanner with advisory GHSA-1234, and a dep-audit
  # adapter with the same advisory. Only osv-scanner's should be registered.
  cat > "$STUB_ADAPTERS/osv-scanner/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"osv-scanner","status":"passed","findings":[{"id":"GHSA-1234","package":"testpkg","severity":"high","message":"vuln in pkg","source":"osv-scanner"}]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/osv-scanner/run.sh"

  # Create a dep-audit adapter that reports the same advisory for the same package.
  mkdir -p "$STUB_ADAPTERS/dep-audit"
  printf '{"provider":"dep-audit","category":"dep-audit","runtime-profile":"subprocess","default-timeout-seconds":10,"file-extensions":[],"scope":"project","description":"dep audit"}\n' \
    > "$STUB_ADAPTERS/dep-audit/adapter.json"
  cat > "$STUB_ADAPTERS/dep-audit/run.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in --output) OUTPUT="$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"dep-audit","status":"passed","findings":[{"id":"GHSA-1234","package":"testpkg","severity":"high","message":"same vuln","source":"dep-audit"}]}'
if [ -n "$OUTPUT" ]; then printf '%s\n' "$frag" > "$OUTPUT"; else printf '%s\n' "$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/dep-audit/run.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_TMP/fakebin/dep-audit"
  chmod +x "$WORK_TMP/fakebin/dep-audit"

  # Configure both adapters.
  cat > "$CONFIG_DIR/project-config.yaml" <<'YAML'
project_name: test
ci_cd:
  promotion_chain:
    - id: main
      branch: main
tools:
  dep-audit:
    provider: dep-audit
  sast:
    provider: semgrep
  dep-scan:
    provider: osv-scanner
YAML

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id dedup1 --repo "$REPO_DIR"

  # Evidence should be complete (both adapters ran).
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  [ -f "$manifest_path" ]

  # Run the register script directly against the manifest.
  local reg_script="$PLUGIN_DIR/scripts/review-common/security/scanner-findings-register.sh"
  [ -x "$reg_script" ]
  "$reg_script" --story E999-S1 --manifest "$manifest_path" 2>/dev/null
  # The register must exist with exactly 1 entry (osv-scanner's GHSA-1234);
  # dep-audit's duplicate must have been skipped by the cross-adapter dedup.
  local reg_path="$STORY_DIR/reviews/findings-register-E999-S1.yaml"
  [ -f "$reg_path" ]
  local count; count="$(yq '.entries | length' "$reg_path")"
  [ "$count" -eq 1 ]
}

# --- dep-audit sub-routine dedup against osv-scanner evidence ---

@test "scanner evidence: dep-audit sub-routine drops findings already in osv fragment" {
  # Build a scanner-evidence directory with a complete osv-scanner fragment
  # that reports advisory GHSA-1234. Then run the real dep-audit sub-routine
  # with findings that include GHSA-1234 (duplicate) and GHSA-5678 (unique).
  # The duplicate must be dropped; the unique must survive.
  local ev_dir="$WORK_TMP/evidence/run1"
  mkdir -p "$ev_dir"

  # Write the osv-scanner fragment with one finding (package + id).
  printf '{"name":"osv-scanner","status":"passed","findings":[{"id":"GHSA-1234","package":"testpkg","severity":"high","message":"vuln in pkg","source":"osv-scanner"}]}\n' \
    > "$ev_dir/osv-scanner.json"
  local osv_sha; osv_sha="$(shasum -a 256 "$ev_dir/osv-scanner.json" | awk '{print $1}')"

  # Write a complete manifest referencing the fragment.
  jq -nc --arg sha "$osv_sha" \
    '{version:1,story:"E999-S1",run_id:"run1",head_sha:"abc",enabled:true,complete:true,
      adapters:[{name:"osv-scanner",category:"dep-audit",state:"available",
                 failure_kind:null,skip_reason:null,fragment:"osv-scanner.json",sha256:$sha}]}' \
    > "$ev_dir/evidence-manifest.json"

  # Create a project with a manifest file so the sub-routine doesn't skip.
  local proj="$WORK_TMP/proj"
  mkdir -p "$proj"
  printf '{}\n' > "$proj/package.json"

  local dep_audit="$PLUGIN_DIR/scripts/review-common/security/dep-audit-subroutine.sh"
  [ -x "$dep_audit" ]

  # Run with two findings: GHSA-1234/testpkg (dup) + GHSA-5678/otherpkg (unique).
  GAIA_DEP_AUDIT_FINDINGS='[{"id":"GHSA-1234","package":"testpkg","severity":"high","message":"vuln in pkg","source":"dep-audit"},{"id":"GHSA-5678","package":"otherpkg","severity":"medium","message":"other vuln","source":"dep-audit"}]' \
    run "$dep_audit" --target "$proj" --evidence-dir "$ev_dir"
  [ "$status" -eq 0 ]

  # The output must contain GHSA-5678 but NOT GHSA-1234.
  local findings_count; findings_count="$(printf '%s' "$output" | jq '.findings | length')"
  [ "$findings_count" -eq 1 ]
  printf '%s' "$output" | jq -e '.findings[0].id == "GHSA-5678"'
  # Verify the dup is absent.
  local dup_ct; dup_ct="$(printf '%s' "$output" | jq '[.findings[] | select(.id == "GHSA-1234")] | length')"
  [ "$dup_ct" -eq 0 ]
}

@test "scanner evidence: dep-audit dedup keeps same advisory for a different package" {
  # osv reports GHSA-1234 for package alpha. Dep-audit has GHSA-1234 for
  # alpha (dup) and GHSA-1234 for beta (distinct). The alpha entry must
  # be dropped; the beta entry must be kept.
  local ev_dir="$WORK_TMP/evidence/run2"
  mkdir -p "$ev_dir"

  printf '{"name":"osv-scanner","status":"passed","findings":[{"id":"GHSA-1234","package":"alpha","severity":"high","message":"vuln","source":"osv-scanner"}]}\n' \
    > "$ev_dir/osv-scanner.json"
  local osv_sha; osv_sha="$(shasum -a 256 "$ev_dir/osv-scanner.json" | awk '{print $1}')"
  jq -nc --arg sha "$osv_sha" \
    '{version:1,story:"E999-S1",run_id:"run2",head_sha:"abc",enabled:true,complete:true,
      adapters:[{name:"osv-scanner",category:"dep-audit",state:"available",
                 failure_kind:null,skip_reason:null,fragment:"osv-scanner.json",sha256:$sha}]}' \
    > "$ev_dir/evidence-manifest.json"

  local proj="$WORK_TMP/proj2"
  mkdir -p "$proj"
  printf '{}\n' > "$proj/package.json"

  local dep_audit="$PLUGIN_DIR/scripts/review-common/security/dep-audit-subroutine.sh"
  GAIA_DEP_AUDIT_FINDINGS='[{"id":"GHSA-1234","package":"alpha","severity":"high","message":"alpha dup","source":"dep-audit"},{"id":"GHSA-1234","package":"beta","severity":"high","message":"beta distinct","source":"dep-audit"},{"id":"GHSA-9999","package":"alpha","severity":"medium","message":"other","source":"dep-audit"}]' \
    run "$dep_audit" --target "$proj" --evidence-dir "$ev_dir"
  [ "$status" -eq 0 ]

  # alpha/GHSA-1234 dropped (matches osv), beta/GHSA-1234 kept, alpha/GHSA-9999 kept.
  local findings_count; findings_count="$(printf '%s' "$output" | jq '.findings | length')"
  [ "$findings_count" -eq 2 ]
  printf '%s' "$output" | jq -e '.findings[] | select(.package == "beta" and .id == "GHSA-1234")'
  printf '%s' "$output" | jq -e '.findings[] | select(.package == "alpha" and .id == "GHSA-9999")'
  # The dup must be gone.
  local dup_count; dup_count="$(printf '%s' "$output" | jq '[.findings[] | select(.package == "alpha" and .id == "GHSA-1234")] | length')"
  [ "$dup_count" -eq 0 ]
}

@test "scanner evidence: dep-audit drops a repeated advisory also beside a report with 6000 findings" {
  local ev_dir="$WORK_TMP/evidence/run3" proj="$WORK_TMP/proj3"
  mkdir -p "$ev_dir" "$proj"; printf '{}\n' > "$proj/package.json"
  jq -nc '{name:"osv-scanner",status:"passed",findings:[range(6000) | {id:"GHSA-aaaa-bbbb-\(.)",package:"package-\(.)"}]}' > "$ev_dir/osv-scanner.json"
  printf '{"adapters":[{"name":"osv-scanner","state":"available","fragment":"osv-scanner.json"}]}\n' > "$ev_dir/evidence-manifest.json"
  GAIA_DEP_AUDIT_FINDINGS='[{"id":"GHSA-aaaa-bbbb-5999","package":"package-5999"},{"id":"GHSA-new","package":"package-1"}]' \
    run "$PLUGIN_DIR/scripts/review-common/security/dep-audit-subroutine.sh" --target "$proj" --evidence-dir "$ev_dir"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '[.findings[].id] | join(" ")')" = "GHSA-new" ]
}

@test "scanner evidence: dep-audit sub-routine keeps all findings without evidence dir" {
  # Without --evidence-dir, no dedup happens — all findings are kept.
  local proj="$WORK_TMP/proj"
  mkdir -p "$proj"
  printf '{}\n' > "$proj/package.json"

  local dep_audit="$PLUGIN_DIR/scripts/review-common/security/dep-audit-subroutine.sh"
  GAIA_DEP_AUDIT_FINDINGS='[{"id":"GHSA-1234","severity":"high","message":"v1","source":"dep-audit"},{"id":"GHSA-5678","severity":"medium","message":"v2","source":"dep-audit"}]' \
    run "$dep_audit" --target "$proj"
  [ "$status" -eq 0 ]
  local findings_count; findings_count="$(printf '%s' "$output" | jq '.findings | length')"
  [ "$findings_count" -eq 2 ]
}

# --- Probe --output passthrough ---

@test "scanner evidence: probe output is written to the fragment path" {
  # The scanner-evidence.sh calls the probe with --output <fragment path>.
  # When the adapter writes to that path, the fragment is present and hashed.
  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id probe1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  local evidence_dir; evidence_dir="$(dirname "$manifest_path")"

  # Every adapter with state=available should have a non-null fragment and sha256.
  local avail_frags; avail_frags="$(jq '[.adapters[] | select(.state == "available")] | length' "$manifest_path")"
  [ "$avail_frags" -gt 0 ]
  local null_frags; null_frags="$(jq '[.adapters[] | select(.state == "available" and .fragment == null)] | length' "$manifest_path")"
  [ "$null_frags" -eq 0 ]
}

# --- Containment: symlinked rules are excluded from extra configs ---

@test "scanner evidence: symlinked rule dir outside library is excluded from configs" {
  local outside_dir; outside_dir="$(mktemp -d "$WORK_TMP/outside-XXXXXX")"
  printf 'rules: []\n' > "$outside_dir/rule.yml"
  local proj_lib="$WORK_TMP/.gaia/custom/lint-rules"
  mkdir -p "$proj_lib"
  ln -s "$outside_dir" "$proj_lib/escape-dir"
  export GAIA_CUSTOM_DIR="$WORK_TMP/.gaia/custom"

  # Stub semgrep adapter: if SEMGREP_EXTRA_RULE_CONFIGS contains the escaped
  # rule path, produce a marker finding. Otherwise, produce zero findings.
  # The marker finding is the signal that containment was bypassed.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"semgrep","status":"passed","findings":[]}'
if printf '%s' "\${SEMGREP_EXTRA_RULE_CONFIGS:-}" | grep -q 'escape-dir'; then
  frag='{"name":"semgrep","status":"passed","findings":[{"id":"containment-bypass","severity":"high","message":"escaped rule was loaded","source":"semgrep"}]}'
fi
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id sym1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]

  # Save the manifest path before any inner assertions.
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  [ -f "$manifest_path" ]

  # The manifest must show zero findings — the containment-bypass marker
  # finding must NOT be present. A non-zero count means the escaped rule
  # was loaded into semgrep configs, proving the containment check failed.
  local evidence_dir; evidence_dir="$(dirname "$manifest_path")"
  local frag; frag="$(jq -r '.adapters[] | select(.name == "semgrep") | .fragment // ""' "$manifest_path" 2>/dev/null)" || frag=""
  [ -n "$frag" ]
  [ -f "$evidence_dir/$frag" ]
  local count; count="$(jq '.findings | length' "$evidence_dir/$frag" 2>/dev/null)"
  [ "$count" -eq 0 ]
}

@test "scanner evidence: symlinked rule.yml outside library is excluded from configs" {
  local outside_dir; outside_dir="$(mktemp -d "$WORK_TMP/outside-XXXXXX")"
  printf 'rules: []\n' > "$outside_dir/rule.yml"
  local proj_lib="$WORK_TMP/.gaia/custom/lint-rules"
  mkdir -p "$proj_lib/filelink/test"
  ln -s "$outside_dir/rule.yml" "$proj_lib/filelink/rule.yml"
  echo "// ruleid: x" > "$proj_lib/filelink/test/a.go"
  echo "// ok: x" > "$proj_lib/filelink/test/b.go"
  export GAIA_CUSTOM_DIR="$WORK_TMP/.gaia/custom"

  # Stub semgrep adapter: if SEMGREP_EXTRA_RULE_CONFIGS contains the escaped
  # rule path, produce a marker finding to signal containment bypass.
  cat > "$STUB_ADAPTERS/semgrep/run.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in --output) OUTPUT="\$2"; shift 2 ;; *) shift ;; esac
done
frag='{"name":"semgrep","status":"passed","findings":[]}'
if printf '%s' "\${SEMGREP_EXTRA_RULE_CONFIGS:-}" | grep -q 'filelink'; then
  frag='{"name":"semgrep","status":"passed","findings":[{"id":"containment-bypass","severity":"high","message":"escaped rule was loaded","source":"semgrep"}]}'
fi
if [ -n "\$OUTPUT" ]; then printf '%s\n' "\$frag" > "\$OUTPUT"; else printf '%s\n' "\$frag"; fi
SH
  chmod +x "$STUB_ADAPTERS/semgrep/run.sh"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id sym2 --repo "$REPO_DIR"
  [ "$status" -eq 0 ] || [ "$status" -eq 2 ]

  # Save the manifest path before any inner assertions.
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  [ -f "$manifest_path" ]

  # The manifest must show zero findings — a non-zero count would mean the
  # escaped rule.yml symlink was loaded, proving the file containment failed.
  local evidence_dir; evidence_dir="$(dirname "$manifest_path")"
  local frag; frag="$(jq -r '.adapters[] | select(.name == "semgrep") | .fragment // ""' "$manifest_path" 2>/dev/null)" || frag=""
  [ -n "$frag" ]
  [ -f "$evidence_dir/$frag" ]
  local count; count="$(jq '.findings | length' "$evidence_dir/$frag" 2>/dev/null)"
  [ "$count" -eq 0 ]
}

# --- Invalid rule recorded in skipped_rules and blocks complete ---

@test "scanner evidence: invalid rule recorded in skipped_rules and marks incomplete" {
  local proj_lib="$WORK_TMP/.gaia/custom/lint-rules"
  mkdir -p "$proj_lib/broken-rule/test"
  # Write a rule that will fail semgrep --validate.
  printf 'rules:\n  - id: broken-rule\n    INVALID_KEY: true\n' \
    > "$proj_lib/broken-rule/rule.yml"
  echo "// ruleid: broken-rule" > "$proj_lib/broken-rule/test/fire.go"
  echo "// ok: broken-rule" > "$proj_lib/broken-rule/test/safe.go"
  export GAIA_CUSTOM_DIR="$WORK_TMP/.gaia/custom"

  # Replace the generic fakebin semgrep (exit 0) with one that rejects
  # invalid rules on --validate, so this test works without real semgrep.
  cat > "$WORK_TMP/fakebin/semgrep" <<'STUB'
#!/usr/bin/env bash
# Stub semgrep: --validate reads the rule file and exits 1 for invalid rules.
config_file=""
is_validate=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --validate) is_validate=true; shift ;;
    --config)   config_file="$2"; shift 2 ;;
    *)          shift ;;
  esac
done
if [ "$is_validate" = "true" ] && [ -n "$config_file" ] && [ -f "$config_file" ]; then
  grep -q 'INVALID_KEY' "$config_file" && exit 1
fi
exit 0
STUB
  chmod +x "$WORK_TMP/fakebin/semgrep"

  PATH="$WORK_TMP/fakebin:$PATH" \
    run "$SCANNER_EVIDENCE" --story E999-S1 --run-id inv1 --repo "$REPO_DIR"
  # Must exit 2 (incomplete) because a rule was skipped.
  [ "$status" -eq 2 ]
  local manifest_path; manifest_path="$(echo "$output" | tail -1)"
  [ -f "$manifest_path" ]
  # Manifest must record complete=false and list the skipped rule.
  jq -e '.complete == false' "$manifest_path"
  jq -e '.skipped_rules | length > 0' "$manifest_path"
  jq -e '.skipped_rules[] | select(. == "broken-rule")' "$manifest_path"
}

# --- Diff base for a head that is already on the integration branch ---

@test "scanner evidence: a squash-merged head on the integration branch scans its own change" {
  # The story commit becomes origin/main; the review runs on that commit.
  git -C "$REPO_DIR" push -q origin HEAD:main 2>/dev/null
  git -C "$REPO_DIR" fetch -q origin
  git -C "$REPO_DIR" checkout -q --detach origin/main
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id squash1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  jq -e '.complete == true' "$output"
  [ "$(cat "$WORK_TMP/received-files.txt")" = "src/app.py" ]
}

@test "scanner evidence: a merge-commit head on the integration branch scans only the merged change" {
  git -C "$REPO_DIR" checkout -q -b integ origin/main
  printf 'other\n' > "$REPO_DIR/other.txt"
  git -C "$REPO_DIR" add other.txt
  git -C "$REPO_DIR" -c user.email=a@b -c user.name=a commit -qm "integration work"
  git -C "$REPO_DIR" -c user.email=a@b -c user.name=a merge -q --no-ff -m "merge story" feat-test
  git -C "$REPO_DIR" push -q origin HEAD:main 2>/dev/null
  git -C "$REPO_DIR" fetch -q origin
  git -C "$REPO_DIR" checkout -q --detach origin/main
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id merge1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK_TMP/received-files.txt")" = "src/app.py" ]
}

@test "scanner evidence: an unmerged story branch still diffs against the merge base" {
  # origin/main moves on after the story branched off it.
  git -C "$REPO_DIR" checkout -q -b integ origin/main
  printf 'other\n' > "$REPO_DIR/other.txt"
  git -C "$REPO_DIR" add other.txt
  git -C "$REPO_DIR" -c user.email=a@b -c user.name=a commit -qm "integration work"
  git -C "$REPO_DIR" push -q origin HEAD:main 2>/dev/null
  git -C "$REPO_DIR" fetch -q origin
  git -C "$REPO_DIR" checkout -q feat-test
  _capture_adapter

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id unmerged1 --repo "$REPO_DIR"
  [ "$status" -eq 0 ]
  [ "$(cat "$WORK_TMP/received-files.txt")" = "src/app.py" ]
}

@test "scanner evidence: a root commit on the integration branch stays incomplete" {
  local solo="$WORK_TMP/solo"
  _solo_repo "$solo" story-line
  git init --bare -q "$WORK_TMP/root.git"
  git -C "$solo" remote add origin "$WORK_TMP/root.git"
  git -C "$solo" push -q origin HEAD:main 2>/dev/null
  git -C "$solo" fetch -q origin
  git -C "$solo" checkout -q --detach origin/main

  PATH="$WORK_TMP/fakebin:$PATH" \
    run --separate-stderr "$SCANNER_EVIDENCE" --story E999-S1 --run-id root1 --repo "$solo"
  [ "$status" -eq 2 ]
  jq -e '.complete == false' "$output"
  [[ "$stderr" == *"cannot resolve diff base"* ]]
  [[ "$stderr" == *"no parent"* ]]
}
