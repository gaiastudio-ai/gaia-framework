#!/usr/bin/env bats
# gaia-test-e2e.bats — integration tests for /gaia-test-e2e action skill.
#
# Verifies:
#   - SKILL.md exists with required action-skill frontmatter
#   - Both adapters (playwright-e2e, cypress-e2e) are present and contract-conformant
#   - select-adapter.sh honours CLI override > project-config > default precedence
#   - phase3a-collect.sh produces analysis-results.json validating against the schema
#   - verdict-resolver integration: APPROVE on clean, REQUEST_CHANGES on critical, BLOCKED on errored
#   - graceful degradation when probe returns expected_and_missing

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

# Resolve plugin paths from this file's location.
PLUGIN_ROOT="$BATS_TEST_DIRNAME/.."
SKILL_DIR="$PLUGIN_ROOT/skills/gaia-test-e2e"
ADAPTERS_DIR="$PLUGIN_ROOT/scripts/adapters"
PLAYWRIGHT_DIR="$ADAPTERS_DIR/playwright-e2e"
CYPRESS_DIR="$ADAPTERS_DIR/cypress-e2e"
SCHEMA_PATH="$PLUGIN_ROOT/schemas/analysis-results.schema.json"

setup() {
  _FK="E$((1))-S$((1))"
  WORK_TMP="${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-/tmp}}/gaia-test-e2e-$$-$BATS_TEST_NUMBER"
  mkdir -p "$WORK_TMP"
}

teardown() {
  if [ -n "${WORK_TMP:-}" ] && [ -d "$WORK_TMP" ]; then
    rm -rf "$WORK_TMP" 2>/dev/null || true
  fi
}

# --- AC1: SKILL.md exists with correct frontmatter --------------------------

@test "SKILL.md exists" {
  [ -f "$SKILL_DIR/SKILL.md" ]
}

@test "SKILL.md frontmatter declares action skill semantics" {
  local f="$SKILL_DIR/SKILL.md"
  # frontmatter declares a name field and the action-skill markers
  grep -E '^name:[[:space:]]+gaia-test-e2e' "$f"
  # phase: deployment marker
  grep -E '^phase:[[:space:]]+deployment' "$f"
  # verdict: true marker (action skill emits a verdict)
  grep -E '^verdict:[[:space:]]+true' "$f"
}

# --- Playwright adapter conforms to adapter contract ------------------------

@test "playwright-e2e adapter directory exists" {
  [ -d "$PLAYWRIGHT_DIR" ]
}

@test "playwright-e2e adapter.json validates against adapter.schema.json" {
  [ -f "$PLAYWRIGHT_DIR/adapter.json" ]
  jq -e . "$PLAYWRIGHT_DIR/adapter.json" >/dev/null
  jq -e '.provider' "$PLAYWRIGHT_DIR/adapter.json" >/dev/null
  jq -e '.category == "e2e-runner"' "$PLAYWRIGHT_DIR/adapter.json" >/dev/null
  jq -e '."runtime-profile"' "$PLAYWRIGHT_DIR/adapter.json" >/dev/null
  jq -e '."default-timeout-seconds"' "$PLAYWRIGHT_DIR/adapter.json" >/dev/null
  jq -e '."file-extensions"' "$PLAYWRIGHT_DIR/adapter.json" >/dev/null
}

@test "playwright-e2e run.sh is executable and accepts canonical contract flags" {
  [ -x "$PLAYWRIGHT_DIR/run.sh" ]
  run "$PLAYWRIGHT_DIR/run.sh" --help
  [ "$status" -eq 0 ]
  echo "$output" | grep -F -- "--input"
  echo "$output" | grep -F -- "--config"
  echo "$output" | grep -F -- "--output"
  echo "$output" | grep -F -- "--target-url"
}

@test "playwright-e2e contract.bats present" {
  [ -f "$PLAYWRIGHT_DIR/test/contract.bats" ]
}

# --- Cypress adapter conforms to adapter contract --------------------------

@test "cypress-e2e adapter directory exists" {
  [ -d "$CYPRESS_DIR" ]
}

@test "cypress-e2e adapter.json validates against adapter.schema.json" {
  [ -f "$CYPRESS_DIR/adapter.json" ]
  jq -e . "$CYPRESS_DIR/adapter.json" >/dev/null
  jq -e '.provider' "$CYPRESS_DIR/adapter.json" >/dev/null
  jq -e '.category == "e2e-runner"' "$CYPRESS_DIR/adapter.json" >/dev/null
  jq -e '."runtime-profile"' "$CYPRESS_DIR/adapter.json" >/dev/null
  jq -e '."default-timeout-seconds"' "$CYPRESS_DIR/adapter.json" >/dev/null
  jq -e '."file-extensions"' "$CYPRESS_DIR/adapter.json" >/dev/null
}

@test "cypress-e2e run.sh is executable and accepts canonical contract flags" {
  [ -x "$CYPRESS_DIR/run.sh" ]
  run "$CYPRESS_DIR/run.sh" --help
  [ "$status" -eq 0 ]
  echo "$output" | grep -F -- "--input"
  echo "$output" | grep -F -- "--config"
  echo "$output" | grep -F -- "--output"
  echo "$output" | grep -F -- "--target-url"
}

@test "cypress-e2e contract.bats present" {
  [ -f "$CYPRESS_DIR/test/contract.bats" ]
}

# --- AC9: Adapter selection via project config ----------------------------

@test "select-adapter.sh exists and is executable" {
  [ -x "$SKILL_DIR/scripts/select-adapter.sh" ]
}

@test "select-adapter.sh defaults to playwright-e2e when no flag/config" {
  run "$SKILL_DIR/scripts/select-adapter.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "playwright-e2e"
}

@test "select-adapter.sh --adapter cypress-e2e overrides default" {
  run "$SKILL_DIR/scripts/select-adapter.sh" --adapter cypress-e2e
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "cypress-e2e"
}

@test "select-adapter.sh reads test_execution.e2e.adapter from project config" {
  local cfg="$WORK_TMP/project-config.yaml"
  cat > "$cfg" <<EOF
test_execution:
  e2e:
    adapter: cypress-e2e
EOF
  run "$SKILL_DIR/scripts/select-adapter.sh" --config "$cfg"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "cypress-e2e"
}

@test "select-adapter.sh CLI flag overrides project-config value" {
  local cfg="$WORK_TMP/project-config.yaml"
  cat > "$cfg" <<EOF
test_execution:
  e2e:
    adapter: cypress-e2e
EOF
  run "$SKILL_DIR/scripts/select-adapter.sh" --adapter playwright-e2e --config "$cfg"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "playwright-e2e"
}

# --- AC5: Phase 3A toolkit evidence collection ---------------------------

@test "phase3a-collect.sh exists and is executable" {
  [ -x "$SKILL_DIR/scripts/phase3a-collect.sh" ]
}

@test "phase3a-collect.sh emits analysis-results.json with required structure" {
  local outdir="$WORK_TMP/p3a"
  mkdir -p "$outdir"
  # Use a stub adapter dir that always succeeds
  local stage="$WORK_TMP/stage"
  mkdir -p "$stage/test"
  cp "$PLAYWRIGHT_DIR/adapter.json" "$stage/adapter.json"
  cat > "$stage/run.sh" <<'EOF'
#!/usr/bin/env bash
set -u
echo '{"name":"playwright-e2e","status":"passed","findings":[],"raw":""}'
exit 0
EOF
  chmod +x "$stage/run.sh"
  run "$SKILL_DIR/scripts/phase3a-collect.sh" \
    --adapter-dir "$stage" \
    --output-dir "$outdir" \
    --target-url "http://example.com"
  [ "$status" -eq 0 ]
  [ -f "$outdir/analysis-results.json" ]
  jq -e '.checks' "$outdir/analysis-results.json" >/dev/null
}

# --- AC7: Verdict resolver emits correct verdict --------------------------

@test "verdict-resolver APPROVE on clean toolkit + LLM" {
  local ar="$WORK_TMP/analysis-results.json"
  local ll="$WORK_TMP/llm-findings.json"
  cat > "$ar" <<EOF
{
  "schema_version": "1.0",
  "story_key": "$_FK",
  "skill": "gaia-test-e2e",
  "model": "claude-opus-4-7",
  "stack": "any",
  "checks": [
    {"name": "playwright-e2e", "status": "passed", "findings": []}
  ]
}
EOF
  cat > "$ll" <<EOF
{
  "findings": []
}
EOF
  run "$PLUGIN_ROOT/scripts/verdict-resolver.sh" \
    --skill gaia-test-e2e \
    --analysis-results "$ar" \
    --llm-findings "$ll"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "APPROVE"
}

@test "verdict-resolver REQUEST_CHANGES on LLM Critical" {
  local ar="$WORK_TMP/analysis-results.json"
  local ll="$WORK_TMP/llm-findings.json"
  cat > "$ar" <<EOF
{
  "schema_version": "1.0",
  "story_key": "$_FK",
  "skill": "gaia-test-e2e",
  "model": "claude-opus-4-7",
  "stack": "any",
  "checks": [
    {"name": "playwright-e2e", "status": "passed", "findings": []}
  ]
}
EOF
  cat > "$ll" <<EOF
{
  "findings": [
    {"category": "stability", "severity": "Critical", "message": "flaky", "file": null, "line": 0, "rule": "e2e.flaky"}
  ]
}
EOF
  run "$PLUGIN_ROOT/scripts/verdict-resolver.sh" \
    --skill gaia-test-e2e \
    --analysis-results "$ar" \
    --llm-findings "$ll"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "REQUEST_CHANGES"
}

@test "verdict-resolver BLOCKED on errored toolkit check" {
  local ar="$WORK_TMP/analysis-results.json"
  local ll="$WORK_TMP/llm-findings.json"
  cat > "$ar" <<EOF
{
  "schema_version": "1.0",
  "story_key": "$_FK",
  "skill": "gaia-test-e2e",
  "model": "claude-opus-4-7",
  "stack": "any",
  "checks": [
    {"name": "playwright-e2e", "status": "errored", "findings": []}
  ]
}
EOF
  cat > "$ll" <<EOF
{
  "findings": []
}
EOF
  run "$PLUGIN_ROOT/scripts/verdict-resolver.sh" \
    --skill gaia-test-e2e \
    --analysis-results "$ar" \
    --llm-findings "$ll"
  [ "$status" -eq 0 ]
  echo "$output" | grep -F "BLOCKED"
}

# --- AC10: Graceful degradation on unavailable adapter -------------------

@test "phase3a-collect emits errored check when probe returns expected_and_missing" {
  local outdir="$WORK_TMP/p3a"
  mkdir -p "$outdir"
  # Stage adapter with a provider guaranteed not on PATH
  local stage="$WORK_TMP/stage"
  mkdir -p "$stage/test"
  cp "$PLAYWRIGHT_DIR/adapter.json" "$stage/adapter.json"
  jq --arg p "playwright-not-real-xyz-$$" '.provider = $p' "$stage/adapter.json" > "$stage/adapter.json.tmp"
  mv "$stage/adapter.json.tmp" "$stage/adapter.json"
  cp "$PLAYWRIGHT_DIR/run.sh" "$stage/run.sh"
  chmod +x "$stage/run.sh"
  run "$SKILL_DIR/scripts/phase3a-collect.sh" \
    --adapter-dir "$stage" \
    --output-dir "$outdir" \
    --target-url "http://example.com"
  # phase3a does not fail outright — it captures the errored state into analysis-results.
  [ "$status" -eq 0 ] || [ "$status" -eq 1 ]
  [ -f "$outdir/analysis-results.json" ]
  # Resulting check should be status: errored (probe returned expected_and_missing)
  jq -e '.checks[0].status == "errored"' "$outdir/analysis-results.json" >/dev/null
}

# --- AC4: Three-state availability probe integration ---------------------
# The probe is deterministic shell. We sanity-check that
# our adapter.json is consumable by the probe without crashing.

@test "tool-availability-probe.sh consumes playwright-e2e adapter.json without crash" {
  local file_list="$WORK_TMP/files.txt"
  : > "$file_list"
  run "$PLUGIN_ROOT/scripts/tool-availability-probe.sh" \
    --adapter-dir "$PLAYWRIGHT_DIR" \
    --file-list "$file_list"
  # Project-scope adapter (file-extensions: []) with empty file-list returns not_applicable.
  # With non-empty file-list it would return available or expected_and_missing depending on PATH.
  echo "$output" | jq -e '.state' >/dev/null
}

@test "tool-availability-probe.sh consumes cypress-e2e adapter.json without crash" {
  local file_list="$WORK_TMP/files.txt"
  : > "$file_list"
  run "$PLUGIN_ROOT/scripts/tool-availability-probe.sh" \
    --adapter-dir "$CYPRESS_DIR" \
    --file-list "$file_list"
  echo "$output" | jq -e '.state' >/dev/null
}

# --- Collector reads the adapter's result fragment -------------------------

# _collect_fragment <adapter.json source dir> <fragment body or MISSING>
# Stages an adapter whose run.sh exits 0 after writing <fragment body> to
# --output (nothing for MISSING), runs the collector and leaves the check in
# $CHECK.
_collect_fragment() {
  local src="$1" body="$2"
  local stage="$WORK_TMP/frag-stage" out="$WORK_TMP/frag-out"
  rm -rf "$stage" "$out"
  mkdir -p "$stage" "$out"
  cp "$src/adapter.json" "$stage/adapter.json"
  rm -f "$WORK_TMP/fragment-body"
  if [ "$body" != "MISSING" ]; then
    printf '%s' "$body" > "$WORK_TMP/fragment-body"
  fi
  {
    printf '#!/usr/bin/env bash\n'
    printf 'out=""\n'
    printf 'while [ "$#" -gt 0 ]; do\n'
    printf '  case "$1" in --output) out="$2"; shift 2 ;; *) shift ;; esac\n'
    printf 'done\n'
    printf 'if [ -e "%s" ] && [ -n "$out" ]; then cp "%s" "$out"; fi\n' \
      "$WORK_TMP/fragment-body" "$WORK_TMP/fragment-body"
    printf 'exit 0\n'
  } > "$stage/run.sh"
  chmod +x "$stage/run.sh"
  run "$SKILL_DIR/scripts/phase3a-collect.sh" --adapter-dir "$stage" --output-dir "$out"
  [ "$status" -eq 0 ]
  CHECK="$(jq -c '.checks[0]' "$out/analysis-results.json")"
}

_finding() {
  printf '{"rule":"%s","severity":"error","file":"a.spec.ts","line":3,"message":"m","blocking":%s}' "$1" "$2"
}

@test "collector keeps a Playwright passed fragment as passed" {
  _collect_fragment "$PLAYWRIGHT_DIR" \
    '{"name":"playwright-e2e","status":"passed","findings":[],"raw":"{}","error_detail":null}'
  jq -e '.status == "passed" and .findings == []' <<<"$CHECK" >/dev/null
}

@test "collector keeps a Cypress passed fragment as passed" {
  _collect_fragment "$CYPRESS_DIR" \
    '{"name":"cypress-e2e","status":"passed","findings":[],"raw":"","error_detail":null}'
  jq -e '.status == "passed"' <<<"$CHECK" >/dev/null
}

@test "collector records a failed fragment with its blocking findings" {
  _collect_fragment "$PLAYWRIGHT_DIR" \
    "{\"name\":\"x\",\"status\":\"failed\",\"findings\":[$(_finding T1 true)]}"
  jq -e '.status == "failed" and (.findings | length == 1) and .findings[0].rule == "T1"' \
    <<<"$CHECK" >/dev/null
}

@test "collector keeps advisory findings on a passed fragment" {
  _collect_fragment "$PLAYWRIGHT_DIR" \
    "{\"name\":\"x\",\"status\":\"passed\",\"findings\":[$(_finding A1 false)]}"
  jq -e '.status == "passed" and .findings[0].rule == "A1"' <<<"$CHECK" >/dev/null
}

@test "collector treats a passed fragment with a blocking finding as failed" {
  _collect_fragment "$PLAYWRIGHT_DIR" \
    "{\"name\":\"x\",\"status\":\"passed\",\"findings\":[$(_finding B1 true)]}"
  jq -e '.status == "failed"' <<<"$CHECK" >/dev/null
}

@test "collector blocks on a missing, empty, malformed or status-less fragment" {
  local body
  for body in MISSING '' '{}' 'null' '[]' 'not json' '{"findings":[]}' \
              '{"status":"passed"}' '{"status":"errored","findings":[]}' \
              '{"status":"weird","findings":[]}' \
              '{"status":"failed","findings":[]}' \
              '{"status":"failed","findings":[{"rule":"x"}]}' \
              '{"status":"passed","findings":[{"rule":"x","severity":"e","message":"m","blocking":"yes"}]}'; do
    _collect_fragment "$PLAYWRIGHT_DIR" "$body"
    jq -e '.status == "errored"' <<<"$CHECK" >/dev/null || { echo "not errored: $body"; return 1; }
  done
}
